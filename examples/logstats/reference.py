#!/usr/bin/env python3
"""logstats.kio's rules in Python, for test.sh: reference.py LOGS > report.json.
Reads each file whole; the same report, key for key (README, Rules)."""
import calendar, json, os, re, sys, time

MAX_LINE, MAX_ROUTES, SLOWEST, FIRST_BAD = 65536, 1000, 10, 5
MONTHS = "JanFebMarAprMayJunJulAugSepOctNovDec"
ISO = re.compile(r"(\d{4})-(\d{2})-(\d{2})(?:T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2}))?\Z")
UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\Z")


def digits(s):
    return s != "" and all("0" <= c <= "9" for c in s)


def iso_ms(s):
    """Str.parse_iso_utc."""
    m = ISO.match(s)
    if not m:
        return None
    y, mo, d, h, mi, sec, frac, zone = m.groups()
    y, mo, d = int(y), int(mo), int(d)
    if not (1 <= mo <= 12 and 1 <= d <= calendar.monthrange(y, mo)[1]):
        return None
    t = calendar.timegm((y, mo, d, 0, 0, 0)) * 1000
    if h is None:
        return t
    if int(h) > 23 or int(mi) > 59 or int(sec) > 59:
        return None
    t += (int(h) * 3600 + int(mi) * 60 + int(sec)) * 1000 + (int((frac or "0").ljust(3, "0")[:3]))
    if zone != "Z":
        oh, om = int(zone[1:3]), int(zone[4:6])
        if oh > 23 or om > 59:
            return None
        off = (oh * 60 + om) * 60000
        t += -off if zone[0] == "+" else off
    return t


def iso_utc(ms):
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(ms // 1000)) + ".%03dZ" % (ms % 1000)


def is_id(s):
    return digits(s) or bool(UUID.match(s))


def route(path):
    p = path.split("?", 1)[0].split("#", 1)[0]
    return "/".join(":id" if is_id(s) else s for s in p.split("/"))


def percentile(sorted_ms, p):
    k = max(1, (p * len(sorted_ms) + 99) // 100)
    return sorted_ms[k - 1]


def rec(ts, method, path, status, ms, b):
    if not path.startswith("/"):
        raise ValueError("path does not start with /")
    if status < 100 or status > 599:
        raise ValueError("status not 100-599")
    if b < 0:
        raise ValueError("bytes below 0")
    return (ts, method, path, status, ms, b)


def parse_ndjson(line):
    try:
        j = json.loads(line)
    except ValueError:
        raise ValueError("not JSON")
    def get(k, t):
        v = j.get(k) if isinstance(j, dict) else None
        return v if isinstance(v, t) and not isinstance(v, bool) else None
    vals = []
    for k, t, what in [("ts", str, "string"), ("method", str, "string"), ("path", str, "string"),
                       ("status", int, "integer"), ("ms", int, "integer"), ("bytes", int, "integer")]:
        v = get(k, t)
        if v is None:
            raise ValueError('no "%s" %s' % (k, what))
        vals.append(v)
    t = iso_ms(vals[0])
    if t is None:
        raise ValueError('"ts" is not ISO 8601')
    if vals[4] < 0:
        raise ValueError("ms below 0")
    return rec(t, *vals[1:])


def clf_time(s):
    if not s.isascii() or len(s) != 26:
        return None
    if s[2] != "/" or s[6] != "/" or s[11] != ":" or s[20] != " " or s[21] not in "+-":
        return None
    m = MONTHS.find(s[3:6])
    if m < 0 or m % 3:
        return None
    return iso_ms("%s-%02d-%sT%s%s:%s" % (s[7:11], m // 3 + 1, s[0:2], s[12:20], s[21:24], s[24:26]))


def quoted_end(s, i):
    if i >= len(s) or s[i] != '"':
        return None
    j = i + 1
    while j < len(s):
        if s[j] == "\\":
            j += 2
        elif s[j] == '"':
            return j + 1
        else:
            j += 1
    return None


def referer_agent_end(s, i):
    e = quoted_end(s, i)
    if e is None or e >= len(s) or s[e] != " ":
        return None
    return quoted_end(s, e + 1)


def parse_clf(line):
    a = line.find(" [")
    if a < 0:
        raise ValueError("not common log format")
    rest = line[a + 2:]
    b = rest.find('] "')
    if b < 0:
        raise ValueError("not common log format")
    ts = clf_time(rest[:b])
    if ts is None:
        raise ValueError("time is not dd/Mon/yyyy:HH:MM:SS +hhmm")
    rest2 = rest[b + 3:]
    q = rest2.find('" ')
    if q < 0:
        raise ValueError("not common log format")
    req = rest2[:q].split(" ")
    if len(req) != 3:
        raise ValueError('request is not "METHOD PATH PROTOCOL"')
    t = rest2[q + 2:]
    c = t.find(' "')
    if c >= 0:
        if len(t[:c].split(" ")) != 2:
            raise ValueError("not common log format")
        e = referer_agent_end(t, c + 1)
        if e is None:
            raise ValueError("referer and user agent are not two quoted fields")
        t = t[:c] + t[e:]
    tail = t.split(" ")
    if len(tail) not in (2, 3):
        raise ValueError("not common log format")
    if not digits(tail[0]) or len(tail[0]) != 3:
        raise ValueError("status not 100-599")
    if tail[1] == "-":
        nb = 0
    elif digits(tail[1]) and len(tail[1]) <= 18:
        nb = int(tail[1])
    else:
        raise ValueError("bytes not a number or -")
    ms = -1
    if len(tail) == 3:
        if not digits(tail[2]) or len(tail[2]) > 18:
            raise ValueError("%D not a number")
        ms = int(tail[2]) // 1000
    return rec(ts, req[0], req[1], int(tail[0]), ms, nb)


def log_files(root, rel=""):
    names = sorted((n + "/" if os.path.isdir(os.path.join(root, rel, n)) else n).encode() for n in os.listdir(os.path.join(root, rel)))
    out = []
    for n in names:
        p = rel + n.decode()
        if p.endswith("/"):
            out += log_files(root, p)
        elif p.endswith(".log"):
            out.append(p)
    return out


def main():
    root = sys.argv[1]
    ids, routes, count, c4, c5, nbytes, lat = {}, [], [], [], [], [], []
    hours, slow, bad, first_bad, files = {}, [], 0, [], []
    seq = 0

    def route_id(name):
        if name in ids:
            return ids[name]
        if len(routes) >= MAX_ROUTES and name != "(other)":
            return route_id("(other)")
        ids[name] = len(routes)
        for xs, v in ((routes, name), (count, 0), (c4, 0), (c5, 0), (nbytes, 0), (lat, None)):
            xs.append(v if v is not None else [])
        return ids[name]

    for f in log_files(root):
        data = open(os.path.join(root, f), "rb").read()
        raw_lines = data.split(b"\n")
        if raw_lines[-1] == b"":
            raw_lines.pop()
        fmt, nreq, nbad = None, 0, 0
        for no, raw in enumerate(raw_lines, 1):
            b = raw
            try:
                if len(raw) > MAX_LINE:
                    raise ValueError("line over 65536 bytes")
                if b.endswith(b"\r"):
                    b = b[:-1]
                try:
                    line = b.decode("utf-8")
                except UnicodeDecodeError:
                    raise ValueError("not UTF-8")
                if line == "":
                    raise ValueError("empty line")
                if fmt is None:
                    fmt = "ndjson" if line.startswith("{") else "clf"
                r = parse_ndjson(line) if fmt == "ndjson" else parse_clf(line)
            except ValueError as e:
                bad += 1
                nbad += 1
                if len(first_bad) < FIRST_BAD:
                    first_bad.append({"file": f, "line": no, "why": str(e), "text": b[:100].decode("utf-8", "replace")})
                continue
            nreq += 1
            ts, method, path, status, ms, size = r
            i = route_id(route(path))
            count[i] += 1
            if status >= 500:
                c5[i] += 1
            elif status >= 400:
                c4[i] += 1
            nbytes[i] += size
            h = ts // 3600000
            hours[h] = hours.get(h, 0) + 1
            if ms >= 0:
                lat[i].append(ms)
                seq += 1
                slow.append((-ms, seq, {"ms": ms, "method": method, "path": path, "status": status,
                                        "ts": iso_utc(ts), "file": f, "line": no}))
        files.append({"file": f, "format": fmt or "", "lines": len(raw_lines), "requests": nreq, "bad": nbad})

    out_routes = []
    for i in sorted(range(len(routes)), key=lambda i: (-count[i], routes[i].encode())):
        ms = sorted(lat[i])
        pct = {p: (percentile(ms, p) if ms else None) for p in (50, 95, 99)}
        out_routes.append({"route": routes[i], "count": count[i], "4xx": c4[i], "5xx": c5[i],
                           "rate_4xx": c4[i] / count[i], "rate_5xx": c5[i] / count[i],
                           "p50": pct[50], "p95": pct[95], "p99": pct[99], "bytes": nbytes[i]})
    slow.sort(key=lambda x: (x[0], x[1]))
    print(json.dumps({
        "requests": sum(count), "bad_lines": bad, "files": files, "routes": out_routes,
        "hours": [{"hour": time.strftime("%Y-%m-%dT%H", time.gmtime(h * 3600)), "count": hours[h]} for h in sorted(hours)],
        "slowest": [x[2] for x in slow[:SLOWEST]], "first_bad": first_bad}))


main()
