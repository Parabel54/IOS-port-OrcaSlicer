"""Loopback-only fixtures for both desktop ElegooLink wire protocols."""

import base64
import hashlib
import json
import uuid
from email import policy
from email.parser import BytesParser
from http.server import ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

from creality_print_server import Fixture as WebSocketFixture


class ElegooFixture(WebSocketFixture):
    filename = "fixture job.gcode"
    credential = "test+cc2#token"
    chunk_size = 1_048_576
    gcode = b";" * chunk_size + b"\nG28\nG1 X5\n"
    digest = hashlib.md5(gcode).hexdigest()

    def do_GET(self):
        route = urlsplit(self.path)
        if route.path == "/websocket":
            self.websocket()
        elif route.path == "/fixture-state":
            with self.lock:
                self.json_reply(200, self.events)
        elif route.path in ("/", "/failure/"):
            assert self.headers.get("X-Api-Key") == "test-sdcp"
            self.json_reply(200, {"server": "ELEGOO"})
        elif route.path == "/cc2/system/info":
            if self.headers.get("X-Token") != self.credential:
                self.json_reply(403, {})
                return
            assert parse_qs(route.query) == {"X-Token": [self.credential]}
            self.json_reply(200, {"error_code": "0", "system_info": {"sn": "fixture-cc2"}})
        elif route.path == "/default/system/info":
            assert self.headers.get("X-Token") == "123456"
            assert parse_qs(route.query) == {"X-Token": ["123456"]}
            self.json_reply(200, {"error_code": 0, "system_info": {"sn": "fixture-default-token"}})
        elif route.path == "/redirect/":
            self.json_reply(307, {}, {"Location": "/capture"})
        elif route.path == "/capture":
            self.remember("redirect followed")
            self.json_reply(200, {"server": "ELEGOO"})
        else:
            self.json_reply(404, {})

    def do_POST(self):
        path = urlsplit(self.path).path
        assert path in ("/uploadFile/upload", "/failure/uploadFile/upload")
        assert self.headers.get("X-Api-Key") == "test-sdcp"
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        multipart = BytesParser(policy=policy.default).parsebytes(
            f"Content-Type: {self.headers['Content-Type']}\r\n\r\n".encode() + raw
        )
        parts = {part.get_param("name", header="content-disposition"): part for part in multipart.iter_parts()}
        offset = int(parts["Offset"].get_payload())
        transfer = str(uuid.UUID(parts["Uuid"].get_payload()))
        assert parts["Check"].get_payload() == "1"
        assert parts["S-File-MD5"].get_payload() == self.digest.upper()
        assert int(parts["TotalSize"].get_payload()) == len(self.gcode)
        assert parts["File"].get_filename() == self.filename
        assert parts["File"].get_payload(decode=True) == self.gcode[offset:offset + self.chunk_size]
        self.remember([path, offset, transfer])
        self.json_reply(200, {"code": "BAD" if path.startswith("/failure/") else "000000"})

    def do_PUT(self):
        assert self.path == "/cc2/upload"
        assert self.headers.get("X-Token") == self.credential
        assert self.headers.get("X-File-Name") == self.filename
        assert self.headers.get("X-File-MD5") == self.digest
        assert self.headers.get("Content-Type") == "application/octet-stream"
        units, position = self.headers["Content-Range"].split()
        bounds, total = position.split("/")
        first, last = map(int, bounds.split("-"))
        body = self.rfile.read(int(self.headers["Content-Length"]))
        assert units == "bytes" and int(total) == len(self.gcode)
        assert last == min(first + self.chunk_size, len(self.gcode)) - 1
        assert body == self.gcode[first:last + 1]
        self.remember(["/cc2/upload", first])
        self.json_reply(200, {"error_code": 0})

    def websocket(self):
        self.close_connection = True
        self.connection.settimeout(5)
        assert not self.headers.get("X-Api-Key") and not self.headers.get("X-Token")
        key = self.headers["Sec-WebSocket-Key"]
        digest = hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(digest).decode())
        self.end_headers()
        for status in (8, 0):
            envelope = json.loads(self.read_websocket_text())
            assert envelope["Data"]["Cmd"] == 0
            self.write_websocket_text(json.dumps({"Status": {"CurrentStatus": [status]}}))
        command = json.loads(self.read_websocket_text())["Data"]
        assert command["Cmd"] == 128 and command["From"] == 1 and command["TimeStamp"] > 0
        assert command["Data"] == {
            "Filename": "/local/" + self.filename, "StartLayer": 0, "Calibration_switch": 1,
            "PrintPlatformType": 1, "Tlp_Switch": 1,
        }
        with self.lock:
            ack = 1 if "start" in self.events else 0
            self.events.append("start")
        # An acknowledgement for a different request must never count as success.
        self.write_websocket_text(json.dumps({"Data": {"Cmd": 128, "RequestID": "unrelated", "Data": {"Ack": 0}}}))
        self.write_websocket_text(json.dumps({
            "Data": {"Cmd": 128, "RequestID": command["RequestID"].replace("-", "").upper(), "Data": {"Ack": ack}}
        }))
        flags, payload = self.read_websocket_frame()
        if flags == 0x88:
            self.wfile.write(bytes([flags, len(payload)]) + payload)
            self.wfile.flush()


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", 0), ElegooFixture)
    print(server.server_port, flush=True)
    server.serve_forever()
