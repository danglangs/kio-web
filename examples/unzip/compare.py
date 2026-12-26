"""compare.py ZIP OUT: Python's zipfile extracts ZIP to a temporary directory; OUT must hold the
same tree, byte for byte (files and directories). Prints the differences and exits 1 on any."""
import os, sys, tempfile, zipfile


def walk(root):
    seen = {}
    for d, dirs, files in os.walk(root):
        for x in dirs:
            seen[os.path.relpath(os.path.join(d, x), root) + "/"] = None
        for x in files:
            with open(os.path.join(d, x), "rb") as f:
                seen[os.path.relpath(os.path.join(d, x), root)] = f.read()
    return seen


with tempfile.TemporaryDirectory() as ref:
    zipfile.ZipFile(sys.argv[1]).extractall(ref)
    want, got = walk(ref), walk(sys.argv[2])
bad = sorted(k for k in set(want) | set(got) if want.get(k, 0) != got.get(k, 0))
for k in bad[:10]:
    print("  %s: %s" % (k, "missing" if k not in got else "extra" if k not in want else "differs"))
sys.exit(1 if bad else 0)
