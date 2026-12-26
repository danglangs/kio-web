#!/bin/bash
# sitegen end to end: kio's checks and tests, the authority (repo read-only, out the only write),
# then the site built from testdata/repo by sitegen.kio and by build.py (vendored there): the same
# files, and per page the same anchors and links (compare.py). A planted missing file, missing
# anchor and missing anchor on another page each fail the run with their line and write nothing.
# KIO=path/to/kio.
set -euo pipefail
status=1
KIO=${KIO:-kio}
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"; exit $status' EXIT
n=0
want() { [ "$2" = "$3" ] || { echo "FAIL $1: want '$3', got '$2'"; exit 1; }; n=$((n + 1)); }
has() { case "$2" in *"$3"*) n=$((n + 1)) ;; *) echo "FAIL $1: want '$3' in '$2'"; exit 1 ;; esac; }

# ---- kio: the program checks against its grants; the tests pass.
"$KIO" check sitegen.kio --grants sitegen.grants >/dev/null || { "$KIO" check sitegen.kio --grants sitegen.grants; exit 1; }
"$KIO" test suite.kio >/dev/null || { "$KIO" test suite.kio; exit 1; }
want "authority" "$("$KIO" check sitegen.kio --grants sitegen.grants | grep '^main ' | sed 's/^main *: //')" \
    "repo exists list read, out create_dir write"
want "out on :ro" "$("$KIO" check sitegen.kio --grants sitegen.grants --dir out=testdata:ro 2>&1 | head -1)" \
    'kio: `out` is granted `:ro` but the program can write it (`out write`)'

# ---- the site, by both, from the same copy
cp -R testdata/repo "$tmp/repo"
mkdir "$tmp/py" "$tmp/kio"
python3 "$tmp/repo/site/build.py" "$tmp/py" --no-playground >/dev/null
jv='import json,sys; d=json.load(sys.stdin); print(d["value"] if d["ok"] else "ERR " + d["errors"][0]["message"])'
build() { { "$KIO" run sitegen.kio --dir repo="$1:ro" --dir out="$2" --json 2>/dev/null || true; } | python3 -c "$jv"; }
want "pages" "$(build "$tmp/repo" "$tmp/kio")" 7
python3 compare.py "$tmp/py" "$tmp/kio" || { echo "FAIL compare"; exit 1; }
n=$((n + 1))
want "tables" "$(cat "$tmp"/kio/*.html | grep -o '<table>' | wc -l | tr -d ' ')" 35
want "a rerun" "$(build "$tmp/repo" "$tmp/kio")" 7

# ---- planted breaks: each fails with its line, and nothing is written
plant() {
    rm -rf "$tmp/bad" "$tmp/out" && cp -R testdata/repo "$tmp/bad" && mkdir "$tmp/out"
    printf '\n%s\n' "$1" >>"$tmp/bad/docs/guide.md"
    got=$(build "$tmp/bad" "$tmp/out")
    want "$2 fails" "${got:0:4}" "ERR "
    has "$2" "$got" "$3"
    want "$2 writes nothing" "$(ls "$tmp/out" | wc -l | tr -d ' ')" 0
}
plant '[x](no-such.md)' "missing file" "docs/guide.md: link to missing file: no-such.md (from docs/)"
plant '[x](#no-such-anchor)' "missing anchor" "guide.html: #no-such-anchor (no #no-such-anchor)"
plant '[x](first-job.md#no-such-anchor)' "anchor elsewhere" "guide.html: first-job.html#no-such-anchor (no #no-such-anchor)"
plant 'see [x](#no-such-anchor) and [y](#nor-this)' "each listed" "guide.html: #no-such-anchor (no #no-such-anchor)
guide.html: #nor-this (no #nor-this)"
# kio prints the error one link per line, each after the first indented
want "listed as lines" "$("$KIO" run sitegen.kio --dir repo="$tmp/bad:ro" --dir out="$tmp/out" 2>&1 >/dev/null | grep -A2 '^error: ')" \
    "error: broken links:
  guide.html: #no-such-anchor (no #no-such-anchor)
  guide.html: #nor-this (no #nor-this)"
echo "ok: $n checks"
status=0
