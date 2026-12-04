#!/bin/bash
# filedrop end to end: kio's checks and tests, the split of authority, then the server under
# --listen: login and the session cookie round trip (the cookie a random id, the store keyed by its
# hash, checked by openssl independently of kio), upload text and binary, list, download byte-exact,
# delete, unknown ids refused, a file over the limit refused, a path-like filename stored under its
# hash, a 25 MB PUT and its download in 1 MB pieces under --memory 8, the anonymous rate limit per
# address (from 127.0.0.1 and ::1), a restart that keeps the files and the session, and logout
# ending it (its copied cookie refused). No Python. KIO=path/to/kio.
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
# unpadded base64url HMAC-SHA256 of $2 under the key in file $1
mac() { printf '%s' "$2" | openssl dgst -sha256 -hmac "$(head -1 "$1")" -binary | openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# ---- kio: each program checks against its grants; the tests pass.
"$KIO" check server.kio --grants server.grants >/dev/null || { "$KIO" check server.kio --grants server.grants; exit 1; }
"$KIO" check token.kio --grants token.grants --value sub=x >/dev/null
"$KIO" check migrate.kio >/dev/null
"$KIO" test suite.kio --grants tests.grants >/dev/null || { "$KIO" test suite.kio --grants tests.grants; exit 1; }
# What each program may do: the server only verifies login tokens (token.kio signs them) and signs nothing.
want "server authority" "$("$KIO" check server.kio --grants server.grants | grep '^main ' | sed 's/^main *: //')" \
    "req body body_len body_range header_names header_values method peer target, res begin end send write, db exec_rows query, files append read_range remove rename stat write, hits get swap, sessions delete get swap, clock now_ms, login verify, rng bytes, out write"
want "server init" "$("$KIO" check server.kio --grants server.grants | grep '^init ' | sed 's/^init *: //')" "conf read"
want "token authority" "$("$KIO" check token.kio --grants token.grants --value sub=x | grep '^main ' | sed 's/^main *: //')" \
    "conf read, login sign, clock now_ms, sub get"
want "migrate authority" "$("$KIO" check migrate.kio | grep '^main ' | sed 's/^main *: //')" "db query transaction"
want "token on :verify" "$("$KIO" check token.kio --grants token.grants --value sub=x --hmac login=env:K:verify 2>&1 | head -1)" \
    'kio: `login` is granted `:verify` but the program can sign with it'
want "server on :ro files" "$("$KIO" check server.kio --grants server.grants --dir files=store:ro 2>&1 | head -1)" \
    'kio: `files` is granted `:ro` but the program can write it (`files write`)'

# ---- the server
mkdir "$store/conf" "$store/files"
sed -e 's|^max_bytes = .*|max_bytes = 65536|' -e 's|^anon_burst = .*|anon_burst = 30|' conf/filedrop.toml >"$store/conf/filedrop.toml"
db=$store/filedrop.db
printf 'filedrop-e2e-other-%s\n' "$$" >"$store/other.key"
printf 'filedrop-e2e-login-%s\n' "$$" >"$store/login.key"
export FILEDROP_LOGIN_KEY=$(head -1 "$store/login.key")
grep -v -e '^--dir ' -e '^--db ' -e '^--kv sessions=' -e '^--log ' -e '^--listen ' server.grants >"$store/server.grants"
grep -v -e '^--dir ' token.grants >"$store/token.grants"
base=
# --memory 8: a request's whole guest memory, a 25 MB upload and download included.
start() {
    "$KIO" run server.kio --grants "$store/server.grants" --memory 8 --dir conf="$store/conf:ro" --dir files="$store/files" --db db="$db" \
        --kv sessions="$store/sessions.kv" --log out="$store/server.log" --audit "$store/audit.log" --listen '[::]:0' >"$store/server.out" 2>&1 & server=$!
    for i in $(seq 50); do
        port=$(sed -n 's/^listening on .*:\([0-9]*\)$/\1/p' "$store/server.out")
        # Dual-stack: the same server from 127.0.0.1 and from ::1, two client addresses.
        [ -n "$port" ] && { base=http://127.0.0.1:$port; base6=http://[::1]:$port; return; }
        sleep 0.2
    done
    echo "server did not start"; cat "$store/server.out"; exit 1
}
token() { "$KIO" run token.kio --grants "$store/token.grants" --dir conf="$store/conf:ro" --value sub=$1 2>>"$store/stderr"; }
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

# Before migrating, the server refuses to serve.
start
want "unmigrated" "$(curl -s -w ' %{http_code}' -X POST $base/login)" '{"error":"the database schema is not this program'"'"'s; run migrate.kio first"} 503'
want "migrate" "$("$KIO" run migrate.kio --db db="$db" 2>>"$store/stderr")" 'applied 1'
want "migrate again" "$("$KIO" run migrate.kio --db db="$db" 2>>"$store/stderr")" 'up to date'

# Login: a token from token.kio (its MAC checked by openssl) becomes a server-side session.
tok=$(token alice)
IFS=. read -r th tp ts <<<"$tok"
want "token mac" "$(mac "$store/login.key" "$th.$tp")" "$ts"
want "no token" "$(curl -s -w ' %{http_code}' -X POST $base/login)" '{"error":"log in with a bearer token from token.kio"} 401'
want "forged token" "$(code -X POST -H "authorization: Bearer $th.$tp.$(mac "$store/other.key" "$th.$tp")" $base/login)" 401
heads=$(curl -s -D - -o "$store/login.json" -X POST -H "authorization: Bearer $tok" $base/login | tr -d '\r')
has "login 200" "$heads" "HTTP/1.1 200"
has "login body" "$(cat "$store/login.json")" '{"owner":"alice","expires":"'
set_cookie=$(echo "$heads" | sed -n 's/^set-cookie: //p')
cookie=${set_cookie%%;*}
id=${cookie#__Host-session=}
# The cookie is the session id alone: 22 characters of base64url (16 random bytes), no Max-Age.
want "host cookie" "${set_cookie#*;}" " Path=/; Secure; HttpOnly; SameSite=Lax"
want "cookie is an id" "$(printf '%s' "$id" | grep -cE '^[A-Za-z0-9_-]{22}$')" 1
want "cookie round trip" "$(curl -s -H "cookie: theme=dark; $cookie" $base/files)" '{"files":[]}'
# The store's key is the id's SHA-256 (openssl's), so the audit log, which records keys, holds no id.
has "key is the hash" "$(cat "$store/audit.log")" "\"session:$(printf '%s' "$id" | openssl dgst -sha256 -r | cut -c1-64)\""
want "no id in audit" "$(grep -c -- "$id" "$store/audit.log" || true)" 0

# Refused: an id the store does not hold (random, as kio makes one), a cookie that is not an id, and
# the signed cookie before LIB48 (`owner~expiry_ms.mac`); one message.
refused='{"error":"session refused: unknown or expired; log in again"} 401'
unknown=$(openssl rand 16 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
want "unknown id" "$(curl -s -w ' %{http_code}' -H "cookie: __Host-session=$unknown" $base/files)" "$refused"
want "not an id" "$(curl -s -w ' %{http_code}' -H "cookie: __Host-session=${id}x" $base/files)" "$refused"
want "old format" "$(curl -s -w ' %{http_code}' -H "cookie: __Host-session=alice~1796245200000.$(mac "$store/other.key" "__Host-session@1796245200000=alice")" $base/files)" "$refused"
want "no cookie" "$(curl -s -w ' %{http_code}' $base/files)" '{"error":"no session; POST /login with a bearer token first"} 401'
# A refused cookie does not stop a login.
want "login over unknown" "$(code -X POST -H "cookie: __Host-session=$unknown" -H "authorization: Bearer $tok" $base/login)" 200

# Upload a text file and a binary one (NUL, CR LF and `--` inside, and random bytes).
printf 'hello, filedrop\n' >"$store/notes.txt"
{ printf '\x89PNG\r\n\x1a\n\0\0\r\n--\r\n'; head -c 20000 /dev/urandom; } >"$store/pixel.png"
out=$(curl -s -w ' %{http_code}' -H "cookie: $cookie" -F "file=@$store/notes.txt;type=text/plain" -F "file=@$store/pixel.png;type=image/png" $base/files)
want "upload" "${out##* }" 201
has "upload text" "$out" '{"id":1,"name":"notes.txt","size":16,"type":"text/plain","sha256":"'"$(openssl dgst -sha256 -r "$store/notes.txt" | cut -c1-64)"'"'
has "upload binary" "$out" '{"id":2,"name":"pixel.png","size":20016,"type":"image/png"'
png_hash=$(openssl dgst -sha256 -r "$store/pixel.png" | cut -c1-64)
want "stored by hash" "$(ls "$store/files" | sort | tr '\n' ' ')" "$(printf '%s\n' "$png_hash.png" "$(openssl dgst -sha256 -r "$store/notes.txt" | cut -c1-64).txt" | sort | tr '\n' ' ')"
cmp -s "$store/pixel.png" "$store/files/$png_hash.png"; n=$((n + 1))

# List, newest first; download byte-exact with the stored type and a quoted name.
has "list" "$(curl -s -H "cookie: $cookie" $base/files)" '{"files":[{"id":2,"name":"pixel.png"'
heads=$(curl -s -D - -o "$store/got.png" -H "cookie: $cookie" $base/files/2 | tr -d '\r')
cmp "$store/pixel.png" "$store/got.png"; n=$((n + 1))
has "download type" "$heads" "content-type: image/png"
has "download name" "$heads" 'content-disposition: attachment; filename="pixel.png"'
has "sandboxed" "$heads" "content-security-policy: sandbox"
has "nosniff" "$heads" "x-content-type-options: nosniff"
want "text back" "$(curl -s -H "cookie: $cookie" $base/files/1)" "hello, filedrop"

# A path-like filename is stored under the hash and shown as its last segment; HTML is served as bytes.
printf '<script>alert(1)</script>' >"$store/evil"
out=$(curl -s -H "cookie: $cookie" -F "file=@$store/evil;filename=../../etc/cron.d/x.HTML;type=text/html" $base/files)
has "path-like" "$out" '{"id":3,"name":"x.HTML","size":25,"type":"application/octet-stream"'
evil_hash=$(openssl dgst -sha256 -r "$store/evil" | cut -c1-64)
[ -f "$store/files/$evil_hash.html" ] && [ ! -e "$store/etc" ] && [ ! -e "$store/../etc/cron.d/x.HTML" ]; n=$((n + 1))
has "served as bytes" "$(curl -s -D - -o /dev/null -H "cookie: $cookie" $base/files/3 | tr -d '\r')" "content-type: application/octet-stream"
# A name with a quote (curl, as browsers, sends it as `%22`: kept as sent) and non-ASCII:
# RFC 6266 quoted with `_` for each byte outside printable ASCII, and filename*.
out=$(curl -s -H "cookie: $cookie" -F "file=@$store/notes.txt;filename=\"r\\\"é.txt\"" $base/files)
has "quoted name" "$(curl -s -D - -o /dev/null -H "cookie: $cookie" $base/files/4 | tr -d '\r')" \
    "content-disposition: attachment; filename=\"r%22__.txt\"; filename*=UTF-8''r%2522%C3%A9.txt"

# Over the limit (64 KB here): 413, and nothing stored.
head -c 70000 /dev/urandom >"$store/big.bin"
want "too big" "$(curl -s -w ' %{http_code}' -H "cookie: $cookie" -F "file=@$store/big.bin" $base/files)" \
    '{"error":"`big.bin` is 70000 bytes; at most 65536"} 413'
want "not multipart" "$(code -H "cookie: $cookie" -H 'content-type: application/json' -d '{}' $base/files)" 415
want "files kept" "$(ls "$store/files" | wc -l | tr -d ' ')" 3
# Over 1 MB a form is refused before it is parsed (--body-mb 32 is for PUT /files).
head -c 2500000 /dev/urandom >"$store/mid.bin"
want "form over 1 MB" "$(curl -s -w ' %{http_code}' -H "cookie: $cookie" -F "file=@$store/mid.bin" $base/files)" '{"error":"body over 1048576 bytes"} 413'

# A large file: PUT, hashed and stored in 1 MB pieces, then downloaded in 1 MB pieces, both under
# --memory 8. Each request's peak memory and fuel from its audit `end` line.
peak() { grep '"event":"end"' "$store/audit.log" | tail -1 | sed 's/.*"peak_memory":\([0-9]*\).*/\1/'; }
fuel() { grep '"event":"end"' "$store/audit.log" | tail -1 | sed 's/.*"fuel_used":\([0-9]*\).*/\1/'; }
head -c 26214400 /dev/urandom >"$store/large.bin"
large_hash=$(openssl dgst -sha256 -r "$store/large.bin" | cut -c1-64)
out=$(curl -s -w ' %{time_total} %{http_code}' -H "cookie: $cookie" -H 'x-file-name: large.bin' -T "$store/large.bin" $base/files)
want "large put" "${out##* }" 201
has "large hash" "$out" '{"id":5,"name":"large.bin","size":26214400,"type":"application/octet-stream","sha256":"'"$large_hash"'"'
cmp "$store/large.bin" "$store/files/$large_hash.bin"; n=$((n + 1))
[ "$(peak)" -lt 8388608 ] || { echo "FAIL large put peak $(peak)"; exit 1; }; n=$((n + 1))
t=${out% *}; echo "  25 MB PUT: peak_memory $(peak), fuel $(fuel), ${t##* } s"
heads=$(curl -s -D - -o "$store/large.got" -H "cookie: $cookie" $base/files/5 | tr -d '\r')
cmp "$store/large.bin" "$store/large.got"; n=$((n + 1))
has "large length" "$heads" "content-length: 26214400"
has "large name" "$heads" 'content-disposition: attachment; filename="large.bin"'
[ "$(peak)" -lt 8388608 ] || { echo "FAIL large get peak $(peak)"; exit 1; }; n=$((n + 1))
echo "  25 MB GET: peak_memory $(peak), fuel $(fuel)"
# The same bytes again: one stored file, a second entry.
want "large again" "$(code -H "cookie: $cookie" -H 'x-file-name: copy.bin' -T "$store/large.bin" $base/files)" 201
want "one large file" "$(ls "$store/files" | grep -c "^$large_hash")" 1
# Two PUTs of the same new bytes at once (each appends to its own part, then renames; the loser
# finds the name taken and drops its part): both 201, one stored file of the right size, no part
# left. A part left by a stopped run (its name another request's) is never touched or reused.
head -c 3000000 /dev/urandom >"$store/twice.bin"
twice_hash=$(openssl dgst -sha256 -r "$store/twice.bin" | cut -c1-64)
printf 'stale' >"$store/files/$twice_hash.bin.00000000000000000000000000000000.part"
code -H "cookie: $cookie" -H 'x-file-name: twice.bin' -T "$store/twice.bin" $base/files >"$store/put1" & p1=$!
code -H "cookie: $cookie" -H 'x-file-name: twice.bin' -T "$store/twice.bin" $base/files >"$store/put2" & p2=$!
wait $p1; wait $p2
want "racing puts" "$(cat "$store/put1") $(cat "$store/put2")" "201 201"
cmp "$store/twice.bin" "$store/files/$twice_hash.bin"; n=$((n + 1))
renames=$(grep -o '"method":"rename","arg":"[^"]*","bytes":0,"result":"[a-z-]*","to":"'"$twice_hash"'.bin"' "$store/audit.log" | sed 's/.*"result":"\([a-z-]*\)".*/\1/' | sort | tr '\n' ' ')
want "one rename wins" "$renames" "exists ok "
want "parts after race" "$(ls "$store/files" | grep -c '\.part$')" 1
want "stale part kept" "$(cat "$store/files/$twice_hash.bin.00000000000000000000000000000000.part")" stale
rm "$store/files/$twice_hash.bin.00000000000000000000000000000000.part"

# Owners are apart; delete removes the entry and, when no other entry shares it, the file.
bob_cookie=$(curl -s -D - -o /dev/null -X POST -H "authorization: Bearer $(token bob)" $base/login | tr -d '\r' | sed -n 's/^set-cookie: \([^;]*\).*/\1/p')
want "bob sees none" "$(curl -s -H "cookie: $bob_cookie" $base/files)" '{"files":[]}'
want "bob cannot read" "$(code -H "cookie: $bob_cookie" $base/files/2)" 404
want "bob cannot delete" "$(code -X DELETE -H "cookie: $bob_cookie" $base/files/2)" 404
want "delete" "$(code -X DELETE -H "cookie: $cookie" $base/files/2)" 204
want "deleted" "$(code -H "cookie: $cookie" $base/files/2)" 404
[ ! -e "$store/files/$png_hash.png" ]; n=$((n + 1))
want "delete again" "$(code -X DELETE -H "cookie: $cookie" $base/files/2)" 404

# Without a session callers share a bucket per address (30 here): 127.0.0.1's runs out, ::1's
# does not (the audit log names each request's peer); an owner is unaffected.
# Send until the first refusal, so a bucket refilling meanwhile cannot hide it; its headers carry retry-after.
limited=; for i in $(seq 200); do r=$(curl -s -o /dev/null -D - -w 'code:%{http_code}' $base/files | tr -d '\r'); case "$r" in *code:429) limited=$r; break ;; esac; done
has "anon 429" "$limited" "code:429"
has "retry-after" "$limited" "retry-after: "
want "other peer" "$(code $base6/files)" 401
has "peer in audit" "$(cat "$store/audit.log")" '"peer":"::1"'
has "v4 peer in audit" "$(cat "$store/audit.log")" '"peer":"127.0.0.1"'
want "owner unaffected" "$(code -H "cookie: $cookie" $base/files)" 200
# Forged ids spend their address's refused bucket (30 here) and then stop before the sessions
# store: a burst from ::1 gets 429s, and the store is read once per id let through, not per request.
reads=$(grep -c '"cap":"sessions","kind":"Kv","method":"get"' "$store/audit.log")
codes=$(for i in $(seq 40); do code -H "cookie: __Host-session=$(openssl rand 16 | openssl base64 -A | tr '+/' '-_' | tr -d '=')" $base6/files; echo -n ' '; done)
has "forged burst 429" "$codes" "429"
# 30 and those the bucket refilled (1/s) while the burst ran: each 401 one read, each 429 none.
let_through=$(echo "$codes" | tr ' ' '\n' | grep -c 401)
[ "$let_through" -ge 30 ] && [ "$let_through" -lt 40 ] || { echo "FAIL forged burst: $codes"; exit 1; }; n=$((n + 1))
want "store reads" "$(( $(grep -c '"cap":"sessions","kind":"Kv","method":"get"' "$store/audit.log") - reads ))" "$let_through"
want "owner after burst" "$(code -H "cookie: $cookie" $base/files)" 200

# Access lines: one per request, with its id and owner, never the query.
curl -s -o /dev/null -H 'x-request-id: e2e-1' -H "cookie: $cookie" "$base/files/1?token=secret"
has "access log" "$(cat "$store/server.log")" "level=info msg=request request_id=e2e-1 client=alice method=GET path=/files/1 status=200"
has "access 401" "$(cat "$store/server.log")" "level=warn msg=request request_id="
want "no query logged" "$(grep -c 'token=secret' "$store/server.log" || true)" 0

# Restart: the entries, the files and the session (sessions.kv) stay.
stop
start
want "restart keeps" "$(curl -s -H "cookie: $cookie" $base/files/1)" "hello, filedrop"

# Logout deletes the session and clears the cookie; the old cookie, reused, is refused.
has "logout" "$(curl -s -D - -o /dev/null -X POST -H "cookie: $cookie" $base/logout | tr -d '\r')" "set-cookie: __Host-session=; Path=/; Max-Age=0;"
want "cookie after logout" "$(curl -s -w ' %{http_code}' -H "cookie: $cookie" $base/files/1)" "$refused"
want "logout without a session" "$(code -X POST $base/logout)" 204
stop
echo "ok: $n checks"
status=0
