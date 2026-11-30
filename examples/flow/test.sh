#!/bin/sh
# flow F1.1: POST /events end to end: signatures, 202 after commit, replays, bad bodies, and that
# a restart keeps the rows. Signs with sign.py (Python hmac). Then F1.2: the worker against dest.py
# (dedup by Idempotency-Key): retries with backoff, a SIGKILL between POST and done, two workers.
# Then F1.3: the /jobs API behind a bearer token whose hash is in a read-only Kv.
# KIO=path/to/kio.
set -e
status=1
KIO=${KIO:-kio}
cd "$(dirname "$0")"
store=$(mktemp -d)
pid=
dest=
trap 'for p in $pid $dest; do kill $p 2>/dev/null; wait $p 2>/dev/null || true; done; rm -rf "$store"; exit $status' EXIT
export FLOW_KEY=flow_test_$$_0123456789abcdef
key=$FLOW_KEY
"$KIO" check app.kio --grants app.grants >/dev/null || { "$KIO" check app.kio --grants app.grants; exit 1; }
FLOW_KEY=$key "$KIO" test app.kio --grants test.grants >/dev/null || { "$KIO" test app.kio --grants test.grants; exit 1; }
"$KIO" check worker.kio --grants worker.grants >/dev/null || { "$KIO" check worker.kio --grants worker.grants; exit 1; }
FLOW_KEY=$key "$KIO" test worker.kio --grants test.grants >/dev/null || { FLOW_KEY=$key "$KIO" test worker.kio --grants test.grants; exit 1; }
"$KIO" check token.kio >/dev/null || { "$KIO" check token.kio; exit 1; }
"$KIO" test token.kio >/dev/null || { "$KIO" test token.kio; exit 1; }
grep -v -e '^--db ' -e '^--listen ' -e '^--kv ' app.grants >"$store/run.grants"
# token NAME TOKEN: store TOKEN's sha256 under NAME (an empty NAME removes it).
token() {
    "$KIO" run token.kio --kv tokens="$store/tokens.kv" --value hash="$(printf %s "$2" | shasum -a 256 | cut -c1-64)" \
        --value name="$1" >/dev/null 2>>"$store/stderr" || { echo "FAIL token $1"; exit 1; }
}
tok1=t1-$$-5e2b9c
token ops "$tok1"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
base=http://127.0.0.1:$port
start() {
    "$KIO" run app.kio --grants "$store/run.grants" --db db="$store/flow.db" \
        --kv tokens="$store/tokens.kv:ro" --listen 127.0.0.1:$port >/dev/null 2>>"$store/stderr" &
    pid=$!
    for i in $(seq 50); do
        # the first POST also creates the table; 401 shows the server is up
        [ "$(curl -s -o /dev/null -w '%{http_code}' -X POST $base/events)" = 401 ] && return
        sleep 0.3
    done
    echo "server did not start"; exit 1
}
stop() { kill $pid; wait $pid 2>/dev/null || true; pid=; }
rows() { python3 db.py "$store/flow.db" "SELECT id,state,attempts FROM jobs ORDER BY rowid"; }
count() { rows | wc -l | tr -d ' '; }
n=0
# check BODY EXPECTED-STATUS EXPECTED-BODY-SUBSTRING [SIGNATURE-HEADER-VALUE | -]: POST /events,
# signed over BODY unless a fifth argument is given ("-" sends no header).
check() {
    if [ $# -lt 4 ]; then set -- "$1" "$2" "$3" "$(python3 sign.py "$key" "$1")"; fi
    if [ "$4" = - ]; then
        out=$(curl -s -w ' %{http_code}' -X POST -d "$1" $base/events)
    else
        out=$(curl -s -w ' %{http_code}' -X POST -d "$1" -H "X-Signature: $4" $base/events)
    fi
    case "$out" in
    *"$3"*" $2") ;;
    *) echo "FAIL POST $1 [$4]: want $2 containing $3, got $out"; exit 1 ;;
    esac
    n=$((n + 1))
}
want_rows() { [ "$(rows)" = "$1" ] || { echo "FAIL rows: want '$1', got '$(rows)'"; exit 1; }; n=$((n + 1)); }

start
e1='{"id":"e1","kind":"order.paid","n":1}'
check "$e1" 202 '{"accepted":true}'
want_rows 'e1|pending|0'
# The row is durable when the 202 arrives: read it with another process, immediately.
e2='{"id":"e2"}'
check "$e2" 202 accepted
want_rows 'e1|pending|0
e2|pending|0'
# Replays: 200, nothing changes, even with another body.
check "$e1" 200 '{"duplicate":true}'
check '{"id":"e1","kind":"other"}' 200 duplicate
[ "$(python3 db.py "$store/flow.db" "SELECT body FROM jobs WHERE id='e1'")" = "$e1" ] || { echo "FAIL first body replaced"; exit 1; }
[ "$(count)" = 2 ] || { echo "FAIL replays added rows"; exit 1; }
# Bad signatures: 401, never stored (even for a new id).
e3='{"id":"e3"}'
good=$(python3 sign.py "$key" "$e3")
check "$e3" 401 'bad signature' "$(python3 sign.py wrong-key "$e3")"
check "$e3" 401 'bad signature' "$(python3 sign.py "$key" "$e3 ")"
check "$e3" 401 'bad signature' "${good}00"
check "$e3" 401 'bad signature' "${good%??}"
check "$e3" 401 'bad signature' "zz${good#??}"
check "$e3" 401 'bad signature' "sha256=$good"
check "$e3" 401 'missing X-Signature' -
check "" 401 'missing X-Signature' -
# A forged signature on malformed JSON is still 401: the body is not read before it is verified.
check '{"id":' 401 'bad signature' "$(python3 sign.py wrong-key '{"id":')"
want_rows 'e1|pending|0
e2|pending|0'
# Signed but not an event: 400, not stored.
check '{"id":' 400 'at byte'
check 'nope' 400 error
check '[1]' 400 'field \"id\"'
check '{"id":5}' 400 'field \"id\"'
check '{"kind":"x"}' 400 'field \"id\"'
check '' 400 error
# Signed bytes that are not UTF-8: 400, not a failed run.
printf '{"id":"\377"}' >"$store/bad.bin"
out=$(curl -s -w ' %{http_code}' -X POST --data-binary @"$store/bad.bin" -H "X-Signature: $(python3 sign.py "$key" @"$store/bad.bin")" $base/events)
case "$out" in *"not UTF-8"*" 400") n=$((n + 1)) ;; *) echo "FAIL non-UTF-8 body: $out"; exit 1 ;; esac
# Other routes and methods.
[ "$(curl -s -o /dev/null -w '%{http_code}' $base/events)" = 405 ] || { echo "FAIL GET /events"; exit 1; }
[ "$(curl -s -o /dev/null -w '%{http_code}' -X POST $base/nope)" = 404 ] || { echo "FAIL POST /nope"; exit 1; }
want_rows 'e1|pending|0
e2|pending|0'
# Rows survive a restart, and the replay is still a replay.
stop
start
check "$e1" 200 duplicate
check '{"id":"e4"}' 202 accepted
want_rows 'e1|pending|0
e2|pending|0
e4|pending|0'
echo "ok: $n checks"

# ---- F1.2: the worker. The server stays up and takes new events; the worker shares its database.
grep -v -e '^--db ' -e '^--http ' worker.grants >"$store/worker.grants"
dest_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
dest_url=http://127.0.0.1:$dest_port
dlog=$store/dest.log
: >"$dlog"
export DEST_AUTH="Bearer dest-key-$$-7c1e"
printf '%s\n' "$DEST_AUTH" >"$store/dest_auth"
python3 dest.py "$dest_port" "$dlog" "$store/dest_auth" &
dest=$!
mode() { curl -s -o /dev/null -X POST -d "$1" $dest_url/_mode; }
for i in $(seq 50); do mode ok && break; sleep 0.1; done
w=0
# worker: one pass; prints how many jobs it attempted.
worker() {
    "$KIO" run worker.kio --grants "$store/worker.grants" --db db="$store/flow.db" \
        --http dest=$dest_url 2>>"$store/stderr" | tail -1
}
want() { [ "$2" = "$3" ] || { echo "FAIL $1: want '$3', got '$2'"; exit 1; }; w=$((w + 1)); }
state() { python3 db.py "$store/flow.db" "SELECT state,attempts FROM jobs WHERE id='$1'"; }
recv() { grep -c "^RECV $1 " "$dlog" || true; }
apply() { grep -c "^APPLY $1\$" "$dlog" || true; }
ingest() { check "{\"id\":\"$1\"}" 202 accepted; }

# Delivery: the three stored jobs go out once each, with the grant's key and the stored body.
want "first pass" "$(worker)" "Ok(3)"
want "states" "$(python3 db.py "$store/flow.db" "SELECT id,state,attempts FROM jobs ORDER BY rowid")" 'e1|done|1
e2|done|1
e4|done|1'
want "e1 body" "$(grep '^RECV e1 ' "$dlog")" "RECV e1 $e1"
want "e1 sent once" "$(recv e1)" 1
want "nothing unauthorized" "$(grep -c UNAUTH "$dlog" || true)" 0
want "idle pass" "$(worker)" "Ok(0)"

# Failure: 500 means retry after a backoff (1 s, then 2 s); a retry that succeeds is done.
ingest e5
mode 500
want "fail 1" "$(worker)" "Ok(1)"
want "e5 retry" "$(state e5)" "retry|1"
want "not due yet" "$(worker)" "Ok(0)"
sleep 1.2
want "fail 2" "$(worker)" "Ok(1)"
want "e5 retry 2" "$(state e5)" "retry|2"
mode ok
sleep 1
want "backoff doubled" "$(worker)" "Ok(0)"
sleep 1.2
want "retry succeeds" "$(worker)" "Ok(1)"
want "e5 done" "$(state e5)" "done|3"
want "e5 posted 3 times, applied once" "$(recv e5) $(apply e5)" "3 1"

# Crash between the POST and `done`: SIGKILL the worker while the destination holds the reply.
ingest e6
mode stall
"$KIO" run worker.kio --grants "$store/worker.grants" --db db="$store/flow.db" --http dest=$dest_url >/dev/null 2>&1 &
wpid=$!
for i in $(seq 50); do [ "$(recv e6)" = 1 ] && break; sleep 0.1; done
kill -9 $wpid; wait $wpid 2>/dev/null || true
mode ok
want "e6 claimed, worker gone" "$(state e6)" "claimed|1"
want "lease still held" "$(worker)" "Ok(0)"
sleep 3.2
want "lease expired, retried" "$(worker)" "Ok(1)"
want "e6 done on attempt 2" "$(state e6)" "done|2"
want "e6 seen twice, applied once" "$(recv e6) $(apply e6)" "2 1"
want "same key both times" "$(grep -c '^RECV e6 ' "$dlog")" 2

# Two workers on one database: each job is POSTed once (the POST takes 0.3 s, far inside a lease).
for i in 0 1 2 3 4 5 6 7 8 9; do ingest j$i; done
mode slow
( worker >"$store/w1" ) &
p1=$!
( worker >"$store/w2" ) &
p2=$!
wait $p1 $p2
want "all attempted once between them" "$(( $(sed 's/Ok(\(.*\))/\1/' "$store/w1") + $(sed 's/Ok(\(.*\))/\1/' "$store/w2") ))" 10
want "both workers took part" "$(cat "$store/w1" "$store/w2" | grep -c 'Ok(0)' || true)" 0
for i in 0 1 2 3 4 5 6 7 8 9; do
    want "j$i posted once" "$(recv j$i)" 1
done
want "all done" "$(python3 db.py "$store/flow.db" "SELECT count(*) FROM jobs WHERE state='done' AND attempts=1 AND id LIKE 'j%'")" 10
echo "ok: $w worker checks"

# ---- F1.3: the API. The server and worker share the database; tokens are read from tokens.kv.
a=0
# api METHOD PATH [TOKEN]: "STATUS BODY".
api() {
    if [ $# -ge 3 ]; then
        curl -s -w ' %{http_code}' -X "$1" -H "Authorization: Bearer $3" "$base$2"
    else
        curl -s -w ' %{http_code}' -X "$1" "$base$2"
    fi | sed 's/\(.*\) \([0-9]*\)$/\2 \1/'
}
aw() { [ "$2" = "$3" ] || { echo "FAIL $1: want '$3', got '$2'"; exit 1; }; a=$((a + 1)); }
has() { case "$2" in *"$3"*) a=$((a + 1)) ;; *) echo "FAIL $1: want '$3' in '$2'"; exit 1 ;; esac; }
ids() { sed 's/^[0-9]* //' | python3 -c 'import json,sys; d=json.load(sys.stdin); print(" ".join(j["id"] for j in d["jobs"]), d["next"])'; }
sql() { python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute(sys.argv[2]); c.commit()' "$store/flow.db" "$1"; }

# Authorization: every /jobs route needs a stored token; POST /events does not.
aw "no token" "$(api GET /jobs)" '401 {"error":"a bearer token is required"}'
has "challenge" "$(curl -s -D - -o /dev/null $base/jobs | tr -d '\r')" 'www-authenticate: Bearer'
aw "unknown token" "$(api GET /jobs wrong)" '401 {"error":"unknown token"}'
aw "basic auth" "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Basic $tok1" $base/jobs)" 401
aw "no token, show" "$(api GET /jobs/e1 | cut -c1-3)" 401
aw "no token, requeue" "$(api POST /jobs/e1/requeue | cut -c1-3)" 401
# Lists: arrival order, filtered by state, paged by `after`.
all='e1 e2 e4 e5 e6 j0 j1 j2 j3 j4 j5 j6 j7 j8 j9'
aw "list" "$(api GET /jobs "$tok1" | ids)" "$all None"
aw "list done" "$(api GET '/jobs?state=done' "$tok1" | ids)" "$all None"
aw "list pending" "$(api GET '/jobs?state=pending' "$tok1" | ids)" " None"
aw "page 1" "$(api GET '/jobs?limit=2' "$tok1" | ids)" "e1 e2 2"
aw "page 2" "$(api GET '/jobs?limit=2&after=2' "$tok1" | ids)" "e4 e5 4"
aw "last page" "$(api GET '/jobs?limit=5&after=10' "$tok1" | ids)" "j5 j6 j7 j8 j9 None"
aw "bad state" "$(api GET '/jobs?state=lost' "$tok1")" '400 {"error":"query parameter `state` must be one of: pending, claimed, retry, done, dead"}'
aw "bad limit" "$(api GET '/jobs?limit=0' "$tok1")" '400 {"error":"query parameter `limit` must be an integer from 1 to 500"}'
aw "list row" "$(api GET '/jobs?limit=1' "$tok1" | sed 's/"received_ms":[0-9]*,"state"/"received_ms":R,"state"/; s/"next_ms":[0-9]*/"next_ms":N/')" \
    '200 {"jobs":[{"attempts":1,"id":"e1","next_ms":N,"received_ms":R,"state":"done"}],"next":1}'
# One job, its body as JSON; ids are path-decoded.
has "show" "$(api GET /jobs/e1 "$tok1")" '"body":{"id":"e1","kind":"order.paid","n":1}'
has "show state" "$(api GET /jobs/e1 "$tok1")" '"state":"done"'
check '{"id":"a b/c"}' 202 accepted
has "show decoded id" "$(api GET /jobs/a%20b%2Fc "$tok1")" '"id":"a b/c"'
aw "list pending again" "$(api GET '/jobs?state=pending' "$tok1" | ids)" "a b/c None"
aw "show missing" "$(api GET /jobs/nope "$tok1")" '404 {"error":"no job `nope`"}'
aw "methods" "$(curl -s -D - -o /dev/null -X PUT -H "Authorization: Bearer $tok1" $base/jobs | tr -d '\r' | grep -i '^allow:')" 'allow: GET, HEAD'
aw "requeue is POST" "$(curl -s -D - -o /dev/null -H "Authorization: Bearer $tok1" $base/jobs/e1/requeue | tr -d '\r' | grep -i '^allow:')" 'allow: POST'
# Requeue: only a dead job; it goes back to pending with attempts 0, and the worker delivers it again.
aw "requeue done" "$(api POST /jobs/e1/requeue "$tok1")" '409 {"error":"job `e1` is done; only a dead job is requeued"}'
aw "requeue missing" "$(api POST /jobs/nope/requeue "$tok1")" '404 {"error":"no job `nope`"}'
ingest k1
sql "UPDATE jobs SET state='dead', attempts=5, lease=5 WHERE id='k1'"
aw "k1 dead" "$(state k1)" "dead|5"
aw "requeue, no token" "$(api POST /jobs/k1/requeue | cut -c1-3)" 401
aw "still dead" "$(state k1)" "dead|5"
has "requeue dead" "$(api POST /jobs/k1/requeue "$tok1")" '"attempts":0'
aw "k1 pending" "$(state k1)" "pending|0"
aw "requeue twice" "$(api POST /jobs/k1/requeue "$tok1" | cut -c1-3)" 409
aw "worker delivers it" "$(worker)" "Ok(2)"
aw "k1 done" "$(state k1)" "done|1"
aw "k1 posted once" "$(recv k1) $(apply k1)" "1 1"
# Rotation: tokens.kv is read-only to the server and read on every request, so a token added or
# removed by token.kio counts at once.
tok2=t2-$$-0a9d41
aw "not yet" "$(api GET /jobs/e1 "$tok2" | cut -c1-3)" 401
token ci "$tok2"
aw "added" "$(api GET /jobs/e1 "$tok2" | cut -c1-3)" 200
token "" "$tok1"
aw "removed" "$(api GET /jobs/e1 "$tok1" | cut -c1-3)" 401
aw "other kept" "$(api GET /jobs/e1 "$tok2" | cut -c1-3)" 200
echo "ok: $a api checks"
status=0
