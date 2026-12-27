"""Local-only Creality Print HTTP and WebSocket fixture."""

import base64
import hashlib
import json
import struct
import sys
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock
from urllib.parse import unquote, urlsplit


class Fixture(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    events = []
    lock = Lock()

    def log_message(self, *_):
        pass

    def remember(self, event):
        with self.lock:
            self.events.append(event)

    def json_reply(self, status, value, headers=None):
        body = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/" and self.headers.get("Upgrade", "").lower() == "websocket":
            self.websocket()
        elif path == "/fixture-state":
            with self.lock:
                self.json_reply(200, self.events)
        elif path == "/redirect/info":
            self.json_reply(307, {}, {"Location": "/credential-capture"})
        elif path == "/credential-capture":
            self.remember("redirect followed")
            self.json_reply(200, {"model": "F001"})
        elif path == "/invalid/info":
            self.json_reply(200, {"result": {"klippy_connected": True}})
        elif path in ("/info", "/k1/info", "/fail/info"):
            key = self.headers.get("Authorization")
            direct_cfs = path == "/info" and key == "Bearer loopback-cfs-key"
            expected_key = None if path == "/k1/info" else ("Bearer loopback-cfs-key" if direct_cfs else "Bearer loopback-api-key")
            if key != expected_key:
                self.json_reply(401, {"error": "authorization"})
            else:
                self.remember("probe " + path)
                self.json_reply(200, {"model": "K1" if path == "/k1/info" or direct_cfs else "F001"})
        else:
            self.json_reply(404, {})

    def do_POST(self):
        path = urlsplit(self.path).path
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 < length < 8192:
            print(f"Creality fixture: invalid upload length {length}; transfer encoding "
                  f"{self.headers.get('Transfer-Encoding', 'none')}", file=sys.stderr, flush=True)
            self.json_reply(400, {"error": "invalid length"})
            return
        body = self.rfile.read(length)
        if path.startswith("/fail/upload/"):
            self.json_reply(500, {"error": "write failed"})
            return
        direct_cfs = self.headers.get("Authorization") == "Bearer loopback-cfs-key"
        expected = {
            "/upload/": ("Bearer loopback-cfs-key", None) if direct_cfs else ("Bearer loopback-api-key", "prints"),
            "/k1/upload/": (None, None),
        }
        for prefix, (key, folder) in expected.items():
            if path.startswith(prefix):
                break
        else:
            self.json_reply(404, {})
            return
        type_header = self.headers.get("Content-Type", "")
        message = BytesParser(policy=policy.default).parsebytes(
            f"Content-Type: {type_header}\r\n\r\n".encode() + body
        )
        fields = {part.get_param("name", header="content-disposition"): part for part in message.iter_parts()}
        filename = unquote(path.removeprefix(prefix))
        path_field = fields.get("path")
        valid_path = path_field is None if folder is None else path_field is not None and path_field.get_payload() == folder
        expected_segment = "calibration_%C3%A9%2B%23%25.gcode"
        file = fields.get("file")
        checks = {
            "bearer scope": self.headers.get("Authorization") == key,
            "destination folder": valid_path,
            "encoded URL segment": path == prefix + expected_segment,
            "multipart filename": file is not None and file.get_filename() == filename,
            "G-code bytes": file is not None and file.get_payload(decode=True) == b"G28\nG1 X5\n",
        }
        failed = [name for name, passed in checks.items() if not passed]
        if failed:
            print(f"Creality fixture: failed {', '.join(failed)}; "
                  f"URL segment {path.removeprefix(prefix)!a}, multipart filename "
                  f"{(file.get_filename() if file else None)!a}", file=sys.stderr, flush=True)
            self.json_reply(400, {"error": "upload contract"})
            return
        self.remember("upload " + prefix + filename)
        self.json_reply(200, {})

    def read_websocket_frame(self):
        header = self.rfile.read(2)
        if not header:
            return None, b""
        flags, length = header
        assert flags in (0x81, 0x88) and (length & 0x80)
        length &= 0x7F
        if length == 126:
            length, = struct.unpack("!H", self.rfile.read(2))
        assert length < 1024
        mask = self.rfile.read(4)
        payload = self.rfile.read(length)
        return flags, bytes(value ^ mask[i % 4] for i, value in enumerate(payload))

    def read_websocket_text(self):
        flags, payload = self.read_websocket_frame()
        assert flags == 0x81
        return payload.decode()

    def write_websocket_text(self, value):
        payload = value.encode()
        if len(payload) < 126:
            header = bytes([0x81, len(payload)])
        else:
            header = bytes([0x81, 126]) + struct.pack("!H", len(payload))
        self.wfile.write(header + payload)
        self.wfile.flush()

    def websocket(self):
        self.close_connection = True
        self.connection.settimeout(5)
        assert self.headers.get("Authorization") is None
        key = self.headers["Sec-WebSocket-Key"]
        digest = hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(digest).decode())
        self.end_headers()
        command = json.loads(self.read_websocket_text())
        folder_path = "/usr/data/printer_data/gcodes/prints/calibration_é+#%.gcode"
        root_path = "/mnt/UDISK/printer_data/gcodes/calibration_é+#%.gcode"
        if command == {"method": "get", "params": {"reqGcodeFile": 1}}:
            self.remember("list")
            self.write_websocket_text('{"heart_beat":1}')
            assert self.read_websocket_text() == "ok"
            self.write_websocket_text('{"retGcodeFileInfo2":[]}')
            assert json.loads(self.read_websocket_text()) == command
            paths = [{"path": folder_path}, {"path": root_path}]
            self.write_websocket_text(json.dumps({"retGcodeFileInfo2": paths}, ensure_ascii=False))
        elif command == {"method": "get", "params": {"boxsInfo": 1}}:
            self.remember("boxes")
            # CFS Lite can report no CFS before sending its inventory.
            self.write_websocket_text('{"cfsConnect":0}')
            boxes = [
                {"id": 0, "type": 1, "materials": []},
                {"id": 6, "type": 0, "state": 0, "materials": [{"id": 0, "type": "PLA", "state": 1}]},
                {"id": 3, "type": 0, "state": 1, "materials": [
                    {"id": 1, "state": 1, "type": "PLA", "color": "#0112233"},
                    {"id": 0, "state": 0, "type": "PLA", "color": "#0AABBCC"},
                ]},
                {"id": 5, "type": 0, "state": 1, "materials": [
                    {"id": 2, "state": 2, "type": "PETG", "color": "#aabbcc"},
                ]},
            ]
            self.write_websocket_text(json.dumps({"boxsInfo": {"materialBoxs": boxes}}))
        elif "colorMatch" in command.get("params", {}):
            assert command == {"method": "set", "params": {"colorMatch": {"path": root_path, "list": [
                {"id": "T1A", "type": "PLA", "color": "#112233", "boxId": 3, "materialId": 1},
                {"id": "T1C", "type": "PETG", "color": "#AABBCC", "boxId": 5, "materialId": 2},
            ]}}}
            self.remember("mapping")
            assert json.loads(self.read_websocket_text()) == {
                "method": "set", "params": {"multiColorPrint": {"gcode": root_path, "enableSelfTest": 1}}
            }
            self.remember("mapped start")
        elif command == {"method": "set", "params": {"opGcodeFile": "printprt:" + root_path, "enableSelfTest": 0}}:
            self.remember("spool start")
        else:
            assert command == {"method": "set", "params": {"opGcodeFile": "printprt:" + folder_path}}
            self.remember("start")
        # Keep the reply readable until the client closes its side.
        flags, payload = self.read_websocket_frame()
        if flags == 0x88:
            self.wfile.write(bytes([flags, len(payload)]) + payload)
            self.wfile.flush()


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
    print(server.server_port, flush=True)
    server.serve_forever()
