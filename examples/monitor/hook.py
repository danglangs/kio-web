#!/usr/bin/env python3
"""Stand-in webhook receiver for test.sh: `hook.py PORT LOG KEYFILE`. POST /hooks/monitor must
carry `x-monitor-token`, an HS256 JWT under the key in KEYFILE (verified here with Python's hmac,
independently of kio) with iss `kio-monitor`, aud `ops-webhook`, an unexpired exp, `jti` equal to
the `idempotency-key` header, and `body_sha256` equal to the sha256 of the bytes received; else 401
and `BAD <why>` in LOG. A good one appends `RECV <id> <event> <target>`, and `APPLY <id>` the first
time an id is seen. `POST /_mode` with `ok` or `500` sets the answer to good requests."""
import base64
import hashlib
import hmac
import json
import socketserver
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, log, keyfile = int(sys.argv[1]), sys.argv[2], sys.argv[3]
with open(keyfile, "rb") as f:
    key = f.read().rstrip(b"\n")
mode = "ok"
applied = set()


def record(line):
    with open(log, "a") as f:
        f.write(line + "\n")


def b64(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def check(token, body, idem):
    parts = token.split(".")
    if len(parts) != 3:
        return "malformed"
    if json.loads(b64(parts[0])).get("alg") != "HS256":
        return "alg"
    mac = hmac.new(key, (parts[0] + "." + parts[1]).encode(), hashlib.sha256).digest()
    if not hmac.compare_digest(mac, b64(parts[2])):
        return "signature"
    c = json.loads(b64(parts[1]))
    if c.get("iss") != "kio-monitor" or c.get("aud") != "ops-webhook":
        return "iss/aud"
    if not c.get("exp", 0) > time.time():
        return "expired"
    if c.get("jti") != idem:
        return "jti"
    if c.get("body_sha256") != hashlib.sha256(body).hexdigest():
        return "body"
    return None


class Server(ThreadingHTTPServer):
    def server_bind(self):  # no reverse DNS lookup of 127.0.0.1
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, code, body=b"{}"):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        global mode
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path == "/_mode":
            mode = raw.decode()
            return self.reply(200)
        if self.path != "/hooks/monitor":
            record("BADPATH " + self.path)
            return self.reply(404)
        idem = self.headers.get("Idempotency-Key", "")
        why = check(self.headers.get("X-Monitor-Token", ""), raw, idem)
        if why:
            record("BAD " + why)
            return self.reply(401, b'{"error":"bad token"}')
        ev = json.loads(raw)
        record("RECV %s %s %s" % (idem, ev["event"], ev["target"]))
        if idem not in applied:
            applied.add(idem)
            record("APPLY " + idem)
        if mode == "500":
            return self.reply(500, b'{"error":"busy"}')
        self.reply(200)

    def log_message(self, *a):
        pass


Server(("127.0.0.1", port), Handler).serve_forever()
