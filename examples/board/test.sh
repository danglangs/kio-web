#!/bin/bash
# board end to end: kio's checks and tests, the split of authority, then the server under --listen
# driven as a browser would (curl with a cookie and the site's Origin): login through the form, a
# thread and a reply, CSRF refused cross-origin, by Referer, with `Origin: null` and without a
# token, form tokens and login tokens checked by openssl independently of kio, XSS payloads
# rendered inert, the feed parsed as XML (Python's xml.dom.minidom, the only Python), the per-address limit,
# and logout (its copied cookie refused).
# KIO=path/to/kio.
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
hasnt() { case "$2" in *"$3"*) echo "FAIL $1: '$3' in '$2'"; exit 1 ;; *) n=$((n + 1)) ;; esac; }
# unpadded base64url HMAC-SHA256 of $2 under the key in file $1
mac() { printf "$2" | openssl dgst -sha256 -hmac "$(head -1 "$1")" -binary | openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# ---- kio: each program checks against its grants; the tests pass.
"$KIO" check server.kio --grants server.grants >/dev/null || { "$KIO" check server.kio --grants server.grants; exit 1; }
"$KIO" check token.kio --grants token.grants --value sub=x >/dev/null
"$KIO" check migrate.kio >/dev/null
"$KIO" test suite.kio --grants tests.grants >/dev/null || { "$KIO" test suite.kio --grants tests.grants; exit 1; }
# What each program may do: the server verifies login tokens (token.kio signs them), signs and
# checks form tokens, and writes posts only through transactions.
want "server authority" "$("$KIO" check server.kio --grants server.grants | grep '^main ' | sed 's/^main *: //')" \
    "req body header_names header_values method peer target, res send, db exec query transaction_rows, sessions delete get scan swap, hits get swap, clock now_ms, login verify, csrf sign verify, rng bytes, out write"
want "server init" "$("$KIO" check server.kio --grants server.grants | grep '^init ' | sed 's/^init *: //')" "conf read"
want "token authority" "$("$KIO" check token.kio --grants token.grants --value sub=x | grep '^main ' | sed 's/^main *: //')" \
    "conf read, login sign, clock now_ms, sub get"
want "migrate authority" "$("$KIO" check migrate.kio | grep '^main ' | sed 's/^main *: //')" "db query transaction"
want "token on :verify" "$("$KIO" check token.kio --grants token.grants --value sub=x --hmac login=env:K:verify 2>&1 | head -1)" \
    'kio: `login` is granted `:verify` but the program can sign with it'
want "server on :verify csrf" "$("$KIO" check server.kio --grants server.grants --hmac csrf=env:K:verify 2>&1 | head -1)" \
    'kio: `csrf` is granted `:verify` but the program can sign with it'

# ---- the server
mkdir "$store/conf"
cp conf/*.html conf/style.css "$store/conf/"
db=$store/board.db
printf 'board-e2e-login-%s\n' "$$" >"$store/login.key"
printf 'board-e2e-csrf-%s\n' "$$" >"$store/csrf.key"
printf 'board-e2e-other-%s\n' "$$" >"$store/other.key"
export BOARD_LOGIN_KEY=$(head -1 "$store/login.key") BOARD_CSRF_KEY=$(head -1 "$store/csrf.key")
grep -v -e '^--dir ' -e '^--db ' -e '^--kv sessions=' -e '^--log ' -e '^--listen ' server.grants >"$store/server.grants"
grep -v -e '^--dir ' token.grants >"$store/token.grants"
# No `origins`: a form must come from the request's own Host (csrf::same_origin_host), so the
# server listens on port 0 and needs no origin before it starts.
sed -e '/^origins = /d' -e 's|^moderators = .*|moderators = ["mod"]|' -e 's|^burst = .*|burst = 80|' -e 's|^post_burst = .*|post_burst = 50|' conf/board.toml >"$store/conf/board.toml"
start() {
    : >"$store/server.out"
    "$KIO" run server.kio --grants "$store/server.grants" --dir conf="$store/conf:ro" --db db="$db" \
        --kv sessions="$store/sessions.kv" --log out="$store/server.log" --audit "$store/audit.log" --listen "127.0.0.1:$1" >"$store/server.out" 2>&1 & server=$!
    for i in $(seq 50); do
        port=$(sed -n 's/^listening on .*:\([0-9]*\)$/\1/p' "$store/server.out")
        [ -n "$port" ] && { base=http://127.0.0.1:$port; return; }
        sleep 0.2
    done
    echo "server did not start"; cat "$store/server.out"; exit 1
}
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
csrf_of() { sed -n 's/.*name="csrf_token" value="\([^"]*\)".*/\1/p' | head -1; }
set_cookie() { tr -d '\r' | sed -n 's/^set-cookie: \([^;]*\).*/\1/p'; }

start 0
want "unmigrated" "$(code $base/)" 503
want "migrate" "$("$KIO" run migrate.kio --db db="$db" 2>>"$store/stderr")" 'applied 1, 2, 3'

# Every page: no script allowed, no framing, no sniffing, not cached.
heads=$(curl -s -D - -o "$store/index.html" $base/ | tr -d '\r')
has "csp" "$heads" "content-security-policy: default-src 'none'; style-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
has "nosniff" "$heads" "x-content-type-options: nosniff"
has "frame" "$heads" "x-frame-options: DENY"
has "no-store" "$heads" "cache-control: no-store"
has "anonymous index" "$(cat "$store/index.html")" '<a href="/login">Log in</a> to post.'
want "style" "$(curl -s -o /dev/null -w '%{content_type}' $base/style.css)" "text/css; charset=utf-8"

# Login: GET /login writes no session (the audit log's sessions lines, before and after): its form
# token is bound to a nonce in a short-lived `__Host-csrf` cookie, the MAC openssl's.
writes() { grep '"cap":"sessions"' "$store/audit.log" | grep -c -e '"method":"swap"' -e '"method":"delete"' || true; }
w0=$(writes)
heads=$(curl -s -D - -o "$store/login.html" $base/login | tr -d '\r')
c0=$(echo "$heads" | set_cookie)
has "pre-session cookie" "$heads" "set-cookie: $c0; Path=/; Max-Age=3600; Secure; HttpOnly; SameSite=Strict"
nonce=${c0#__Host-csrf=}
t0=$(csrf_of <"$store/login.html")
want "form token mac" "${t0#*.}" "$(mac "$store/csrf.key" "csrf-pre\\n${t0%%.*}\\n$nonce")"
want "no session for the form" "$(writes)" "$w0"
tok=$("$KIO" run token.kio --grants "$store/token.grants" --dir conf="$store/conf:ro" --value sub=alice 2>>"$store/stderr")
IFS=. read -r th tp ts <<<"$tok"
want "login token mac" "$(mac "$store/login.key" "$th.$tp")" "$ts"
form() { curl -s -D - -o "$store/post.html" -H "cookie: $1" -H "origin: $2" "${@:4}" "$base$3" | tr -d '\r'; }
# Refused: no Origin or Referer, another origin, no form token, no cookie, another visitor's
# cookie; then taken, with a new session.
want "login without origin" "$(code -H "cookie: $c0" --data-urlencode "csrf_token=$t0" --data-urlencode "login_token=$tok" $base/login)" 403
want "login cross-origin" "$(code -H "cookie: $c0" -H 'origin: https://evil.example' --data-urlencode "csrf_token=$t0" --data-urlencode "login_token=$tok" $base/login)" 403
want "login without token" "$(code -H "cookie: $c0" -H "origin: $base" --data-urlencode "login_token=$tok" $base/login)" 403
has "login without cookie" "$(form "" "$base" /login --data-urlencode "csrf_token=$t0" --data-urlencode "login_token=$tok")" "HTTP/1.1 403"
has "login without cookie why" "$(cat "$store/post.html")" "csrf: the form&#39;s cookie was not sent"
c9=$(curl -s -D - -o /dev/null $base/login | set_cookie)
has "another visitor's cookie" "$(form "$c9" "$base" /login --data-urlencode "csrf_token=$t0" --data-urlencode "login_token=$tok")" "HTTP/1.1 403"
want "no session yet" "$(writes)" "$w0"
forged=$th.$tp.$(mac "$store/other.key" "$th.$tp")
heads=$(form "$c0" "$base" /login --data-urlencode "csrf_token=$t0" --data-urlencode "login_token=$forged")
has "forged login" "$heads" "HTTP/1.1 401"
has "forged why" "$(cat "$store/post.html")" "token refused: bad signature"
heads=$(form "$c0" "$base" /login --data-urlencode "csrf_token=$t0" --data-urlencode "login_token=$tok")
has "login 303" "$heads" "HTTP/1.1 303"
has "login to /" "$heads" "location: /"
c=$(echo "$heads" | set_cookie)
has "host cookie" "$heads" "set-cookie: $c; Path=/; Secure; HttpOnly; SameSite=Lax"
[ "$(writes)" -gt "$w0" ] || { echo "FAIL login wrote no session"; exit 1; }; n=$((n + 1))
# The audit log keys sessions by the id's SHA-256 and never holds an id.
has "key is the hash" "$(cat "$store/audit.log")" "\"session:$(printf '%s' "${c#__Host-session=}" | openssl dgst -sha256 -r | cut -c1-64)\""
want "no id in audit" "$(grep -c -e "${c#__Host-session=}" -e "$nonce" "$store/audit.log" || true)" 0

# Cookies split across headers, as a proxy forwarding HTTP/2 crumbs unjoined sends them.
has "split cookie headers" "$(curl -s -H 'cookie: theme=dark' -H "cookie: $c" $base/)" "<span>alice</span>"

# A thread whose title and post are XSS payloads, then a reply.
page=$(curl -s -H "cookie: $c" $base/)
has "logged in" "$page" "<span>alice</span> <button>Log out</button>"
t=$(echo "$page" | csrf_of)
k1=$(openssl rand -hex 16); k2=$(openssl rand -hex 16)
heads=$(form "$c" "$base" /t --data-urlencode "csrf_token=$t" --data-urlencode "idem=$k1" --data-urlencode "title=<script>alert('t')</script>" \
    --data-urlencode $'body=Hello **world** <script>alert(1)</script>\n\n<img src=x onerror=alert(1)> [x](javascript:alert(1)) [ok](https://kio.example/)')
has "thread 303" "$heads" "HTTP/1.1 303"
has "thread location" "$heads" "location: /t/1"
# The same form posted again (its answer lost): the same 303, no second thread.
has "thread again" "$(form "$c" "$base" /t --data-urlencode "csrf_token=$t" --data-urlencode "idem=$k1" --data-urlencode "title=again" --data-urlencode "body=again")" "location: /t/1"
want "one thread" "$(curl -s $base/ | grep -c '<tr><td><a href="/t/')" 1
want "no key" "$(code -H "cookie: $c" -H "origin: $base" --data-urlencode "csrf_token=$t" --data-urlencode "title=nokey" --data-urlencode "body=x" $base/t)" 400
heads=$(form "$c" "$base" /t/1 --data-urlencode "csrf_token=$t" --data-urlencode "idem=$k2" --data-urlencode $'body=A `reply` with "><svg onload=alert(1)> and [y](JaVaScRiPt:alert(1))\r\n\r\n```\n</div><script>alert(2)</script>\n```')
has "reply 303" "$heads" "location: /t/1?page=1#p2"
has "reply again" "$(form "$c" "$base" /t/1 --data-urlencode "csrf_token=$t" --data-urlencode "idem=$k2" --data-urlencode "body=again")" "location: /t/1?page=1#p2"
page=$(curl -s $base/t/1)
has "title escaped" "$page" "<h1>&lt;script&gt;alert(&#39;t&#39;)&lt;/script&gt;</h1>"
# /feed.xml: the latest threads as Atom, served to anyone; the XSS title is escaped, absolute links
# come from the request's Host, and the document parses.
curl -s -D "$store/feed.head" -o "$store/feed.xml" $base/feed.xml
has "feed type" "$(tr -d '\r' <"$store/feed.head")" "content-type: application/atom+xml; charset=utf-8"
has "feed link" "$(cat "$store/feed.xml")" "<link href=\"$base/t/1\"/>"
has "feed title escaped" "$(cat "$store/feed.xml")" "<title>&lt;script&gt;alert(&#39;t&#39;)&lt;/script&gt;</title>"
hasnt "feed has no raw tag" "$(cat "$store/feed.xml")" "<script"
want "feed parses" "$(python3 -I -c 'import sys, xml.dom.minidom as m; d = m.parse(sys.argv[1]); print(d.documentElement.tagName, len(d.getElementsByTagName("entry")))' "$store/feed.xml")" "feed 1"
has "post rendered" "$page" "<p>Hello <strong>world</strong> &lt;script&gt;alert(1)&lt;/script&gt;</p>"
has "img as text" "$page" "<p>&lt;img src=x onerror=alert(1)&gt; x <a href=\"https://kio.example/\">ok</a></p>"
has "svg as text" "$page" "&quot;&gt;&lt;svg onload=alert(1)&gt;"
has "code block" "$page" "<pre><code>&lt;/div&gt;&lt;script&gt;alert(2)&lt;/script&gt;"
low=$(echo "$page" | tr 'A-Z' 'a-z')
for bad in '<script' '<img' '<svg' 'href="javascript'; do hasnt "inert $bad" "$low" "$bad"; done
# No tag the page holds carries an event handler: each `onerror=` and `onload=` is text.
want "no handler in a tag" "$(echo "$low" | grep -o '<[^>]*>' | grep -c -e 'onerror' -e 'onload' || true)" 0
has "two posts" "$page" "2 posts."
# The costliest Markdown libs/markdown names (tabbed list items with lines after, about 6,200 fuel a
# byte; its bound is 8,000), 4,000 bytes of it, fits server.grants' --fuel (8,000 x 4,000 + the rest).
want "largest post" "$(code -H "cookie: $c" -H "origin: $base" --data-urlencode "csrf_token=$t" --data-urlencode "idem=$(openssl rand -hex 16)" --data-urlencode "body=$(for i in $(seq 300); do printf -- '\t- _\n\t*\n_\n+ `\n'; done | head -c 4000)" $base/t/1)" 303
want "over max_body" "$(code -H "cookie: $c" -H "origin: $base" --data-urlencode "csrf_token=$t" --data-urlencode "idem=$(openssl rand -hex 16)" --data-urlencode "body=$(head -c 4001 /dev/zero | tr '\0' x)" $base/t/1)" 400

# CSRF: the user's cookie from another site, by Origin or Referer, `Origin: null`, without the
# token, with a token not this session's (a fresh /login's): each 403, nothing posted.
attempt() { form "$c" "$1" /t "${@:2}" --data-urlencode "title=forged" --data-urlencode "body=forged"; }
has "cross-origin" "$(attempt https://evil.example --data-urlencode "csrf_token=$t")" "HTTP/1.1 403"
has "cross-origin why" "$(cat "$store/post.html")" "csrf: the request comes from \`https://evil.example\`, not an allowed origin"
want "cross-site referer" "$(code -H "cookie: $c" -H 'referer: https://evil.example/board' --data-urlencode "csrf_token=$t" --data-urlencode title=forged --data-urlencode body=forged $base/t)" 403
has "origin null" "$(attempt null --data-urlencode "csrf_token=$t")" "HTTP/1.1 403"
has "another port" "$(attempt "http://127.0.0.1:1" --data-urlencode "csrf_token=$t")" "HTTP/1.1 403"
has "no token" "$(attempt "$base")" "HTTP/1.1 403"
has "no token why" "$(cat "$store/post.html")" "csrf: no token was sent"
theirs=$(curl -s $base/login | csrf_of)
has "another session's token" "$(attempt "$base" --data-urlencode "csrf_token=$theirs")" "HTTP/1.1 403"
has "another session why" "$(cat "$store/post.html")" "csrf: the token was not issued for this session"
has "forged mac" "$(attempt "$base" --data-urlencode "csrf_token=${t%%.*}.$(mac "$store/other.key" "csrf\\n${t%%.*}\\n${c#__Host-session=}")")" "HTTP/1.1 403"
has "json body" "$(attempt "$base" -H 'content-type: application/json' -H "x-csrf-token: $t")" "HTTP/1.1 415"
# From the site by Referer alone (a browser that sends no Origin): taken.
want "same-site referer" "$(code -H "cookie: $c" -H "referer: $base/" --data-urlencode "csrf_token=$t" --data-urlencode "idem=$(openssl rand -hex 16)" --data-urlencode title=second --data-urlencode body=ok $base/t)" 303
want "threads" "$(curl -s $base/ | grep -c '<tr><td><a href="/t/')" 2
hasnt "nothing forged" "$(curl -s $base/)" "forged"

# Posts edited and deleted by their author, hidden by a moderator (`mod` here), each a form post.
login_as() {
    local h ck tk lt
    h=$(curl -s -D - -o "$store/l.html" $base/login | tr -d '\r'); ck=$(echo "$h" | set_cookie); tk=$(csrf_of <"$store/l.html")
    lt=$("$KIO" run token.kio --grants "$store/token.grants" --dir conf="$store/conf:ro" --value sub=$1 2>>"$store/stderr")
    form "$ck" "$base" /login --data-urlencode "csrf_token=$tk" --data-urlencode "login_token=$lt" | set_cookie
}
has "edit form" "$(curl -s -H "cookie: $c" $base/p/2/edit)" '<form method="post" action="/p/2/edit">'
heads=$(form "$c" "$base" /p/2/edit --data-urlencode "csrf_token=$t" --data-urlencode 'body=edited *reply*')
has "edit 303" "$heads" "location: /t/1?page=1#p2"
has "edited" "$(curl -s $base/t/1)" "<p>edited <em>reply</em></p>"
has "edit cross-origin" "$(form "$c" https://evil.example /p/2/edit --data-urlencode "csrf_token=$t" --data-urlencode 'body=x')" "HTTP/1.1 403"
cm=$(login_as mod)
tm=$(curl -s -H "cookie: $cm" $base/ | csrf_of)
has "alice cannot hide" "$(form "$c" "$base" /p/2/hide --data-urlencode "csrf_token=$t")" "HTTP/1.1 403"
has "hide 303" "$(form "$cm" "$base" /p/2/hide --data-urlencode "csrf_token=$tm")" "HTTP/1.1 303"
hasnt "hidden from anonymous" "$(curl -s $base/t/1)" "edited <em>reply</em>"
has "mod sees it" "$(curl -s -H "cookie: $cm" $base/t/1)" "<p>edited <em>reply</em></p>"
has "delete cross-origin" "$(form "$c" https://evil.example /p/1/delete --data-urlencode "csrf_token=$t")" "HTTP/1.1 403"
has "delete 303" "$(form "$c" "$base" /p/1/delete --data-urlencode "csrf_token=$t")" "HTTP/1.1 303"
page=$(curl -s $base/t/1)
has "deleted" "$page" "Deleted by its author."
hasnt "deleted text" "$page" "Hello <strong>world</strong>"

# Access lines: one per request, with its id and user, never the query.
curl -s -o /dev/null -H 'x-request-id: e2e-1' -H "cookie: $c" "$base/t/1?token=secret"
has "access log" "$(cat "$store/server.log")" "level=info msg=request request_id=e2e-1 client=alice method=GET path=/t/1 status=200"
has "access 403" "$(cat "$store/server.log")" "level=warn msg=request request_id="
want "no query logged" "$(grep -c 'token=secret' "$store/server.log" || true)" 0

# Logout is a form post: refused without its token; then the session is deleted and the copied
# cookie refused.
want "logout without token" "$(code -X POST -H "cookie: $c" -H "origin: $base" $base/logout)" 403
heads=$(form "$c" "$base" /logout --data-urlencode "csrf_token=$t")
has "logout 303" "$heads" "location: /"
has "logout clears" "$heads" "set-cookie: __Host-session=; Path=/; Max-Age=0;"
heads=$(curl -s -D - -o "$store/after.html" -H "cookie: $c" $base/ | tr -d '\r')
has "anonymous after" "$(cat "$store/after.html")" '<a href="/login">Log in</a> to post.'
has "cookie cleared" "$heads" "set-cookie: __Host-session=; Path=/; Max-Age=0;"
# The login form with the dead cookie: two set-cookie in one response, the form's and the clearing.
heads=$(curl -s -D - -o /dev/null -H "cookie: $c" $base/login | tr -d '\r')
want "login form cookies" "$(echo "$heads" | grep -c '^set-cookie: ')" 2
has "login form csrf cookie" "$heads" "set-cookie: __Host-csrf="
has "login form clears" "$heads" "set-cookie: __Host-session=; Path=/; Max-Age=0;"
has "post after logout" "$(attempt "$base" --data-urlencode "csrf_token=$t")" "HTTP/1.1 403"
has "ended why" "$(cat "$store/post.html")" "your session has ended; load the page again"

# Each address has a bucket (80 here): a burst runs it out, with retry-after.
# Send until the first refusal, so a bucket refilling meanwhile cannot hide it; its headers carry retry-after.
limited=; for i in $(seq 200); do r=$(curl -s -o /dev/null -D - -w 'code:%{http_code}' $base/style.css | tr -d '\r'); case "$r" in *code:429) limited=$r; break ;; esac; done
has "429" "$limited" "code:429"
has "retry-after" "$limited" "retry-after: "
stop
echo "ok: $n checks"
status=0
