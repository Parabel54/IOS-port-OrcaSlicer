"""Local endpoints for the network diagnostics HTTP and TCP smoke test."""

import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Fixture(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    requests = []

    def log_message(self, *_):
        pass

    def do_HEAD(self):
        assert not self.headers.get("Authorization") and not self.headers.get("Cookie")
        self.requests.append(self.path)
        if self.path == "/":
            status, headers = 401, {"Set-Cookie": "fixture-secret=do-not-send"}
        elif self.path == "/redirect":
            status, headers = 307, {"Location": "/capture"}
        elif self.path == "/timeout":
            time.sleep(2)
            status, headers = 200, {}
        else:
            status, headers = 500, {}
        try:
            self.send_response(status)
            self.send_header("Content-Length", "0")
            for name, value in headers.items():
                self.send_header(name, value)
            self.end_headers()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        assert self.path == "/fixture-state"
        body = json.dumps(self.requests).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
    print(server.server_port, flush=True)
    server.serve_forever()
