#!/bin/bash
# shortlinks end to end: kio's checks and tests, the split of authority, then the server under
# --listen: create, redirect, 404, bad and javascript: URLs refused, the anonymous rate limit per
# address (from 127.0.0.1 and ::1), admin delete with and without a token (tokens from token.kio,
# one also from Python's hmac), and a restart that keeps the links. KIO=path/to/kio.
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
"$KIO" check server.kio --grants server.grants >/dev/null || { "$KIO" check server.kio --grants server.grants; exit 1; }
"$KIO" check token.kio --grants token.grants --value sub=x --value role=admin >/dev/null
"$KIO" check migrate.kio >/dev/null
"$KIO" test suite.kio --grants tests.grants >/dev/null || { "$KIO" test suite.kio --grants tests.grants; exit 1; }
# What each program may do: the server verifies tokens and never creates tables; token.kio signs.
want "server authority" "$("$KIO" check server.kio --grants server.grants | grep '^main ' | sed 's/^main *: //')" \
    "req body header_names header_values method peer target, res send, db exec exec_rows query, hits get swap, clock now_ms, key verify, rng bytes, out write"
want "server init" "$("$KIO" check server.kio --grants server.grants | grep '^init ' | sed 's/^init *: //')" "conf read"
want "token authority" "$("$KIO" check token.kio --grants token.grants --value sub=x --value role=admin | grep '^main ' | sed 's/^main *: //')" \
    "conf read, key sign, clock now_ms, sub get, role get"
want "migrate authority" "$("$KIO" check migrate.kio | grep '^main ' | sed 's/^main *: //')" "db query transaction"
want "token on :verify" "$("$KIO" check token.kio --grants token.grants --value sub=x --value role=admin --hmac key=env:K:verify 2>&1 | head -1)" \
    'kio: `key` is granted `:verify` but the program can sign with it'
want "server on :ro" "$("$KIO" check server.kio --grants server.grants --db db=x.db:ro 2>&1 | head -1)" \
    'kio: `db` is granted read-only but `main` can call `db exec`'

# ---- the server
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
# The server listens on [::] (dual-stack): reached from 127.0.0.1 and from ::1, two client addresses.
base=http://127.0.0.1:$port
base6=http://[::1]:$port
mkdir "$store/conf"
cp conf/link.schema.json "$store/conf/"
sed -e "s|^base_url = .*|base_url = \"$base\"|" -e 's|^anon_burst = .*|anon_burst = 20|' conf/shortlinks.toml >"$store/conf/shortlinks.toml"
db=$store/shortlinks.db
printf 'shortlinks-e2e-key-%s\n' "$$" >"$store/key"
export SHORTLINKS_KEY=$(head -1 "$store/key")
grep -v -e '^--dir ' -e '^--db ' -e '^--log ' -e '^--listen ' server.grants >"$store/server.grants"
grep -v -e '^--dir ' token.grants >"$store/token.grants"
start() {
    "$KIO" run server.kio --grants "$store/server.grants" --dir conf="$store/conf:ro" --db db="$db" --log out="$store/server.log" \
        --audit "$store/audit.log" --listen "[::]:$port" >/dev/null 2>>"$store/stderr" & server=$!
    for i in $(seq 50); do curl -s -o /dev/null "$base/api/links/x" -H 'authorization: Bearer x' && return; sleep 0.2; done
    echo "server did not start"; cat "$store/stderr"; exit 1
}
token() {
    "$KIO" run token.kio --grants "$store/token.grants" --dir conf="$store/conf:ro" --value sub=$1 --value role=$2 --json 2>>"$store/stderr" | python3 -c "$jv"
}
# post BODY [CURL ARGS..]: status and body
post() { local b=$1; shift; curl -s -w ' %{http_code}' -X POST -H 'content-type: application/json' --data "$b" "$@" "$base/api/links"; }
js() { sed 's/ [0-9]*$//' | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

# Before migrating, the server refuses to serve.
start
want "unmigrated" "$(curl -s -w ' %{http_code}' $base/abc)" '{"error":"the database schema is not this program'"'"'s; run migrate.kio first"} 503'
want "migrate" "$("$KIO" run migrate.kio --db db="$db" --json 2>>"$store/stderr" | python3 -c "$jv")" "applied 1"
want "migrate again" "$("$KIO" run migrate.kio --db db="$db" --json 2>>"$store/stderr" | python3 -c "$jv")" "up to date"

# Create: a generated slug and a chosen one; redirects count hits.
out=$(post '{"url": "HTTPS://Example.COM:443/docs?q=1#top"}')
want "create" "${out##* }" 201
slug=$(echo "$out" | js 'd["slug"]')
want "slug" "${#slug}" 8
want "normalized" "$(echo "$out" | js 'd["url"]')" "https://example.com/docs?q=1#top"
want "short" "$(echo "$out" | js 'd["short"]')" "$base/$slug"
want "chosen" "$(post '{"url": "http://a.example/x", "slug": "team-a"}' | sed 's/.* //')" 201
want "taken" "$(post '{"url": "http://b.example/", "slug": "team-a"}')" '{"error":"slug `team-a` is taken"} 409'
heads=$(curl -s -o /dev/null -D - $base/$slug | tr -d '\r')
has "301" "$heads" "HTTP/1.1 301"
has "location" "$heads" "location: https://example.com/docs?q=1#top"
has "no-store" "$heads" "cache-control: no-store"
curl -s -o /dev/null $base/$slug
want "hits" "$(curl -s $base/api/links/$slug | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["hits"], d["created_by"])')" "2 -"
want "follows" "$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' $base/team-a)" "301 http://a.example/x"
want "404" "$(curl -s -w ' %{http_code}' $base/nope)" '{"error":"no link `nope`"} 404'
want "404 stats" "$(curl -s -o /dev/null -w '%{http_code}' $base/api/links/nope)" 404

# Refused URLs and bodies.
want "bad url" "$(post '{"url": "not a url"}' | sed 's/.* //')" 400
want "javascript" "$(post '{"url": "javascript:alert(document.cookie)"}')" \
    '{"error":"`url`: the scheme `javascript` is not http or https (at byte 0)"} 400'
want "user info" "$(post '{"url": "https://bank.example@evil.example/"}')" \
    '{"error":"`url`: user info (`bank.example@`) is refused: it hides which host the URL reaches (at byte 8)"} 400'
want "self" "$(post "{\"url\": \"$base/$slug\"}")" "{\"error\":\"\`url\` points at this shortener ($base); link to the target itself\"} 400"
want "schema" "$(post '{"url": "http://a.example/", "slug": "../x"}')" \
    '{"error":"/slug: \"../x\" does not match the pattern ^[A-Za-z0-9_-]{3,64}$"} 400'

# Delete: no token 401, a client's 403, an admin's 204, then gone.
want "delete anon" "$(curl -s -w ' %{http_code}' -X DELETE $base/api/links/team-a)" '{"error":"a valid bearer token is required"} 401'
client=$(token app client)
admin=$(token ops admin)
want "delete client" "$(curl -s -w ' %{http_code}' -X DELETE -H "authorization: Bearer $client" $base/api/links/team-a)" \
    '{"error":"deleting a link needs a token with role `admin`"} 403'
want "forged" "$(curl -s -o /dev/null -w '%{http_code}' -X DELETE -H "authorization: Bearer ${admin%?}x" $base/api/links/team-a)" 401
# token.kio's token verifies under Python's hmac, independently of kio.
want "python verifies" "$(python3 - "$admin" "$store/key" <<'EOF'
import base64, hashlib, hmac, json, sys
tok, key = sys.argv[1], open(sys.argv[2]).read().rstrip("\n").encode()
h, p, s = tok.split(".")
mac = base64.urlsafe_b64encode(hmac.new(key, (h + "." + p).encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
c = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
print(mac == s, c["iss"], c["aud"], c["sub"], c["role"], c["exp"] - c["iat"])
EOF
)" "True shortlinks shortlinks-api ops admin 3600"
want "delete admin" "$(curl -s -o /dev/null -w '%{http_code}' -X DELETE -H "authorization: Bearer $admin" $base/api/links/team-a)" 204
want "deleted" "$(curl -s -o /dev/null -w '%{http_code}' $base/team-a)" 404
want "delete again" "$(curl -s -o /dev/null -w '%{http_code}' -X DELETE -H "authorization: Bearer $admin" $base/api/links/team-a)" 404
# A token Python signs with the same key is accepted: the server holds only `verify`.
pytok=$(python3 - "$store/key" <<'EOF'
import base64, hashlib, hmac, json, sys, time
key = open(sys.argv[1]).read().rstrip("\n").encode()
b = lambda x: base64.urlsafe_b64encode(x).rstrip(b"=").decode()
now = int(time.time())
m = b(json.dumps({"alg": "HS256", "typ": "JWT"}).encode()) + "." + b(json.dumps({"iss": "shortlinks", "aud": "shortlinks-api", "sub": "py", "role": "client", "iat": now, "exp": now + 60}).encode())
print(m + "." + b(hmac.new(key, m.encode(), hashlib.sha256).digest()))
EOF
)
want "python token" "$(post '{"url": "http://py.example/"}' -H "authorization: Bearer $pytok" | js 'd["created_by"]')" py

# 127.0.0.1's anonymous bucket (20 here) runs out: 429 with retry-after; ::1 has its own, and a
# token holder is unaffected.
# Send until the first refusal, so a bucket refilling meanwhile cannot hide it; its headers carry retry-after.
limited=; for i in $(seq 200); do r=$(curl -s -o /dev/null -D - -w 'code:%{http_code}' $base/api/links/$slug | tr -d '\r'); case "$r" in *code:429) limited=$r; break ;; esac; done
has "anon 429" "$limited" "code:429"
has "retry-after" "$limited" "retry-after: "
want "other peer" "$(curl -s -o /dev/null -w '%{http_code}' $base6/api/links/$slug)" 200
want "client unaffected" "$(curl -s -o /dev/null -w '%{http_code}' -H "authorization: Bearer $client" $base/api/links/$slug)" 200
want "redirects unaffected" "$(curl -s -o /dev/null -w '%{http_code}' $base/$slug)" 301

# Access lines: one per request, with its id and client, never the query.
curl -s -o /dev/null -H 'x-request-id: e2e-1' "$base/api/links/$slug?token=secret" -H "authorization: Bearer $client"
has "access log" "$(cat "$store/server.log")" "level=info msg=request request_id=e2e-1 client=app method=GET path=/api/links/$slug status=200"
has "access 404" "$(cat "$store/server.log")" "level=warn msg=request request_id="
want "no query logged" "$(grep -c 'token=secret' "$store/server.log" || true)" 0

# Restart: the links and their counts are in the database.
stop
start
want "restart keeps" "$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' $base/$slug)" "301 https://example.com/docs?q=1#top"
want "restart hits" "$(curl -s $base/api/links/$slug -H "authorization: Bearer $client" | js 'd["hits"]')" 4
stop
echo "ok: $n checks"
status=0
