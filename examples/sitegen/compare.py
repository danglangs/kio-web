"""Compares two builds of the site: the same files, and per page the same anchors, links and tables
(as many, each with as many rows).
    python3 compare.py PY_OUT KIO_OUT [--detail]"""
import os, sys
from html.parser import HTMLParser


class Links(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids, self.refs, self.tables = set(), [], []

    def handle_starttag(self, tag, attrs):
        if tag == "table":
            self.tables.append(0)
        elif tag == "tr":
            self.tables[-1] += 1
        a = dict(attrs)
        if "id" in a:
            self.ids.add(a["id"])
        for k in ("href", "src"):
            if a.get(k):
                self.refs.append(a[k])


def files(root):
    return sorted(os.path.relpath(os.path.join(d, f), root) for d, _, fs in os.walk(root) for f in fs)


def parse(path):
    p = Links()
    with open(path, encoding="utf-8") as f:
        p.feed(f.read())
    return p


a, b = sys.argv[1], sys.argv[2]
detail = "--detail" in sys.argv
bad = 0
if files(a) != files(b):
    print("files differ:", sorted(set(files(a)) ^ set(files(b))))
    bad += 1
for name in files(a):
    if not name.endswith(".html") or not os.path.exists(os.path.join(b, name)):
        continue
    pa, pb = parse(os.path.join(a, name)), parse(os.path.join(b, name))
    if pa.ids != pb.ids:
        bad += 1
        print(f"{name}: anchors: only build.py {sorted(pa.ids - pb.ids)[:20]}, only kio {sorted(pb.ids - pa.ids)[:20]}")
    if sorted(set(pa.refs)) != sorted(set(pb.refs)):
        bad += 1
        print(f"{name}: links: only build.py {sorted(set(pa.refs) - set(pb.refs))[:20]}, only kio {sorted(set(pb.refs) - set(pa.refs))[:20]}")
    elif detail and sorted(pa.refs) != sorted(pb.refs):
        print(f"{name}: link counts differ: build.py {len(pa.refs)}, kio {len(pb.refs)}")
    if pa.tables != pb.tables:
        bad += 1
        print(f"{name}: tables: build.py {len(pa.tables)}, kio {len(pb.tables)} (rows: {pa.tables} against {pb.tables})")
    if detail:
        print(f"{name}: {len(pa.ids)} anchors, {len(set(pa.refs))} distinct links, {len(pa.tables)} tables, {sum(pa.tables)} rows")
sys.exit(1 if bad else 0)
