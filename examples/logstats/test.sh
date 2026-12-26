#!/bin/bash
# logstats end to end: kio's checks and tests, the authority (logs read-only, out written), then
# reports on generated logs checked against reference.py: testdata/logs, 1 KB of NDJSON beside
# 1 KB of the common log format, and 10 MB of NDJSON; with KIO_FULL=1 also 200 MB of NDJSON under
# the default --memory. Prints fuel, wall time and peak memory for each. KIO=path/to/kio;
# LOGSTATS_DATA=dir keeps the generated logs there (else a temporary directory).
set -euo pipefail
status=1
KIO=${KIO:-kio}
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"; exit $status' EXIT
data=${LOGSTATS_DATA:-$tmp/data}
n=0
want() { [ "$2" = "$3" ] || { echo "FAIL $1: want '$3', got '$2'"; exit 1; }; n=$((n + 1)); }

# ---- kio: the program checks against its grants; the tests pass.
"$KIO" check logstats.kio --grants logstats.grants >/dev/null || { "$KIO" check logstats.kio --grants logstats.grants; exit 1; }
"$KIO" test suite.kio --grants tests.grants >/dev/null || { "$KIO" test suite.kio --grants tests.grants; exit 1; }
want "authority" "$("$KIO" check logstats.kio --grants logstats.grants | grep '^main ' | sed 's/^main *: //')" \
    "logs list read_range, out write"
want "out on :ro" "$("$KIO" check logstats.kio --grants logstats.grants --dir out=testdata:ro 2>&1 | head -1)" \
    'kio: `out` is granted `:ro` but the program can write it (`out write`)'

# report NAME DIR [flags]: logstats.kio and reference.py on DIR, the same report.json
report() {
    local name=$1 dir=$2
    shift 2
    mkdir -p "$tmp/out-$name"
    "$KIO" run logstats.kio --dir logs="$dir:ro" --dir out="$tmp/out-$name" --json "$@" >"$tmp/$name.json" 2>/dev/null || true
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); u=d["used"]
if not d["ok"]: sys.exit("FAIL %s: %s" % (sys.argv[2], d["errors"][0]["message"]))
print("%-9s %10d requests  %14s fuel  %7.0f ms  %5.1f MB peak memory" % (sys.argv[2], int(d["value"]), format(u["fuel"], ","), u["ms"], u["peak_memory"] / 1e6))' \
        "$tmp/$name.json" "$name"
    python3 reference.py "$dir" >"$tmp/$name.py.json"
    python3 -c 'import json,sys; a=json.load(open(sys.argv[1])); b=json.load(open(sys.argv[2]))
bad=[k for k in a if a[k] != b.get(k)]
if bad: sys.exit("FAIL %s: report differs from reference.py in %s" % (sys.argv[3], bad))' \
        "$tmp/out-$name/report.json" "$tmp/$name.py.json" "$name"
    want "$name html rows" "$(grep -c '^<tr><td>' "$tmp/out-$name/report.html")" \
        "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sum(len(d[k]) for k in ("files","routes","slowest","hours","first_bad")))' "$tmp/out-$name/report.json")"
}

# ---- the reports, against reference.py
report testdata testdata/logs
mkdir -p "$data/small" "$data/10mb"
python3 gen.py "$data/small/a.log" 1000 --seed 1 --bad 7
python3 gen.py "$data/small/b.log" 1000 --seed 2 --bad 5 --format clf
report small "$data/small"
[ -s "$data/10mb/access.log" ] || python3 gen.py "$data/10mb/access.log" 10000000 --seed 1
report 10mb "$data/10mb"
want "10mb requests" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["value"])' "$tmp/10mb.json")" 87930
if [ "${KIO_FULL:-}" = 1 ]; then
    mkdir -p "$data/200mb"
    [ -s "$data/200mb/access.log" ] || python3 gen.py "$data/200mb/access.log" 200000000 --seed 2
    # the default --memory (256 MB); fuel and bytes moved raised for 200 MB
    report 200mb "$data/200mb" --fuel 100000000000 --io 300
    want "200mb under 16 MB" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["used"]["peak_memory"] < 16e6)' "$tmp/200mb.json")" True
fi
echo "ok: $n checks"
status=0
