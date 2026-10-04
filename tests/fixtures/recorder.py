#!/usr/bin/env python3
"""Tiny HTTP recorder used by the sink tests.

Usage: recorder.py PORT LOGFILE

Answers every POST and GET with a success status and appends one JSON object
per request to LOGFILE: method, path, headers and body. Nothing here is a
security boundary, it exists so the tests can assert on what a sink sent.
"""

import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


class Recorder(BaseHTTPRequestHandler):
    def _record(self, method, body):
        self.server.log.write(
            json.dumps(
                {
                    "method": method,
                    "path": self.path,
                    "headers": {k.lower(): v for k, v in self.headers.items()},
                    "body": body.decode("utf-8", "replace"),
                }
            )
            + "\n"
        )
        self.server.log.flush()

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        self._record("POST", self.rfile.read(length))
        self.send_response(204)
        self.end_headers()

    def do_GET(self):
        self._record("GET", b"")
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


def main():
    port = int(sys.argv[1])
    server = HTTPServer(("127.0.0.1", port), Recorder)
    server.log = open(sys.argv[2], "w", buffering=1)
    server.serve_forever()


if __name__ == "__main__":
    main()