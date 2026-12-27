"""Loopback fixture for the desktop 3DPrinterOS browser and upload protocol."""

import json
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs


class Fixture(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    token = "fixture+approval#token"
    session = "fixture+/session&value="
    events = []
    polling = 0
    next_id = 70

    def log_message(self, *_):
        pass

    def reply(self, value, status=200, headers=None):
        body = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", "application/json")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/fixture-state":
            self.reply(self.events)
        else:
            self.reply({}, 404)

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        verb = self.path.split("/")[-1]
        if self.path.startswith("/redirect/"):
            self.reply({}, 307, {"Location": "/capture/apiglobal/" + verb})
            return
        if self.path.startswith("/capture/"):
            self.events.append("redirect followed")
            self.reply({"result": True})
            return
        assert self.path.startswith("/staging/apiglobal/") and "?" not in self.path
        assert not self.headers.get("Authorization")
        typ = self.headers.get("Content-Type")
        if verb == "upload":
            mime = BytesParser(policy=policy.default).parsebytes(f"Content-Type: {typ}\r\n\r\n".encode() + body)
            parts = {part.get_param("name", header="content-disposition"): part for part in mime.iter_parts()}
            fields = {name: val.get_payload() for name, val in parts.items() if name != "file"}
            assert parts["file"].get_filename() == "cloud fixture.gcode"
            assert parts["file"].get_payload(decode=True) == b"G28\nG1 X15\n"
            assert fields.pop("session") == self.session
            assert fields.pop("upload_type_id") == "7"
            assert fields.pop("upload_soft_name") == "OrcaSlicer"
            assert fields.pop("zip") == "false"
            self.events.append({"upload": fields})
            self.reply({"result": True, "message": {"file_id": self.next_id}})
            type(self).next_id += 1
            return

        assert typ == "application/x-www-form-urlencoded"
        fields = {key: values[0] for key, values in parse_qs(body.decode(), keep_blank_values=True).items()}
        if verb == "generate_login_token":
            assert fields == {"app_type": "plugin", "app_name": "OrcaSlicer"}
            self.events.append(verb)
            self.reply({"result": True, "message": self.token})
        elif verb == "login_with_token":
            assert fields == {"token": self.token}
            self.events.append(verb)
            type(self).polling += 1
            account = {"session": self.session, "email": "account@example.test"} if self.polling > 1 else {}
            self.reply({"result": True, "message": account})
        elif fields.pop("session", None) != self.session:
            self.reply({"result": False, "message": "Unknown session"})
        elif verb == "check_session":
            assert not fields
            self.reply({"result": True})
        elif verb == "get_projects":
            assert not fields
            self.reply({"result": True, "message": [{"id": 3, "name": "Existing project"}]})
        elif verb == "get_printer_types":
            assert fields == {"description": "Model + one", "software_version": "OrcaSlicer"}
            self.reply({"result": True, "message": [{"id": "type-a", "description": "Fixture model"}]})
        elif verb == "file_update":
            file_id = self.next_id - 1
            assert fields == {
                f"updates[{file_id}][ptype]": "type-a", f"updates[{file_id}][gtype]": "OrcaSlicer",
                f"updates[{file_id}][zip]": "false",
            }
            self.events.append({"file_update": file_id})
            self.reply({"result": file_id != 72, "message": "Fixture result"})
        else:
            self.reply({}, 404)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
    print(server.server_port, flush=True)
    server.serve_forever()
