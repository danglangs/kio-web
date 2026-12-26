#!/bin/bash
# unzip end to end: kio's checks and tests, the authority (archive read-only, out written), then
# zips from Python's zipfile extracted and compared byte for byte with zipfile's own extraction,
# and malformed zips each refused with its message, writing nothing past the refused entry.
# KIO_FULL=1 adds a 50 MB entry and times Python's zipfile and unzip on it. KIO=path/to/kio;
# UNZIP_DATA=dir keeps the generated zips there (else a temporary directory).
set -euo pipefail
status=1
KIO=${KIO:-kio}
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"; exit $status' EXIT
data=${UNZIP_DATA:-$tmp/data}
n=0
want() { [ "$2" = "$3" ] || { echo "FAIL $1: want '$3', got '$2'"; exit 1; }; n=$((n + 1)); }

# ---- kio: the program checks against its grants; the tests pass.
"$KIO" check unzip.kio --grants unzip.grants >/dev/null || { "$KIO" check unzip.kio --grants unzip.grants; exit 1; }
"$KIO" test suite.kio --grants tests.grants >/dev/null || { "$KIO" test suite.kio --grants tests.grants; exit 1; }
want "authority" "$("$KIO" check unzip.kio --grants unzip.grants | grep '^main ' | sed 's/^main *: //')" \
    "archive read_range stat, out create_dir write, name get, mode get"
want "out on :ro" "$("$KIO" check unzip.kio --grants unzip.grants --dir out=testdata:ro 2>&1 | head -1)" \
    'kio: `out` is granted `:ro` but the program can write it (`out write`)'

python3 mkzips.py "$data" ${KIO_FULL:+--big}
cmp -s testdata/hello.zip "$data/hello.zip" || { echo "FAIL testdata/hello.zip differs from mkzips.py's"; exit 1; }
n=$((n + 1))

# run ARCHIVE_DIR ZIP OUT [flags]: unzip.kio extracting ZIP into a new OUT; --json to $tmp/run.json
run() {
    local dir=$1 zip=$2 out=$3
    shift 3
    rm -rf "$out" && mkdir -p "$out"
    "$KIO" run unzip.kio --dir archive="$dir:ro" --dir out="$out" --value name="$zip" --value mode=extract \
        --json "$@" >"$tmp/run.json" 2>/dev/null || true
}

# ---- good zips: the same tree as zipfile's extractall
good() {
    local zip=$1
    shift
    run "$data" "$zip" "$tmp/out" "$@"
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); u=d["used"]
if not d["ok"]: sys.exit("FAIL %s: %s" % (sys.argv[2], d["errors"][0]["message"]))
print("%-13s %-26s %14s fuel  %7.1f ms  %6.1f MB peak memory" % (sys.argv[2], d["value"], format(u["fuel"], ","), u["ms"], u["peak_memory"] / 1e6))' \
        "$tmp/run.json" "$zip"
    python3 compare.py "$data/$zip" "$tmp/out" || { echo "FAIL $zip: the tree differs from zipfile's"; exit 1; }
    n=$((n + 1))
}
for z in hello stored deflate1 deflate6 deflate9 many none; do good $z.zip; done

want "list" "$("$KIO" run unzip.kio --dir archive="$data:ro" --dir out="$tmp/out" --value name=deflate6.zip --value mode=list 2>/dev/null | sed -n '1p;5p;$p' | tr -s ' ' | tr '\n' '|')" \
    " size compressed method name| 300000 114479 deflate docs/text.txt|11 entries|"

# ---- malformed zips: the message, and the files written before the refused entry
bad() {
    local zip=$1 msg=$2 files=$3
    run "$data/bad" "$zip.zip" "$tmp/out"
    want "$zip" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("ok" if d["ok"] else d["errors"][0]["message"])' "$tmp/run.json")" "$msg"
    want "$zip files" "$(cd "$tmp/out" && find . -type f | sort | tr '\n' ' ')" "$files"
}
bad cut "cut.zip: not a zip file (no end of central directory record)" ""
bad truncated 'entry "text.txt": truncated' "./first.txt "
bad crc 'entry "text.txt": CRC-32 mismatch (computed f9043804, declared f9043805)' "./first.txt "
bad huffman 'entry "h.txt": bad code length code: over-subscribed' "./first.txt "
bad noeob 'entry "e.txt": bad literal/length code: no end-of-block code' "./first.txt "
bad distance 'entry "d.txt": distance 5 goes back past the start (1 decoded)' "./first.txt "
bad bomb 'entry "zeros.bin": declares 100000000 bytes, over the cap of 67108864' ""
bad liar 'entry "zeros.bin": inflates past its declared size' "./first.txt "
bad slip-dotdot 'entry "../evil.txt": the name has a `..` part' ""
bad slip-abs 'entry "/tmp/evil.txt": the name is absolute' ""
bad slip-backslash 'entry "a\..\evil.txt": the name has a backslash' ""
bad slip-drive 'entry "C:/evil.txt": the name starts with a drive letter' ""
bad slip-inner 'entry "a/../../evil.txt": the name has a `..` part' ""
bad encrypted 'entry "secret.txt": encrypted entries are not supported' ""
bad bzip2 'entry "b.txt": compression method 12 is not supported (stored and deflate are)' ""
bad zip64 "zip64.zip: ZIP64 archives are not supported (over 65,535 entries or 4 GB)" ""

if [ "${KIO_FULL:-}" = 1 ]; then
    # 50 MB: fuel past the default 10 G at the 64 MB cap, and --io for 25 MB read plus 50 MB written
    good big.zip --fuel 20000000000 --io 200
    python3 -I -c 'import sys, tempfile, time, zipfile
t = time.perf_counter()
with tempfile.TemporaryDirectory() as d:
    zipfile.ZipFile(sys.argv[1]).extractall(d)
    print("%-13s %-26s %14s       %7.1f ms" % ("zipfile", "(Python " + sys.version.split()[0] + ")", "", (time.perf_counter() - t) * 1000))' "$data/big.zip"
    if command -v unzip >/dev/null; then
        python3 -c 'import subprocess, sys, tempfile, time
with tempfile.TemporaryDirectory() as d:
    t = time.perf_counter()
    subprocess.run(["unzip", "-qo", sys.argv[1], "-d", d], check=True)
    print("%-13s %-26s %14s       %7.1f ms" % ("unzip", "(Info-ZIP, a process)", "", (time.perf_counter() - t) * 1000))' "$data/big.zip"
    fi
fi
echo "ok: $n checks"
status=0
