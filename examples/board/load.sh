#!/bin/sh
# board under concurrent load (A1 step 3): a fresh database and stores, the server under
# --listen with an audit log, N users posting and reading thread 1 at once (load.py, python3's
# standard library), then sessions racing to edit and delete one post. Checks: no reply the server
# answered 303 is missing, the thread's count matches its rows, no 5xx but a documented 503,
# the raced post deleted once (each racer 303, 404 or 409). Prints latencies and fuel per request (the audit log's).
# KIO=path/to/kio ./load.sh [N users] [M rounds] [K racers] [limits: shipped|open]
set -eu
KIO=${KIO:-kio}
N=${1:-16}; M=${2:-10}; K=${3:-8}; LIMITS=${4:-open}
cd "$(dirname "$0")"
store=$(mktemp -d)
server=
trap 'if [ -n "$server" ]; then kill $server 2>/dev/null; wait $server 2>/dev/null || true; fi; rm -rf "$store"' EXIT
mkdir "$store/conf"
cp conf/*.html conf/style.css "$store/conf/"
if [ "$LIMITS" = open ]; then
    sed -e '/^origins = /d' -e 's|^burst = .*|burst = 100000|' -e 's|^per_s = .*|per_s = 100000|' \
        -e 's|^post_burst = .*|post_burst = 100000|' -e 's|^post_every_s = .*|post_every_s = 1|' conf/board.toml >"$store/conf/board.toml"
else
    sed -e '/^origins = /d' conf/board.toml >"$store/conf/board.toml"
fi
export BOARD_LOGIN_KEY="load-login-$$" BOARD_CSRF_KEY="load-csrf-$$"
grep -v -e '^--dir ' -e '^--db ' -e '^--kv sessions=' -e '^--log ' -e '^--listen ' server.grants >"$store/server.grants"
grep -v -e '^--dir ' token.grants >"$store/token.grants"
"$KIO" run migrate.kio --db db="$store/board.db" >/dev/null
"$KIO" run server.kio --grants "$store/server.grants" --dir conf="$store/conf:ro" --db db="$store/board.db" \
    --kv sessions="$store/sessions.kv" --log out="$store/server.log" --audit "$store/audit.log" \
    --listen 127.0.0.1:0 >"$store/server.out" 2>&1 &
server=$!
base=
for i in $(seq 50); do
    port=$(sed -n 's/^listening on .*:\([0-9]*\)$/\1/p' "$store/server.out")
    [ -n "$port" ] && { base=http://127.0.0.1:$port; break; }
    sleep 0.2
done
[ -n "$base" ] || { echo "server did not start"; cat "$store/server.out"; exit 1; }
: >"$store/tokens"
for u in $(seq "$N"); do
    printf 'u%s %s\n' "$u" "$("$KIO" run token.kio --grants "$store/token.grants" --dir conf="$store/conf:ro" --value sub="u$u")" >>"$store/tokens"
done
# Thread 1, by u1, for everyone to reply to.
python3 - "$base" "$store/tokens" <<'PY'
import sys, re, os, urllib.parse, urllib.request
base, tok = sys.argv[1], open(sys.argv[2]).readline().split(" ", 1)[1].strip()
class N(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a): return None
o = urllib.request.build_opener(N)
def call(p, c="", f=None):
    r = urllib.request.Request(base + p, data=urllib.parse.urlencode(f).encode() if f else None, headers={"origin": base, "cookie": c})
    try: x = o.open(r)
    except urllib.error.HTTPError as e: x = e
    return x.read().decode(), x.headers
b, h = call("/login"); pre = h["set-cookie"].split(";")[0]
_, h = call("/login", pre, {"csrf_token": re.findall('name="csrf_token" value="([^"]*)"', b)[-1], "login_token": tok})
c = h["set-cookie"].split(";")[0]
b, _ = call("/", c)
call("/t", c, {"csrf_token": re.findall('name="csrf_token" value="([^"]*)"', b)[0], "idem": os.urandom(16).hex(), "title": "load", "body": "start"})
PY
python3 load.py "$base" "$store/tokens" "$M" "$K" >"$store/result.json"
kill $server; wait $server 2>/dev/null || true; server=
[ -n "${LOAD_KEEP:-}" ] && cp "$store/audit.log" "$store/server.log" "$LOAD_KEEP/"
python3 - "$store/result.json" "$store/board.db" "$store/audit.log" "$N" "$M" "$store/server.log" "$LIMITS" <<'PY'
import json, sqlite3, sys, collections
r = json.load(open(sys.argv[1])); db = sqlite3.connect(sys.argv[2]); n, m = int(sys.argv[4]), int(sys.argv[5])
bodies = [b for (b,) in db.execute("SELECT body FROM posts WHERE thread_id = 1")]
rows, count = db.execute("SELECT count(*) FROM posts WHERE thread_id = 1").fetchone()[0], db.execute("SELECT posts FROM threads WHERE id = 1").fetchone()[0]
lost = [t for t in r["taken"] if t not in bodies and not t.startswith("u1 ")]
p = db.execute("SELECT body, edited_ms IS NOT NULL, deleted_ms IS NOT NULL FROM posts WHERE id = ?", (r["race_post"],)).fetchone()
# fuel per request by route, from the audit log's end lines
fuel = collections.defaultdict(list); routes = {}
# the audit log has no path: the access line (`req N: .. method=POST path=/t/1 status=303`) names it
import re
for line in open(sys.argv[6]):
    x = re.match(r"req (\d+): .* method=(\S+) path=(\S+) status=(\d+)", line)
    if x: routes[int(x.group(1))] = x.group(2) + " " + re.sub(r"/\d+", "/:id", x.group(3)) + " " + x.group(4)
for line in open(sys.argv[3]):
    e = json.loads(line)
    if e.get("event") == "end" and "req" in e and e["req"] > 0: fuel[e["req"]].append(e["fuel_used"])
by = collections.defaultdict(list)
for q, fs in fuel.items(): by[routes.get(q, "?")].append(max(fs))
s = sorted
out = {"users": n, "rounds": m, "load_s": r["load_s"], "statuses": r["statuses"], "errors": r["errors"],
  "replies_taken": len(r["taken"]), "503s": len(r["errors"]), "rows_thread_1": rows, "thread_count_column": count, "lost": lost,
  "race": {"post": r["race_post"], "edited": p[1] if p else None, "deleted": p[2] if p else None},
  "latency_ms": r["latency_ms"],
  "fuel": {k: {"n": len(v), "median": s(v)[len(v)//2], "max": max(v)} for k, v in by.items()}}
out["login_refused"] = len(r["login_refused"])
out["errors"] = sorted(collections.Counter(tuple(e) for e in r["errors"]).items(), key=lambda x: -x[1])[:10]
print(json.dumps(out, indent=1))
bad = [k for k, v in r["statuses"].items() for c in v if c not in ("200", "303", "400", "403", "404", "409", "429", "503")]
fails = []
if lost: fails.append("lost replies")
if rows != count: fails.append("thread count column %d != rows %d" % (count, rows))
# A 503 is documented: the host's when no worker frees up within 1 s (an empty body), the app's
# when a store fails (its page says which). Anything else 5xx, or no answer, fails.
if [e for e in r["errors"] if e[1] != 503]: fails.append("5xx other than 503, or no answer")
if bad: fails.append("unexpected statuses in " + ", ".join(bad))
if rows != 1 + len(r["taken"]): fails.append("rows %d != 1 + taken %d" % (rows, len(r["taken"])))
race = {c for k in ("race edit", "race delete") for c in r["statuses"].get(k, {})}
# Under the shipped limits one address has 60 requests, then 10 a second: the racers may all be 429s.
allowed = {"303", "404", "409"} | ({"429"} if sys.argv[7] == "shipped" else set())
deleted = p is not None and p[2] == 1
if race - allowed or (sys.argv[7] == "open" and not deleted): fails.append("race: post %r, statuses %r" % (p, sorted(race)))
print("FAIL: " + "; ".join(fails) if fails else "ok: no lost posts, the raced post %s, no 5xx but %d documented 503" % ("deleted" if deleted else "unchanged", len(r["errors"])))
sys.exit(1 if fails else 0)
PY
