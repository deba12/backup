"""A local HTTP server for the tests: heartbeat, Telegram and webhook requests from the real curl or wget.

Usage: python3 -I tests/http-sink.py <port> <log file>
Each request is appended to the log as one JSON line: method, path, type (Content-Type) and body.
Paths containing /fail are answered with 500, the rest with 200.
"""
import http.server
import json
import sys

port = int(sys.argv[1])
log_file = sys.argv[2]


class Handler(http.server.BaseHTTPRequestHandler):
    def _handle(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode("utf-8", "replace")
        record = {"method": self.command, "path": self.path,
                  "type": self.headers.get("Content-Type"), "body": body}
        with open(log_file, "a", encoding="utf-8") as f:
            f.write(json.dumps(record, ensure_ascii=False) + "\n")
        self.send_response(500 if "/fail" in self.path else 200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    do_GET = _handle
    do_POST = _handle

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
