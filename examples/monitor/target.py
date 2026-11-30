#!/usr/bin/env python3
"""Stand-in target for test.sh: `target.py PORT LOG`. GET on any path answers 200
{"status":"ok"} unless `POST /_set` with body `PATH CODE` set it: CODE a status (answered with
{"status":"error"}) or `degraded` (200 {"status":"degraded"}). Each GET appends `GET PATH CODE` to LOG."""
import json
import socketserver
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, log = int(sys.argv[1]), sys.argv[2]
modes = {}


class Server(ThreadingHTTPServer):
    def server_bind(self):  # no reverse DNS lookup of 127.0.0.1
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def answer(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        mode = modes.get(self.path, "200")
        with open(log, "a") as f:
            f.write("GET %s %s\n" % (self.path, mode))
        if mode == "degraded":
            return self.answer(200, {"status": "degraded"})
        code = int(mode)
        self.answer(code, {"status": "ok" if code == 200 else "error"})

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode()
        path, mode = raw.split()
        modes[path] = mode
        self.answer(200, {})

    def log_message(self, *a):
        pass


Server(("127.0.0.1", port), Handler).serve_forever()
