#!/usr/bin/env python3
"""Seeded access logs: gen.py OUT BYTES [--seed N] [--format ndjson|clf] [--bad N].
About BYTES of lines (whole lines, so a little over), the same file for the same arguments.
Every N-th line (default 997) is broken in one of a few ways, for the bad-line report."""
import argparse, random, time

ROUTES = ["/", "/login", "/api/items", "/api/items/{n}", "/api/items/{n}/reviews", "/api/users/{u}",
          "/api/users/{u}/orders/{n}", "/static/app.js", "/static/{n}.png", "/search", "/health"]
METHODS = ["GET"] * 8 + ["POST", "PUT", "DELETE"]

def path(r):
    p = r.choice(ROUTES)
    p = p.replace("{n}", str(r.randrange(1, 100000)))
    p = p.replace("{u}", "%08x-%04x-%04x-%04x-%012x" % (r.getrandbits(32), r.getrandbits(16), r.getrandbits(16),
                                                       r.getrandbits(16), r.getrandbits(48)))
    if p == "/search":
        p += "?q=" + r.choice(["kio", "logs", "a+b", "%C3%A9"])
    return p

def status(r):
    x = r.random()
    return 200 if x < 0.90 else 201 if x < 0.92 else 304 if x < 0.94 else 404 if x < 0.97 else 400 if x < 0.98 else 500 if x < 0.995 else 503

def main():
    a = argparse.ArgumentParser()
    a.add_argument("out")
    a.add_argument("size", type=int)
    a.add_argument("--seed", type=int, default=1)
    a.add_argument("--format", default="ndjson")
    a.add_argument("--bad", type=int, default=997)
    o = a.parse_args()
    r = random.Random(o.seed)
    t = 1795176000  # 2026-11-20T10:00:00Z
    n = 0
    size = 0
    with open(o.out, "w", encoding="utf-8", newline="\n") as f:
        while size < o.size:
            n += 1
            t += r.randrange(0, 3)
            ms = int(r.lognormvariate(3.5, 0.8)) if r.random() > 0.001 else r.randrange(2000, 30000)
            m, p, s, b = r.choice(METHODS), path(r), status(r), r.randrange(0, 50000)
            if o.format == "ndjson":
                ts = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + ".%03dZ" % r.randrange(1000)
                line = '{"ts":"%s","method":"%s","path":"%s","status":%d,"ms":%d,"bytes":%d}' % (ts, m, p, s, ms, b)
                if n % o.bad == 0:
                    line = r.choice([line[: len(line) // 2], line.replace('"status":', '"code":'),
                                     line.replace('"ms":%d' % ms, '"ms":"%d"' % ms), "", "not json"])
            else:
                # common log format with Apache's %D (microseconds) appended
                off = r.choice([0, -420, 60])
                sign = "+" if off >= 0 else "-"
                ts = time.strftime("%d/%b/%Y:%H:%M:%S", time.gmtime(t + off * 60)) + " %s%02d%02d" % (sign, abs(off) // 60, abs(off) % 60)
                line = '10.0.%d.%d - - [%s] "%s %s HTTP/1.1" %d %s %d' % (r.randrange(256), r.randrange(256), ts, m, p, s,
                                                                        b if b else "-", ms * 1000)
                if n % o.bad == 0:
                    line = r.choice([line[: len(line) // 2], line.replace("HTTP/1.1\"", "HTTP/1.1"), "", "garbage"])
            f.write(line + "\n")
            size += len(line) + 1

main()
