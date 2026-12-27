"""Loopback SimplyPrint OAuth exchange, refresh, temporary upload and chunk contract."""

import json
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


class Fixture(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    records = []
    simple = b"G28\nG1 X31\n"
    large = b";" * 91 + b"\nG28\n"
    chunk_size = 31
    ids = {}
    temporary_counter = 1

    def log_message(self, *_):
        pass

    def respond(self, value, status=200, headers=None):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        assert self.headers.get("User-Agent") == "SimplyPrint Orca Plugin"
        if self.headers.get("Authorization") != "Bearer fresh-access":
            self.respond({"reason": "expired"}, 401)
            return False
        return True

    def do_GET(self):
        route = urlsplit(self.path)
        if route.path == "/state":
            self.respond(self.records)
        elif route.path == "/api/oauth2/TokenInfo":
            if self.authorized():
                self.records.append("verified")
                self.respond({"active": True})
        elif route.path == "/api/0/files/ChunkReceive":
            if self.authorized():
                query = parse_qs(route.query)
                assert query == {"id": ["13"], "delete": ["partial+scope#1"], "temp": ["true"]}
                self.records.append("deleted partial upload")
                self.respond({})
        elif route.path == "/capture":
            self.records.append("redirect followed")
            self.respond({})
        else:
            self.respond({}, 404)

    def do_POST(self):
        route = urlsplit(self.path)
        body = self.rfile.read(int(self.headers["Content-Length"]))
        typ = self.headers["Content-Type"]
        mime = BytesParser(policy=policy.default).parsebytes(f"Content-Type: {typ}\r\n\r\n".encode() + body)
        parts = {part.get_param("name", header="content-disposition"): part for part in mime.iter_parts()}
        fields = {name: part.get_payload() for name, part in parts.items() if name != "file"}
        if route.path == "/api/oauth2/Token":
            assert self.headers.get("Authorization") is None
            if fields["grant_type"] == "authorization_code":
                assert fields == {
                    "client_id": "simplyprintorcaslicer", "redirect_uri": "http://localhost:21328/callback",
                    "grant_type": "authorization_code", "code": "the+test-code", "code_verifier": "fixture-verifier",
                    "scope": "user.read files.temp_upload",
                }
                self.records.append("exchange")
                self.respond({"access_token": "old-access", "refresh_token": "old-refresh"})
            else:
                assert fields == {"client_id": "simplyprintorcaslicer", "grant_type": "refresh_token",
                                  "refresh_token": "old-refresh"}
                self.records.append("refresh")
                self.respond({"access_token": "fresh-access", "refresh_token": "fresh-refresh"})
        elif route.path == "/web/api/files/TempUpload":
            if not self.authorized():
                return
            if "file" in parts:
                assert not fields
                assert parts["file"].get_filename() == "fixture + print.gcode"
                assert parts["file"].get_payload(decode=True) == self.simple
                self.records.append("temporary file")
            else:
                assert fields == {"chunkId": "12"}
                assert self.ids[12] == self.large
                self.records.append("finalized chunks")
            self.respond({"uuid": "upload_" + str(self.temporary_counter)})
            type(self).temporary_counter += 1
        elif route.path == "/api/0/files/ChunkReceive":
            if not self.authorized():
                return
            query = parse_qs(route.query)
            assert query.pop("temp") == ["true"] and not fields
            index = int(query.pop("i")[0])
            chunk = parts["file"].get_payload(decode=True)
            start = index * self.chunk_size
            assert chunk == self.large[start:start + self.chunk_size]
            name = parts["file"].get_filename()
            if index == 0:
                assert query == {"filename": [name], "chunks": ["4"], "totalsize": [str(len(self.large))]}
                identifier = 13 if name == "failed.gcode" else 12
                self.ids[identifier] = chunk
                self.respond({"id": identifier, "delete_token": "partial+scope#1"})
            else:
                identifier = int(query.pop("id")[0])
                assert not query and len(self.ids[identifier]) == start
                if identifier == 13:
                    self.respond({"error": "rejected"}, 500)
                    return
                self.ids[identifier] += chunk
                self.respond({})
        elif route.path == "/redirect/api/files/TempUpload":
            self.respond({}, 307, {"Location": "/capture"})
        else:
            self.respond({}, 404)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
    print(server.server_port, flush=True)
    server.serve_forever()
