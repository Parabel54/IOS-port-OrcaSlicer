#!/usr/bin/env python3
"""Loopback-only Prusa Connect compatibility endpoints for the Swift host test."""
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import sys
import time
from urllib.parse import quote


KEY = "fixture-prusa-connect-key"
GCODE = b"; local fixture only\nG90\n; exact upload bytes\n"
FILENAME = "Prusa + % #.gcode"
FOLDER = "Workshop jobs/v2"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    batch_uploads = []

    def reply(self, status, body="", headers=()):
        data = body.encode()
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def fixture_request(self):
        assert self.headers.get("X-Api-Key") == KEY
        assert self.headers.get("Accept-Language") == "cs"
        service, path = self.path.split("/", 2)[1:]
        if self.command == "GET" and path == "api/version":
            if service == "unauthorized":
                self.reply(401, f"private {KEY}")
            elif service == "redirect":
                self.reply(307, headers=[("Location", "/forbidden/api/version")])
            else:
                version = {"api": "0.1", "text": "OctoPrint 1.10"}
                if service in ("modern", "batch"):
                    version["capabilities"] = {"upload-by-put": True}
                elif service == "wrong":
                    version["text"] = "Other firmware"
                elif service == "forbidden":
                    raise AssertionError("client followed a redirect")
                self.reply(200, json.dumps(version))
            return

        assert service in ("legacy", "modern", "rejected", "batch")
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if service == "batch":
            expected = [1, 2, 4, 2]
            index = len(self.batch_uploads)
            assert index < len(expected)
            plate = expected[index]
            assert self.command == "PUT"
            assert path == f"api/v1/files/local/Workshop%20jobs/v2/plate_{plate}.gcode"
            assert "Print-After-Upload" not in self.headers
            assert self.headers.get("Overwrite") == "?1"
            assert body == f"; Plate {plate}\nG90\n".encode()
            self.batch_uploads.append(plate)
            if index == 0:
                self.reply(202, json.dumps({"message": f"Check the sheet; key {KEY}"}))
            elif index == 1:
                self.reply(409, "Fixture rejected first attempt")
            else:
                self.reply(201, "Stored by batch")
            return
        if self.command == "PUT":
            assert service == "modern"
            assert path == "api/v1/files/local/" + "/".join(quote(piece, safe="")
                                                            for piece in [*FOLDER.split("/"), FILENAME])
            assert body == GCODE
            assert self.headers.get("Content-Type") == "text/x.gcode"
            assert self.headers.get("Overwrite") == "?1"
            start = self.headers.get("Print-After-Upload")
            assert start in (None, "?1")
            self.reply(201, "Started by PUT" if start else "Stored by PUT")
            return

        assert self.command == "POST" and path == "api/files/local"
        assert "Print-After-Upload" not in self.headers
        content_type = self.headers["Content-Type"]
        assert content_type.startswith("multipart/form-data; boundary=")
        message = BytesParser(policy=policy.default).parsebytes(
            f"Content-Type: {content_type}\r\n\r\n".encode() + body
        )
        parts = list(message.iter_parts())
        fields = {part.get_param("name", header="content-disposition"): part for part in parts}
        assert len(parts) == len(fields)
        assert fields["path"].get_content() == FOLDER
        assert fields["file"].get_filename() == FILENAME
        assert fields["file"].get_payload(decode=True) == GCODE
        action = set(fields) - {"path", "file"}
        assert action in (set(), {"to_print"}, {"to_queue"})
        if action:
            assert fields[next(iter(action))].get_content() == "True"
        if service == "modern":
            assert action == {"to_queue"}
        if service == "rejected":
            self.reply(409, f"private {KEY}")
        elif action == {"to_print"}:
            self.reply(202, json.dumps({"message": f"Check the sheet; key {KEY}", "error": "printer_busy"}))
        elif action == {"to_queue"}:
            self.reply(201, "Queued by POST")
        else:
            self.reply(201, "Stored by POST")

    def dispatch(self):
        try:
            self.fixture_request()
        except (AssertionError, KeyError, ValueError) as error:
            self.log_error("Fixture rejected %s %s: %s", self.command, self.path, error)
            self.reply(422, "Unexpected fixture request")

    do_GET = dispatch
    do_POST = dispatch
    do_PUT = dispatch


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    stop = Path(sys.argv[1])
    print(server.server_address[1], flush=True)
    parent = os.getppid()
    deadline = time.monotonic() + 120
    server.timeout = 0.25
    while os.getppid() == parent and time.monotonic() < deadline and not stop.exists():
        server.handle_request()
