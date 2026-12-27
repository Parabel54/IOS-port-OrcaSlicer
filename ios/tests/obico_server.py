"""Loopback peer for the Obico client smoke test."""

from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import sys
import time


source = Path(sys.argv[1])
version = ("GET", "/obico/api/v1/version/")
printers = ("GET", "/obico/api/v1/printers/")
upload = ("POST", "/obico/api/v1/g_code_files/")
expected = [
    version, printers,
    version, printers, upload,
    version, printers, upload,
    version, printers,
    ("GET", "/denied/api/v1/version/"),
    ("GET", "/wrong/api/v1/version/"),
    ("GET", "/redirect/api/v1/version/"),
]
requests = []


class ObicoPeer(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def check_request(self):
        request = (self.command, self.path)
        assert len(requests) < len(expected) and request == expected[len(requests)], request
        assert self.headers.get("Authorization") == "Bearer fixture-token"
        assert self.headers.get("Accept") == "application/json"
        assert self.headers.get("Cookie") is None
        requests.append(request)

    def reply(self, body, status=200, headers=None):
        payload = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        self.check_request()
        if self.path.startswith("/denied/"):
            self.reply({"detail": "Invalid token"}, 401)
        elif self.path.startswith("/wrong/"):
            self.reply({"status": "OK"})
        elif self.path.startswith("/redirect/"):
            self.reply({}, 307, {"Location": f"http://localhost:{self.server.server_port}/credentials-sink"})
        elif self.path.endswith("version/"):
            self.reply({"version": "1.0.0"}, headers={"Set-Cookie": "session=fixture; Path=/"})
        else:
            self.reply([{"id": 42, "name": "Workshop"}, {"id": "73", "name": "Office"}])

    def do_POST(self):
        self.check_request()
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        content_type = self.headers["Content-Type"].encode()
        message = BytesParser(policy=policy.default).parsebytes(b"Content-Type: " + content_type + b"\r\n\r\n" + raw)
        parts = {
            part.get_param("name", header="content-disposition"): part
            for part in message.iter_parts()
        }
        assert set(parts) == {"print", "path", "printer_id", "filename", "file"}
        expected_values = ("false", "jobs/machine A", "42") if len(requests) == 5 else ("true", "", "73")
        for field, value in zip(("print", "path", "printer_id"), expected_values):
            assert parts[field].get_payload(decode=True) == value.encode()
        assert parts["filename"].get_payload(decode=True) == source.name.encode()
        assert parts["file"].get_filename() == source.name
        assert parts["file"].get_payload(decode=True) == source.read_bytes()
        if len(requests) == 5:
            self.reply({"id": 101, "filename": source.name}, 201)
        else:
            self.send_response(204)
            self.end_headers()


with HTTPServer(("127.0.0.1", 0), ObicoPeer) as server:
    server.timeout = 1
    print(server.server_port, flush=True)
    deadline = time.monotonic() + 40
    while len(requests) < len(expected) and time.monotonic() < deadline:
        server.handle_request()
    assert requests == expected
