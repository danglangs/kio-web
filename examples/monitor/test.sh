#!/bin/bash
# monitor end to end: kio's checks and tests, then the four programs against target.py on two
# ports, one `Http` grant over both (services whose answers the script sets), and hook.py (a
# webhook receiver that verifies each alert's token with Python's hmac): migrate, checker passes
# on fixed clocks, a target outside the grant denied, alerts delivered and retried, and the status
# page and API on a read-only database. KIO=path/to/kio.
set -euo pipefail
status=1
KIO=${KIO:-kio}
cd "$(dirname "$0")"
store=$(mktemp -d)
pids=
trap 'for p in $pids; do kill $p 2>/dev/null; wait $p 2>/dev/null || true; done; rm -rf "$store"; exit $status' EXIT
n=0
want() { [ "$2" = "$3" ] || { echo "FAIL $1: want '$3', got '$2'"; exit 1; }; n=$((n + 1)); }
has() { case "$2" in *"$3"*) n=$((n + 1)) ;; *) echo "FAIL $1: want '$3' in '$2'"; exit 1 ;; esac; }
port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

# ---- kio: every program checks against its grants file; the tests pass.
for p in checker notifier server; do
    "$KIO" check $p.kio --grants $p.grants >/dev/null || { "$KIO" check $p.kio --grants $p.grants; exit 1; }
done
"$KIO" check migrate.kio >/dev/null || { "$KIO" check migrate.kio; exit 1; }
"$KIO" test suite.kio --grants tests.grants >/dev/null || { "$KIO" test suite.kio --grants tests.grants; exit 1; }
# The split of authority is enforced: a read-only database refuses the checker and the notifier.
grep -v '^--db ' checker.grants >"$store/ro.grants"
want "checker on :ro" "$("$KIO" check checker.kio --grants "$store/ro.grants" --db db=x.db:ro 2>&1 | head -1)" \
    'kio: `db` is granted read-only but `main` can call `db transaction`'
grep -v '^--hmac ' notifier.grants >"$store/verify.grants"
want "notifier on :verify" "$("$KIO" check notifier.kio --grants "$store/verify.grants" --hmac key=env:K:verify 2>&1 | head -1)" \
    'kio: `key` is granted `:verify` but the program can sign with it'

# ---- the services
# api's target and search's on two ports (two origins of one grant); a third, never granted.
tport=$(port); tport2=$(port); tport3=$(port); hport=$(port); sport=$(port)
python3 target.py "$tport" "$store/target.log" & pids="$pids $!"
python3 target.py "$tport2" "$store/target2.log" & pids="$pids $!"
python3 target.py "$tport3" "$store/target3.log" & pids="$pids $!"
printf 'monitor-e2e-key-%s\n' "$$" >"$store/hook.key"
export MONITOR_KEY=$(head -1 "$store/hook.key")
python3 hook.py "$hport" "$store/hook.log" "$store/hook.key" & pids="$pids $!"
: >"$store/target.log"; : >"$store/target2.log"; : >"$store/target3.log"; : >"$store/hook.log"
for i in $(seq 50); do
    curl -s -o /dev/null "http://127.0.0.1:$tport/up" && curl -s -o /dev/null "http://127.0.0.1:$tport2/up" \
        && curl -s -o /dev/null "http://127.0.0.1:$tport3/up" && curl -s -o /dev/null -X POST -d ok "http://127.0.0.1:$hport/_mode" && break
    sleep 0.1
done
: >"$store/target.log"; : >"$store/target2.log"; : >"$store/target3.log"
# set_target PORT PATH CODE
set_target() { curl -s -o /dev/null -X POST -d "$2 $3" "http://127.0.0.1:$1/_set"; }
hook_mode() { curl -s -o /dev/null -X POST -d "$1" "http://127.0.0.1:$hport/_mode"; }
db=$store/monitor.db
jv='import json,sys; d=json.load(sys.stdin); print(d["value"] if d["ok"] else "ERR " + d["errors"][0]["message"])'
# The shipped conf with each target's origin a local port.
mkdir "$store/conf"
cp conf/status.html "$store/conf/"
sed -e "s|https://api.example|http://127.0.0.1:$tport|" -e "s|https://search.example|http://127.0.0.1:$tport2|" \
    conf/monitor.toml >"$store/conf/monitor.toml"
grep -v -e '^--dir ' -e '^--db ' -e '^--http ' -e '^--clock ' -e '^--log ' checker.grants >"$store/checker.grants"
grep -v -e '^--db ' -e '^--http ' notifier.grants >"$store/notifier.grants"
# checker TIME [CONF DB]: one pass at that fixed time; one grant, both targets' origins.
checker() {
    "$KIO" run checker.kio --grants "$store/checker.grants" --dir conf="${2:-$store/conf}:ro" --db db="${3:-$db}" \
        --http target=http://127.0.0.1:$tport,http://127.0.0.1:$tport2 \
        --clock clock=fixed:$1 --log out="$store/checker.log" --audit "$store/audit.log" --json 2>>"$store/stderr" | python3 -c "$jv"
}
# notifier: one pass on the system clock (the receiver checks exp against its own).
notifier() {
    "$KIO" run notifier.kio --grants "$store/notifier.grants" --db db="$db" --http hook=http://127.0.0.1:$hport \
        --json 2>>"$store/stderr" | python3 -c "$jv"
}
migrate() { "$KIO" run migrate.kio --db db="${1:-$db}" --json 2>>"$store/stderr" | python3 -c "$jv"; }
# hits LOG PATH
hits() { grep -c "^GET $2 " "$store/$1" || true; }
recv() { grep -c "^RECV $1 " "$store/hook.log" || true; }

# Before migrate.kio, the checker refuses and changes nothing.
want "unmigrated" "$(checker 2026-01-05T10:00:00Z)" 'ERR the database schema is not this program'"'"'s; run migrate.kio first'
want "migrate" "$(migrate)" "applied 1, 2, 3, 4"
want "migrate again" "$(migrate)" "up to date"
# A bad setting is refused at its line, by its path into the array of targets.
mkdir "$store/bad"
sed -e '34s/2000/"2s"/' "$store/conf/monitor.toml" >"$store/bad/monitor.toml"
want "bad conf" "$(checker 2026-01-05T10:00:00Z "$store/bad")" 'ERR monitor.toml: line 34, column 14: `targets.1.timeout_ms` must be an integer, found a string'

# A target on a third port, outside the grant: denied, nothing sent, audited.
mkdir "$store/conf3"
sed -e '/^\[\[targets\]\]/,$d' conf/monitor.toml >"$store/conf3/monitor.toml"
printf '[[targets]]\nname = "other"\nurl = "http://127.0.0.1:%s/health"\nschedule = "* * * * *"\n' "$tport3" >>"$store/conf3/monitor.toml"
want "migrate other" "$(migrate "$store/other.db")" "applied 1, 2, 3, 4"
want "denied" "$(checker 2026-01-05T10:00:00Z "$store/conf3" "$store/other.db")" "checked 1: other unknown; alerts 0"
want "third port not hit" "$(wc -l <"$store/target3.log" | tr -d ' ')" 0
has "denied logged" "$(cat "$store/checker.log")" "target=other ok=false status=0 tries=1 state=unknown error=\"denied (1 tries, not retryable)\""
has "audit grant" "$(head -1 "$store/audit.log")" "\"name\":\"target\",\"kind\":\"Http\",\"target\":\"http://127.0.0.1:$tport http://127.0.0.1:$tport2\""
has "audit denied" "$(grep '"cap":"target"' "$store/audit.log")" "\"arg\":\"http://127.0.0.1:$tport3/health\",\"bytes\":0,\"result\":\"denied\""

# Both targets are due on the first pass; at 10:01 only the every-minute one.
want "first pass" "$(checker 2026-01-05T10:00:00Z)" "checked 2: api up, search up; alerts 0"
want "same minute" "$(checker 2026-01-05T10:00:30Z)" "checked 0; alerts 0"
want "one per port" "$(hits target.log /health) $(hits target2.log /search/health)" "1 1"
set_target $tport2 /search/health 500
want "10:01" "$(checker 2026-01-05T10:01:00Z)" "checked 1: api up; alerts 0"
want "search not hit" "$(hits target2.log /search/health)" 1
# search fails at 10:05 (3 tries, retried by libs/retry; the fixed clock sleeps without waiting)
# and is down at 10:10: one alert.
want "10:05" "$(checker 2026-01-05T10:05:00Z)" "checked 2: api up, search up; alerts 0"
want "retried" "$(hits target2.log /search/health)" 4
want "10:10" "$(checker 2026-01-05T10:10:00Z)" "checked 2: api up, search down; alerts 1: search:1 down"
want "10:10 again" "$(checker 2026-01-05T10:10:59Z)" "checked 0; alerts 0"
has "checker log" "$(cat "$store/checker.log")" "level=warn msg=check target=search ok=false status=500 tries=3 state=down"

# Delivery: one signed POST, verified by hook.py.
want "deliver" "$(notifier)" "sent 1, failed 0"
want "received" "$(grep '^RECV' "$store/hook.log")" "RECV search:1 down search"
want "idle" "$(notifier)" "sent 0, failed 0"
# api answers 200 but `degraded`: down after two checks; the hook answers 500 once, then the
# alert is retried after jobqueue's 5 s backoff and applied once.
set_target $tport /health degraded
want "11" "$(checker 2026-01-05T10:11:00Z)" "checked 1: api up; alerts 0"
want "12" "$(checker 2026-01-05T10:12:00Z)" "checked 1: api down; alerts 1: api:1 down"
hook_mode 500
want "hook 500" "$(notifier)" "sent 0, failed 1"
hook_mode ok
want "backoff" "$(notifier)" "sent 0, failed 0"
sleep 5.2
want "retried" "$(notifier)" "sent 1, failed 0"
want "api:1 twice, applied once" "$(recv api:1) $(grep -c '^APPLY api:1$' "$store/hook.log")" "2 1"
# A token under the wrong key is refused by the receiver: the alert waits, then goes out.
set_target $tport2 /search/health 200
want "15" "$(checker 2026-01-05T10:15:00Z)" "checked 2: api down, search up; alerts 1: search:2 up"
want "wrong key" "$(MONITOR_KEY=wrong-key notifier)" "sent 0, failed 1"
want "refused" "$(grep -c '^BAD signature$' "$store/hook.log")" 1
sleep 5.2
want "right key" "$(notifier)" "sent 1, failed 0"
want "all received" "$(grep '^RECV' "$store/hook.log" | sort -u | tr '\n' ' ')" "RECV api:1 down api RECV search:1 down search RECV search:2 up search "
echo "ok: $n checks (programs)"

# ---- the server, on the same database read-only
grep -v -e '^--dir ' -e '^--db ' -e '^--log ' -e '^--listen ' server.grants >"$store/server.grants"
"$KIO" run server.kio --grants "$store/server.grants" --dir conf="$store/conf:ro" --db db="$db:ro" --log out="$store/server.log" \
    --listen "[::]:$sport" >/dev/null 2>>"$store/stderr" & pids="$pids $!"
# Dual-stack: the same server from 127.0.0.1 and from ::1, two client addresses.
base=http://127.0.0.1:$sport
base6=http://[::1]:$sport
for i in $(seq 50); do curl -s -o /dev/null "$base/api/targets" -H 'x-api-key: demo-key' && break; sleep 0.2; done
k=(-H 'x-api-key: demo-key')
get() { curl -s -w ' %{http_code}' "${k[@]}" "$base$1"; }
js() { sed 's/ [0-9]*$//' | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
want "targets" "$(get /api/targets | js '" ".join(t["name"]+"="+t["state"] for t in d["targets"])')" "api=down search=up"
want "urls" "$(get /api/targets | js '" ".join(t["url"] for t in d["targets"])')" "http://127.0.0.1:$tport/health http://127.0.0.1:$tport2/search/health"
want "uptime" "$(get /api/targets | js 'd["targets"][1]["uptime_pct"]')" 50
want "one target" "$(get '/api/targets/search?limit=2' | js '" ".join(str(c["ok"]) for c in d["checks"])')" "True False"
want "last error" "$(get /api/targets/api | js 'd["last"]["error"]')" '`status` is `degraded`, expected `ok`'
want "alerts" "$(get /api/alerts | js 'd["counts"]["done"], [a["id"] for a in d["alerts"]]')" "3 ['search:2', 'api:1', 'search:1']"
want "404" "$(get /api/targets/nope)" '{"error":"no target `nope`"} 404'
want "405" "$(curl -s -o /dev/null -D - -X DELETE "${k[@]}" $base/api/targets | tr -d '\r' | grep -iE '^(HTTP|allow)' | tr '\n' ' ')" "HTTP/1.1 405 Method Not Allowed allow: GET, HEAD "
page=$(get /)
has "page" "$page" "<title>Example services</title>"
has "page banner" "$page" "Some targets are down."
has "page markdown" "$page" "<strong>two hosts</strong>"
has "page status" "$page" " 200"
heads=$(curl -s -o /dev/null -D - "${k[@]}" -H 'x-request-id: e2e-1' $base/ | tr -d '\r')
has "csp" "$heads" "content-security-policy: default-src 'none'; style-src 'unsafe-inline'"
has "nosniff" "$heads" "x-content-type-options: nosniff"
has "request id" "$heads" "x-request-id: e2e-1"
has "access log" "$(cat "$store/server.log")" "level=info msg=request request_id=e2e-1 method=GET path=/ status=200"
has "access log 404" "$(cat "$store/server.log")" "level=warn msg=request request_id="
# The checker writes while the server runs; the server sees it at once.
want "16" "$(checker 2026-01-05T10:16:00Z)" "checked 1: api down; alerts 0"
want "live" "$(get /api/targets/api | js 'd["last"]["at"]')" "2026-01-05T10:16:00.000Z"
# Callers without a listed key share a bucket of 20 per address: 127.0.0.1's 21st in a burst is
# 429 with retry-after; ::1 has its own.
# Send until the first refusal, so a bucket refilling meanwhile cannot hide it; its headers carry retry-after.
limited=; for i in $(seq 200); do r=$(curl -s -o /dev/null -D - -w 'code:%{http_code}' $base/api/targets | tr -d '\r'); case "$r" in *code:429) limited=$r; break ;; esac; done
has "anon 429" "$limited" "code:429"
has "retry-after" "$limited" "retry-after: "
want "other peer" "$(curl -s -o /dev/null -w '%{http_code}' $base6/api/targets)" 200
want "listed key unaffected" "$(get /api/targets | sed 's/.* //')" 200
echo "ok: $n checks (with server)"
status=0
