#!/bin/bash
# etl end to end: kio's checks and tests, then migrate.kio and three shipped nights of import.kio
# on fixed clocks against a fresh database; the report, the log, the tables (read by Python's
# sqlite3) and the diff (against the system's `diff -u`) checked independently of kio; a night
# replayed byte for byte; an earlier night refused. KIO=path/to/kio.
set -euo pipefail
status=1
KIO=${KIO:-kio}
cd "$(dirname "$0")"
store=$(mktemp -d)
trap 'rm -rf "$store"; exit $status' EXIT
n=0
want() { [ "$2" = "$3" ] || { echo "FAIL $1: want '$3', got '$2'"; exit 1; }; n=$((n + 1)); }
has() { case "$2" in *"$3"*) n=$((n + 1)) ;; *) echo "FAIL $1: want '$3' in '$2'"; exit 1 ;; esac; }
hasnt() { case "$2" in *"$3"*) echo "FAIL $1: '$3' in '$2'"; exit 1 ;; *) n=$((n + 1)) ;; esac; }

# ---- kio: the programs check against their grants; the tests pass.
"$KIO" check import.kio --grants import.grants >/dev/null || { "$KIO" check import.kio --grants import.grants; exit 1; }
"$KIO" check migrate.kio >/dev/null || { "$KIO" check migrate.kio; exit 1; }
"$KIO" test suite.kio --grants tests.grants >/dev/null || { "$KIO" test suite.kio --grants tests.grants; exit 1; }
want "authority" "$("$KIO" check import.kio | head -1)" \
    'main                   : conf read, inbox read, db query transaction, reports write, now now_ms, out write'
# The grants hold: the import cannot run on a read-only database, and nothing can write conf or inbox.
grep -v '^--db ' import.grants >"$store/ro.grants"
want "import on :ro" "$("$KIO" check import.kio --grants "$store/ro.grants" --db db=x.db:ro 2>&1 | head -1)" \
    'kio: `db` is granted read-only but `main` can call `db transaction`'

# ---- three nights on a fresh database
db=$store/etl.db
mkdir "$store/reports"
jv='import json,sys; d=json.load(sys.stdin); print(d["value"] if d["ok"] else "ERR " + d["errors"][0]["message"])'
grep -v -e '^--db ' -e '^--dir reports=' -e '^--dir conf=' -e '^--clock ' -e '^--log ' import.grants >"$store/import.grants"
conf=conf; logto=$store/etl.log
# night DAY: import.kio at 02:00 UTC that day, its value or its error.
night() {
    "$KIO" run import.kio --grants "$store/import.grants" --dir conf="$conf:ro" --db db="$db" --dir reports="$store/reports" \
        --clock now=fixed:${1}T02:00:00Z --log out="$logto" --audit "$store/audit.jsonl" --json | python3 -c "$jv"
}
sql() { python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(" ".join("|".join(str(v) for v in r) for r in c.execute(sys.argv[2])))' "$db" "$1"; }
migrate() { "$KIO" run migrate.kio --db db="$db" --json | python3 -c "$jv"; }

want "unmigrated" "$(night 2026-01-05)" "ERR the database schema is not this job's; run migrate.kio first"
want "no report yet" "$(ls "$store/reports")" ""
want "migrate" "$(migrate)" "applied 1, 2"
want "migrate again" "$(migrate)" "up to date"

want "night 1" "$(night 2026-01-05)" \
    "2026-01-05: customers 5 loaded, 0 rejected (first import); orders 5 loaded, 1 rejected (first import); report 2026-01-05.html"
want "night 2" "$(night 2026-01-06)" \
    "2026-01-06: customers 5 loaded, 1 rejected (+1 -1 ~1 since 2026-01-05); orders 6 loaded, 1 rejected (+1 -0 ~3 since 2026-01-05); report 2026-01-06.html"
want "customers after 2" "$(sql 'SELECT id, email, signup_date FROM customers ORDER BY id')" \
    "1|ada@example.com|2025-03-14 2|grace.hopper@example.com|2025-11-02 3|emile@example.fr|2025-07-01 5|lise@example.de|2025-11-07 6|alan@example.co.uk|2026-01-05"
want "orders after 2" "$(sql 'SELECT id, status, placed_at FROM orders WHERE id IN (1002, 1004, 1005)')" \
    "1002|paid|2026-01-04T18:05:00.000Z 1004|shipped|2026-01-04T20:10:00.000Z 1005|cancelled|2026-01-04T22:40:00.000Z"
orders2=$(sql 'SELECT * FROM orders ORDER BY id')

# Night 3: orders refused (4 of 5 rows bad), so main is Err (exit 1) and the orders table is untouched.
want "night 3" "$(night 2026-01-07)" \
    "ERR 2026-01-07: customers 6 loaded, 0 rejected (+1 -0 ~1 since 2026-01-06); orders refused: 4 of 5 rows rejected, over max_reject_pct 20; report 2026-01-07.html"
code=0; "$KIO" run import.kio --grants "$store/import.grants" --dir conf=conf:ro --db db="$db" --dir reports="$store/reports" \
    --clock now=fixed:2026-01-07T02:00:00Z --log out="$store/etl.log" >/dev/null 2>&1 || code=$?
want "night 3 exit" "$code" 1
want "orders kept" "$(sql 'SELECT * FROM orders ORDER BY id')" "$orders2"
want "runs" "$(sql "SELECT source, status FROM runs WHERE day = '2026-01-07' ORDER BY source")" \
    "customers|loaded orders|refused: 4 of 5 rows rejected, over max_reject_pct 20"
want "rejects" "$(sql "SELECT line, errors FROM rejects WHERE source = 'orders' AND day = '2026-01-07' AND line = 6")" \
    '6|/cents: expected integer, got string "abc"'

# The report: the new row escaped, the refusal, its rejected rows.
r7=$(cat "$store/reports/2026-01-07.html")
has "escaped" "$r7" "+8,&lt;script&gt;alert(1)&lt;/script&gt;,x@example.com,NL,2026-01-06,false"
hasnt "no raw script" "$r7" "<script>"
has "refusal" "$r7" "Refused: 4 of 5 rows rejected, over max_reject_pct 20. The table is unchanged."
has "reject row" "$r7" "<tr><td>5</td><td>/status: &quot;refunded&quot; is not one of"
# The diff in the report is what the system's diff -u writes for the two snapshots in the database.
snap() { python3 -c 'import sqlite3,sys; sys.stdout.write(sqlite3.connect(sys.argv[1]).execute("SELECT body FROM snapshots WHERE source = ? AND day = ?", (sys.argv[2], sys.argv[3])).fetchone()[0])' "$db" "$1" "$2"; }
for d in 6 7; do snap customers 2026-01-0$d >"$store/c$d.csv"; done
diff -U1 --label customers@2026-01-06 --label customers@2026-01-07 "$store/c6.csv" "$store/c7.csv" >"$store/want.diff" || true
python3 -c 'import html,re,sys; print(html.unescape(re.search(r"<pre>(.*?)</pre>", open(sys.argv[1]).read(), re.S).group(1)), end="")' \
    "$store/reports/2026-01-07.html" >"$store/got.diff"
cmp -s "$store/want.diff" "$store/got.diff" || { echo "FAIL report diff differs from diff -u"; diff "$store/want.diff" "$store/got.diff"; exit 1; }
n=$((n + 1))
# The snapshot is the table: Python's csv reads it back as the table's rows.
want "snapshot is the table" "$(python3 -c 'import csv,sys; r=list(csv.reader(open(sys.argv[1]))); print(len(r) - 1, r[0][:3], r[2][1])' "$store/c7.csv")" \
    "6 ['id', 'name', 'email'] Hopper, Grace"

# The log: one line per rejected row and per source, at the right level.
log=$(cat "$store/etl.log")
has "log loaded" "$log" "level=info msg=loaded job=shop-nightly day=2026-01-06 source=orders read=7 loaded=6 rejected=1 added=1 removed=0 changed=3"
has "log reject" "$log" 'level=warn msg="row rejected" job=shop-nightly day=2026-01-06 source=orders line=8 errors="/id: duplicate key `1007` (first at line 7)"'
has "log refused" "$log" 'level=error msg=refused job=shop-nightly day=2026-01-07 source=orders reason="4 of 5 rows rejected, over max_reject_pct 20" rejected=4'

# A replay of night 3 changes nothing: the same report byte for byte, the same log lines.
cp "$store/reports/2026-01-07.html" "$store/r7.html"
: >"$store/etl.log"
night 2026-01-07 >/dev/null || true   # Err: orders are refused again
cmp -s "$store/r7.html" "$store/reports/2026-01-07.html" || { echo "FAIL replay changed the report"; exit 1; }
n=$((n + 1))
want "replay log" "$(grep -c . "$store/etl.log")" 8
want "replay rejects" "$(sql 'SELECT count(*) FROM rejects')" 7
# An earlier night cannot replace a later one's tables.
want "earlier night" "$(night 2026-01-05)" \
    "ERR 2026-01-05: customers refused: the last import was 2026-01-07; an earlier night cannot replace the table; orders refused: the last import was 2026-01-06; an earlier night cannot replace the table; report 2026-01-05.html"
want "customers kept" "$(sql 'SELECT group_concat(id) FROM customers')" "1,2,3,5,6,8"

# The audit log: every call on a granted capability; the inbox only read.
want "audit caps" "$(python3 -c 'import json,sys; print(" ".join(sorted({l["cap"] + "." + l["method"] for l in map(json.loads, open(sys.argv[1])) if l.get("event") == "call"})))' "$store/audit.jsonl")" \
    "conf.read db.query db.transaction inbox.read now.now_ms out.write reports.write"
hasnt "nothing denied" "$(cat "$store/audit.jsonl")" '"result":"denied"'

# JSON log lines: the same night with log_format = "json" in a copy of conf, through a `:json` log.
cp -R conf "$store/conf"
sed 's/^log_format = "logfmt"/log_format = "json"/' conf/etl.toml >"$store/conf/etl.toml"
conf=$store/conf; logto=$store/etl.jsonl:json
has "json night" "$(night 2026-01-07)" "orders refused"
want "json log" "$(python3 -c 'import json,sys; ls=[json.loads(l) for l in open(sys.argv[1])]; r=[l for l in ls if l["msg"] == "row rejected"][1]; print(len(ls), r["level"], r["line"], r["errors"])' "$store/etl.jsonl")" \
    '8 warn 4 /currency: "gbp" is not one of ["EUR","GBP","USD"]'
echo "ok: $n checks"
status=0
