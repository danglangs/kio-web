#!/bin/sh
# K workers on one database: `bench.sh K [JOBS]` (KIO=path/to/kio). Stores JOBS jobs (default 100)
# in a fresh database, starts dest.py in `mixed` mode (0.3 s a POST, every 16th 2.5 s, past the
# worker's 2 s timeout), and runs K processes, each looping `kio run worker.kio` passes until no job
# is pending, claimed or retry. Prints the wall time, POSTs received and jobs applied, the job states,
# and any worker that failed.
set -e
K=${1:?usage: bench.sh K [JOBS]}
N=${2:-100}
KIO=${KIO:-kio}
cd "$(dirname "$0")"
store=$(mktemp -d)
dest=
trap 'kill $dest 2>/dev/null; wait $dest 2>/dev/null || true; rm -rf "$store"' EXIT
db=$store/flow.db
"$KIO" run migrate.kio --db db="$db" >/dev/null 2>&1
python3 - "$db" "$N" <<'PY'
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1])
now = int(time.time() * 1000)
for i in range(int(sys.argv[2])):
    c.execute("INSERT INTO jobs (id, body, state, attempts, received_ms, next_ms) VALUES (?, ?, 'pending', 0, ?, ?)",
              ("b%d" % i, '{"id":"b%d"}' % i, now, now))
c.commit()
PY
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
export DEST_AUTH="Bearer bench-$$"
printf '%s\n' "$DEST_AUTH" >"$store/auth"
python3 dest.py "$port" "$store/dest.log" "$store/auth" &
dest=$!
for i in $(seq 50); do curl -s -o /dev/null -X POST -d mixed http://127.0.0.1:$port/_mode && break; sleep 0.1; done
# A pass of one worker over 100 jobs takes over 30 s: the grants' 20 s limit is raised here.
grep -v -e '^--db ' -e '^--http ' -e '^--timeout ' worker.grants >"$store/worker.grants"
left() { python3 db.py "$db" "SELECT count(*) FROM jobs WHERE state IN ('pending', 'claimed', 'retry')"; }
loop() {
    while [ "$(left)" != 0 ]; do
        "$KIO" run worker.kio --grants "$store/worker.grants" --db db="$db" --http dest=http://127.0.0.1:$port \
            --timeout 300 >/dev/null 2>>"$store/err$1" || echo "worker $1 failed: $(tail -1 "$store/err$1")"
    done
}
t0=$(python3 -c 'import time; print(time.time())')
pids=
for k in $(seq "$K"); do loop "$k" & pids="$pids $!"; done
wait $pids
t1=$(python3 -c 'import time; print(time.time())')
printf 'workers %s, jobs %s: wall %.1f s, POSTs %s, applied %s\n' "$K" "$N" "$(echo "$t1 - $t0" | bc)" \
    "$(grep -c '^RECV ' "$store/dest.log")" "$(grep -c '^APPLY ' "$store/dest.log")"
python3 db.py "$db" "SELECT state, attempts, count(*) FROM jobs GROUP BY state, attempts"
cat "$store"/err* 2>/dev/null | grep -i -e busy -e locked -e 'another writer' || true
