#!/bin/bash
# search end to end: kio's checks and tests, the split of authority, then index.kio over a copy of
# kio's docs (48 files) and a rerun that indexes nothing, one changed file reindexed alone (one
# transaction in the audit log), and site.kio under --listen on the read-only index: known queries'
# top hits, marks, the page, errors, and a change seen without a restart. KIO=path/to/kio.
set -euo pipefail
status=1
KIO=${KIO:-kio}
cd "$(dirname "$0")"
store=$(mktemp -d)
server=
stop() { if [ -n "$server" ]; then kill $server 2>/dev/null; wait $server 2>/dev/null || true; server=; fi; }
trap 'stop; rm -rf "$store"; exit $status' EXIT
n=0
want() { [ "$2" = "$3" ] || { echo "FAIL $1: want '$3', got '$2'"; exit 1; }; n=$((n + 1)); }
has() { case "$2" in *"$3"*) n=$((n + 1)) ;; *) echo "FAIL $1: want '$3' in '$2'"; exit 1 ;; esac; }
jv='import json,sys; d=json.load(sys.stdin); print(d["value"] if d["ok"] else "ERR " + d["errors"][0]["message"])'

# ---- kio: each program checks against its grants; the tests pass.
"$KIO" check index.kio --grants index.grants >/dev/null || { "$KIO" check index.kio --grants index.grants; exit 1; }
"$KIO" check site.kio --grants site.grants >/dev/null || { "$KIO" check site.kio --grants site.grants; exit 1; }
"$KIO" test suite.kio --grants tests.grants >/dev/null || { "$KIO" test suite.kio --grants tests.grants; exit 1; }
want "index authority" "$("$KIO" check index.kio --grants index.grants | grep '^main ' | sed 's/^main *: //')" "docs list read, db query transaction"
want "site authority" "$("$KIO" check site.kio --grants site.grants | grep '^main ' | sed 's/^main *: //')" \
    "req body header_names header_values method target, res send, db query, out write"
want "site init" "$("$KIO" check site.kio --grants site.grants | grep '^init ' | sed 's/^init *: //')" "conf read"
want "index on :ro" "$("$KIO" check index.kio --grants index.grants --db db=x.db:ro 2>&1 | head -1)" \
    'kio: `db` is granted read-only but `main` can call `db transaction`'

# ---- the index
cp -R testdata/docs "$store/docs"
db=$store/search.db
index() { "$KIO" run index.kio --dir docs="$store/docs:ro" --db db="$db" --json "$@" 2>>"$store/stderr" | python3 -c "$jv"; }
want "index" "$(index)" 48
want "rerun" "$(index)" 0
printf '\nA zyzzyva is a weevil.\n' >>"$store/docs/proposals/fuel-model.md"
want "one changed" "$(index --audit "$store/reindex.log")" 1
want "one transaction" "$(grep -c '"method":"transaction"' "$store/reindex.log")" 1

# ---- the site, on the index read-only
grep -v -e '^--dir ' -e '^--db ' -e '^--log ' -e '^--listen ' site.grants >"$store/site.grants"
"$KIO" run site.kio --grants "$store/site.grants" --dir conf=conf:ro --db db="$db:ro" --log out="$store/server.log" \
    --audit "$store/audit.log" --listen 127.0.0.1:0 >"$store/server.out" 2>&1 & server=$!
base=
for i in $(seq 50); do
    port=$(sed -n 's/^listening on .*:\([0-9]*\)$/\1/p' "$store/server.out")
    [ -n "$port" ] && { base=http://127.0.0.1:$port; break; }
    sleep 0.2
done
[ -n "$base" ] || { echo "server did not start"; cat "$store/server.out"; exit 1; }
# api QUERY EXPR: EXPR over the JSON reply `d` and its hits `h`
api() { curl -s "$base/api?q=$1" | python3 -c "import json,sys; d=json.load(sys.stdin); h=d.get('hits', []); print($2)"; }
top() { api "$1" '" | ".join(x["path"] + " # " + x["heading"] for x in h[:'"$2"'])'; }

want "capability grant" "$(top capability+grant 1)" "proposals/cap-groups.md # What must survive"
has "fuel" "$(top fuel 3)" "proposals/fuel-model.md # "
want "contended" "$(top contended 1)" "guide.md # Kv"
want "ten at most" "$(api fuel 'len(h)')" 10
want "ranked" "$(api fuel 'all(h[i]["score"] >= h[i + 1]["score"] for i in range(len(h) - 1))')" True
want "terms" "$(api 'Capability,GRANT+grant' 'd["terms"]')" "['capability', 'grant']"
has "marked" "$(api contended 'h[0]["snippet"]')" "<mark>contended</mark>"
want "all required" "$(api 'contended+zyzzyva' 'len(h)')" 0
want "reindexed, no restart" "$(top zyzzyva 1)" "proposals/fuel-model.md # For the maintainer"
page=$(curl -s "$base/?q=contended")
has "page" "$page" '<h2>Kv</h2><p class="path">guide.md</p>'
has "page marks" "$page" "<mark>contended</mark>"
has "page escapes" "$(curl -s "$base/?q=%3Cb%3Ex")" 'value="&lt;b&gt;x"'
has "no match" "$(curl -s "$base/?q=zzzqqq")" "No section holds every term."
want "nine terms" "$(curl -s -w ' %{http_code}' "$base/api?q=a+b+c+d+e+f+g+h+i")" \
    '{"error":"a query has at most 8 terms, this one 9; every term must match, so drop the least specific"} 400'
want "no q" "$(curl -s -w ' %{http_code}' "$base/api")" '{"error":"`q` is required: /api?q=capability+grant"} 400'
want "404" "$(curl -s -o /dev/null -w '%{http_code}' "$base/nope")" 404
want "405" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$base/api?q=x")" 405
has "access log" "$(cat "$store/server.log")" "level=info msg=request method=GET path=/api status=200"
want "no query logged" "$(grep -c 'contended' "$store/server.log" || true)" 0
stop
echo "ok: $n checks"
status=0
