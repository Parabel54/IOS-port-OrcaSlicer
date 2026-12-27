"""Loopback GitHub-style responses for the iOS Help update check."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from urllib.parse import parse_qs, urlparse


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlparse(self.path)
        params = parse_qs(url.query)
        _, repos, owner, project, *endpoint = url.path.split("/")
        if repos != "repos" or owner != "port" or not project:
            self.send_error(404)
            return
        if self.headers.get("Authorization") or self.headers.get("Cookie"):
            self.send_error(400, "unexpected credentials")
            return

        if endpoint == ["actions", "workflows", "ios-engine.yml", "runs"]:
            expected = {"branch": ["ios/modernization"], "event": ["workflow_dispatch"],
                        "status": ["success"], "per_page": ["10"]}
            if params != expected:
                self.send_error(400, "incorrect branch or workflow filters")
                return
            if project == "redirect":
                self.send_response(302)
                self.send_header("Location", "/repos/port/newer/actions/workflows/ios-engine.yml/runs?" + url.query)
                self.end_headers()
                return
            if project == "rate":
                self.send_response(403)
                self.send_header("X-RateLimit-Remaining", "0")
                self.end_headers()
                return
            candidate = {
                "id": 731, "head_sha": "b" * 40, "head_branch": "ios/modernization",
                "status": "completed", "conclusion": "success", "event": "workflow_dispatch",
                "html_url": "https://example.invalid/file.exe",
            }
            runs = [
                dict(candidate, id=734, head_branch="main"),
                dict(candidate, id=733, conclusion="failure"),
                dict(candidate, id=732, event="pull_request"),
            ]
            if project == "same":
                candidate["head_sha"] = "a" * 40
            if project == "malformed":
                candidate["head_sha"] = "bad"
            if project != "no-build":
                runs.append(candidate)
            self.reply({"workflow_runs": runs})
        elif endpoint == ["compare", f'{"a" * 40}...{"b" * 40}'] and params == {"per_page": ["1"]}:
            dispositions = {
                "newer": ("ahead", 3, 0), "ahead": ("behind", 0, 2),
                "diverged": ("diverged", 5, 6), "inconsistent": ("ahead", 0, 2),
            }
            if project not in dispositions:
                self.send_error(404, "unexpected compare request")
                return
            status, ahead_by, behind_by = dispositions[project]
            self.reply({"status": status, "ahead_by": ahead_by, "behind_by": behind_by})
        else:
            self.send_error(404, "unexpected request")

    def reply(self, payload):
        data = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Set-Cookie", "ignore-me=fixture")
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        print(server.server_port, flush=True)
        server.serve_forever()
