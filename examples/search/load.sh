#!/bin/sh
# search under concurrent load: index.kio over a copy of testdata/docs, then site.kio under --listen
# on the read-only index, N clients each sending M queries (a fixed mix of one, two and three
# terms, page and API) at once. Fails on any status but 200 (or the host's documented 503); prints
# latency percentiles and fuel per request (the audit log's).
# KIO=path/to/kio ./load.sh [N clients] [M requests each]
set -eu
KIO=${KIO:-kio}
N=${1:-16}; M=${2:-50}
cd "$(dirname "$0")"
store=$(mktemp -d)
server=
trap 'if [ -n "$server" ]; then kill $server 2>/dev/null; wait $server 2>/dev/null || true; fi; rm -rf "$store"' EXIT
"$KIO" run index.kio --dir docs=testdata/docs:ro --db db="$store/search.db" >/dev/null 2>&1
"$KIO" run site.kio --dir conf=conf:ro --db db="$store/search.db:ro" --log out="$store/server.log" \
    --audit "$store/audit.log" --listen 127.0.0.1:0 >"$store/server.out" 2>&1 &
server=$!
base=
for i in $(seq 50); do
    port=$(sed -n 's/^listening on .*:\([0-9]*\)$/\1/p' "$store/server.out")
    [ -n "$port" ] && { base=http://127.0.0.1:$port; break; }
    sleep 0.2
done
[ -n "$base" ] || { echo "server did not start"; cat "$store/server.out"; exit 1; }
python3 - "$base" "$N" "$M" "$store/audit.log" <<'PY'
import sys, json, time, threading, urllib.request, urllib.error
base, n, m, audit = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
queries = ["/api?q=fuel", "/?q=capability+grant", "/api?q=contended", "/api?q=kv+swap", "/?q=listen", "/api?q=the+host+grant", "/api?q=zyzzyva"]
lat, statuses, lock = [], {}, threading.Lock()
def client(k):
    for i in range(m):
        q = queries[(k + i) % len(queries)]
        t = time.perf_counter()
        try: code = urllib.request.urlopen(base + q).status
        except urllib.error.HTTPError as e: code = e.code
        except Exception: code = "none"
        with lock:
            lat.append((time.perf_counter() - t) * 1000); statuses[code] = statuses.get(code, 0) + 1
t0 = time.perf_counter()
ts = [threading.Thread(target=client, args=(k,)) for k in range(n)]
for t in ts: t.start()
for t in ts: t.join()
wall = time.perf_counter() - t0
time.sleep(0.3)
fuel = sorted(e["fuel_used"] for e in map(json.loads, open(audit)) if e.get("event") == "end" and e.get("req", 0) > 0)
lat.sort()
pct = lambda xs, p: xs[min(len(xs) - 1, int(len(xs) * p))]
print(json.dumps({"clients": n, "requests": len(lat), "statuses": statuses, "per_s": round(len(lat) / wall),
  "latency_ms": {"p50": round(pct(lat, .5), 1), "p95": round(pct(lat, .95), 1), "max": round(lat[-1], 1)},
  "fuel": {"p50": pct(fuel, .5), "max": fuel[-1]}}))
bad = {k: v for k, v in statuses.items() if k not in (200, 503)}
print("FAIL: " + repr(bad) if bad else "ok")
sys.exit(1 if bad else 0)
PY
