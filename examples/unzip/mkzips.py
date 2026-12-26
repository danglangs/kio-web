"""The zips test.sh extracts: mkzips.py DIR [--big]. Good archives from Python's zipfile (stored,
deflate levels 1/6/9, empty files, directories, unicode names, 1,000 entries; --big adds a 50 MB
entry), and malformed ones written byte by byte (bad/*.zip). Deterministic: the same bytes every run."""
import os, random, struct, sys, zipfile, zlib

out = sys.argv[1]
os.makedirs(os.path.join(out, "bad"), exist_ok=True)
DATE = (2026, 12, 1, 12, 0, 0)


def words(rng, n):
    vocab = [bytes(rng.choice(b"abcdefghijklmnopqrstuvwxyz") for _ in range(rng.randint(2, 10))) for _ in range(2000)]
    parts, size = [], 0
    while size < n:
        w = rng.choice(vocab) + (b"\n" if rng.random() < 0.08 else b" ")
        parts.append(w)
        size += len(w)
    return b"".join(parts)[:n]


def tree():
    rng = random.Random(1)
    return [
        ("readme.txt", b"hello, zip\n"),
        ("empty.txt", b""),
        ("docs/", None),
        ("docs/text.txt", words(rng, 300_000)),
        ("docs/empty/", None),
        ("bin/random.bin", rng.randbytes(100_000)),
        ("bin/zeros.bin", bytes(300_000)),
        ("bin/runs.bin", b"".join(bytes([i % 256]) * (i % 300) for i in range(2000))),
        ("na\u00efve/\u65e5\u672c\u8a9e.txt", "\u65e5\u672c\u8a9e\n".encode() * 50),
        ("emoji \U0001F600.txt", b"\xf0\x9f\x98\x80" * 10),
        ("deep/a/b/c/d/e.txt", b"e" * 70_000 + b"f" * 1000),
    ]


def write(path, files, method, level=None):
    with zipfile.ZipFile(path, "w") as z:
        for name, data in files:
            info = zipfile.ZipInfo(name, DATE)
            info.compress_type = method
            if data is None:
                info.external_attr = 0o40755 << 16
                z.writestr(info, b"")
            else:
                z.writestr(info, data, compress_type=method, compresslevel=level)


files = tree()
write(os.path.join(out, "stored.zip"), files, zipfile.ZIP_STORED)
for lv in (1, 6, 9):
    write(os.path.join(out, "deflate%d.zip" % lv), files, zipfile.ZIP_DEFLATED, lv)
rng = random.Random(2)
write(os.path.join(out, "many.zip"),
      [("d%02d/f%04d.txt" % (i % 37, i), words(rng, rng.randint(0, 3000))) for i in range(1000)],
      zipfile.ZIP_DEFLATED, 6)
write(os.path.join(out, "none.zip"), [], zipfile.ZIP_DEFLATED)
# testdata/hello.zip, the committed one (test.sh checks they are equal)
write(os.path.join(out, "hello.zip"), [("hello.txt", b"hello, zip\n"), ("dir/", None), ("dir/world.txt", b"world " * 20 + b"\n")],
      zipfile.ZIP_DEFLATED, 6)
if "--big" in sys.argv and not os.path.exists(os.path.join(out, "big.zip")):
    rng = random.Random(3)
    chunk = words(rng, 4_000_000) + rng.randbytes(1_000_000)
    big = (chunk * 10)[:50_000_000]
    write(os.path.join(out, "big.zip"), [("big.bin", big)], zipfile.ZIP_DEFLATED, 6)


# ---- malformed archives, written by hand
def raw_deflate(data, level=6):
    c = zlib.compressobj(level, zlib.DEFLATED, -15)
    return c.compress(data) + c.flush()


def ent(name, data, method=8, comp=None, crc=None, size=None, flags=0):
    """An entry: `comp` defaults to `data` compressed by `method`; crc and size to `data`'s."""
    if comp is None:
        comp = raw_deflate(data) if method == 8 else data
    return dict(name=name.encode(), comp=comp, method=method, flags=flags,
                crc=zlib.crc32(data) if crc is None else crc, size=len(data) if size is None else size)


def zipbytes(entries, total=None):
    body, cd = b"", b""
    for e in entries:
        off = len(body)
        body += struct.pack("<IHHHHHIIIHH", 0x04034B50, 20, e["flags"], e["method"], 0, 0x5B81,
                            e["crc"], len(e["comp"]), e["size"], len(e["name"]), 0) + e["name"] + e["comp"]
        cd += struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, 20, 20, e["flags"], e["method"], 0, 0x5B81,
                          e["crc"], len(e["comp"]), e["size"], len(e["name"]), 0, 0, 0, 0, 0, off) + e["name"]
    n = len(entries) if total is None else total
    return body + cd + struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, n, n, len(cd), len(body), 0)


class Bits:
    """A DEFLATE bit writer: values least significant bit first, Huffman codes most significant first."""
    def __init__(self):
        self.acc, self.n, self.out = 0, 0, bytearray()

    def put(self, v, k):
        self.acc |= v << self.n
        self.n += k
        while self.n >= 8:
            self.out.append(self.acc & 255)
            self.acc >>= 8
            self.n -= 8

    def code(self, c, k):
        self.put(int(format(c, "0%db" % k)[::-1], 2), k)

    def done(self):
        if self.n:
            self.out.append(self.acc & 255)
        return bytes(self.out)


def fixed_lit(b, sym):
    if sym < 144:
        b.code(0x30 + sym, 8)
    elif sym < 256:
        b.code(0x190 + sym - 144, 9)
    elif sym < 280:
        b.code(sym - 256, 7)
    else:
        b.code(0xC0 + sym - 280, 8)


def bad(name, entries, **kw):
    with open(os.path.join(out, "bad", name + ".zip"), "wb") as f:
        f.write(zipbytes(entries, **kw))


good = b"first entry\n"
text = words(random.Random(4), 20_000)

# cut in half: the end record is gone
whole = open(os.path.join(out, "deflate6.zip"), "rb").read()
open(os.path.join(out, "bad", "cut.zip"), "wb").write(whole[: len(whole) // 2])
# the deflate stream cut short, sizes and CRC as declared
bad("truncated", [ent("first.txt", good), ent("text.txt", text, comp=raw_deflate(text)[:2000]), ent("after.txt", good)])
# a wrong CRC on the second entry
bad("crc", [ent("first.txt", good), ent("text.txt", text, crc=zlib.crc32(text) ^ 1), ent("after.txt", good)])
# dynamic block: 19 code length codes all of length 1 (over-subscribed)
b = Bits(); b.put(1, 1); b.put(2, 2); b.put(0, 5); b.put(0, 5); b.put(15, 4)
for _ in range(19):
    b.put(1, 3)
bad("huffman", [ent("first.txt", good), ent("h.txt", b"x" * 10, comp=b.done() + bytes(8)), ent("after.txt", good)])
# dynamic block: literal/length code lengths with no end-of-block code. Code length codes 0 and 8
# of length 1 (HCLEN 5 covers RFC order 16, 17, 18, 0, 8): 0 is code 0, 8 is code 1. Literals
# 0-255 get length 8, symbol 256 length 0, the one distance length 8.
b = Bits(); b.put(1, 1); b.put(2, 2); b.put(0, 5); b.put(0, 5); b.put(1, 4)
for length in (0, 0, 0, 1, 1):
    b.put(length, 3)
for _ in range(256):
    b.code(1, 1)
b.code(0, 1); b.code(1, 1)
bad("noeob", [ent("first.txt", good), ent("e.txt", b"x" * 10, comp=b.done() + bytes(8)), ent("after.txt", good)])
# fixed block: 'a', then a match of length 3 at distance 5 with 1 byte out
b = Bits(); b.put(1, 1); b.put(1, 2)
fixed_lit(b, ord("a")); fixed_lit(b, 257); b.code(4, 5); b.put(0, 1); fixed_lit(b, 256)
bad("distance", [ent("first.txt", good), ent("d.txt", b"aaaa", comp=b.done()), ent("after.txt", good)])
# a bomb declared: 100 MB of zeros, over the 64 MB cap
zeros = bytes(100_000_000)
bad("bomb", [ent("first.txt", good), ent("zeros.bin", zeros), ent("after.txt", good)])
# a bomb that lies: declares 1,000 bytes, inflates to 10 MB
bad("liar", [ent("first.txt", good), ent("zeros.bin", bytes(1000), comp=raw_deflate(bytes(10_000_000))), ent("after.txt", good)])
for tag, name in [("slip-dotdot", "../evil.txt"), ("slip-abs", "/tmp/evil.txt"), ("slip-backslash", "a\\..\\evil.txt"),
                  ("slip-drive", "C:/evil.txt"), ("slip-inner", "a/../../evil.txt")]:
    bad(tag, [ent("first.txt", good), ent(name, good), ent("after.txt", good)])
bad("encrypted", [ent("first.txt", good), ent("secret.txt", good, flags=1), ent("after.txt", good)])
bad("bzip2", [ent("first.txt", good), ent("b.txt", good, method=12, comp=b"BZh9"), ent("after.txt", good)])
bad("zip64", [ent("first.txt", good)], total=0xFFFF)
