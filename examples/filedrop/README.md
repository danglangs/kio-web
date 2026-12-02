# filedrop

A small file-drop service built from kiolang's libraries (LIB45), written from kio's public docs and libs/ only: no Python, no wrapper. A login token (libs/jwt, checked with a verify-only key) is traded for a signed `__Host-session` cookie (libs/cookie, a second key); uploads are `multipart/form-data` (libs/multipart), stored under their SHA-256 in a granted directory, never under the client's name; entries live in SQLite under libs/sqlmigrate; each owner, and each client address without a session, is rate limited (libs/ratelimit); every request is one access line (libs/log); settings come from TOML (libs/config) read once in `init`.

```
conf/filedrop.toml ──> init (once) ──┐
                                     v
token.kio (login sign) ── token ──> POST /login ──> set-cookie __Host-session (session sign)
browser, curl ── cookie ──────────> server.kio ──> files/<sha256>.<ext>   (--dir files)
                                     (--listen)  └─> files table (filedrop.db) <── migrate.kio (the only CREATE)
```

| Program | Libraries | What it does |
|---|---|---|
| [migrate.kio](migrate.kio) | sqlmigrate | applies [filedrop.kio](filedrop.kio)'s migrations |
| [server.kio](server.kio) | router, jwt, cookie, multipart, ratelimit, log, config, sqlmigrate | the service ([site.kio](site.kio)) |
| [token.kio](token.kio) | jwt, config | mints a login token for `sub`, valid 10 minutes |

## Routes

| Route | Answer |
|---|---|
| `POST /login` with `authorization: Bearer <token>` | 200 `{owner, expires}` and `set-cookie: __Host-session=..; Path=/; Max-Age=28800; Secure; HttpOnly; SameSite=Lax`; 401 naming why the token was refused (`www-authenticate` too) |
| `POST /logout` | 204, the cookie cleared |
| `POST /files` (`multipart/form-data`, each file a part with a filename) | 201 `{files: [{id, name, size, type, sha256, created}]}`; 400 for a body multipart refuses or no file, 413 for a file over `max_bytes`, more than `max_files` or over `max_total` (nothing is stored), 415 for another content type |
| `GET /files` | the owner's entries, newest first |
| `GET /files/:id` | the bytes, `content-type` the stored type, `content-disposition: attachment; filename=".."` (RFC 6266), `content-security-policy: sandbox`, `nosniff`; 404 for another owner's |
| `DELETE /files/:id` | 204; the stored file goes when no other entry has the same bytes |
| anything else | 401 without a good session, 404, 405 with `allow`, 413 over 1 MB, 429 with `retry-after`, 503 before migrate.kio |

## Rules

- **Sessions**: the cookie's value is `owner~expiry_ms.mac` from `cookie::sign_until` with the `session` key (owner `url_encode`d; `mac` the HMAC-SHA256 of `__Host-session@expiry_ms=owner`, unpadded base64url), read back by `cookie::verify_at`. A cookie that does not verify or has expired is a 401, never read as no session; the two share one message, `session refused: bad signature or expired; log in again`, since `verify_at` does not tell them apart. `POST /login` and `/logout` ignore such a cookie, so an expired session can log in again. `__Host-` makes browsers keep it only from a secure origin, for `/`, with no `Domain`; `SameSite=Lax` keeps it off cross-site `POST` and `DELETE` (the CSRF rule). Revocation is the key: change `FILEDROP_SESSION_KEY` and every session ends. A cookie from before LIB46 (`owner~expiry_s` under plain `cookie::sign`) does not verify, so the upgrade ended every session once.
- **Login tokens**: HS256, verified by `jwt::verify` with `iss` and `aud` from the settings and `exp` required. The server's grant is `--hmac login=env:FILEDROP_LOGIN_KEY:verify`, so it cannot mint one; token.kio holds `sign` and is run by whoever lets people in. The two keys are separate, so a session cookie is not a login token and a token's MAC is not a cookie's.
- **Stored names**: `<sha256 hex>.<ext>`, the extension the display name's last one when 1 to 8 letters and digits, lowercased, else none. The client's filename never reaches a path.
- **Display names**: the client's filename after its last `/` or `\` (RFC 7578 4.2), control characters as `_`, at most 255 bytes, `file` if nothing is left: `../../etc/cron.d/x.HTML` is shown as `x.HTML`, stored as `<hash>.html`. As browsers do, curl sends a `"` in a filename as `%22`; it is kept as sent.
- **Downloads**: `filename="..."` with every byte outside printable ASCII and every `"` and `\` as `_`, and `filename*=UTF-8''..` (percent-encoded) when that changed anything. The type is the client's when `files.types` lists it (parameters dropped), else `application/octet-stream`: an uploaded `text/html` page is served as bytes, as an attachment, in a sandbox.
- **Shared bytes**: the same bytes with the same extension are one stored file (`write`, which replaces atomically, so a download never sees part of one). A delete removes the entry, counts the entries left with that name, then removes the file if none; an upload of the same bytes landing between the count and the remove leaves an entry whose file is gone, and its download says so (500). kio has no lock across a `Dir` and a `Db` (kiolang libs/FRICTION.md, LIB45 rows).
- **Limits**: each owner (60, then 10/s) and each client address without a session (10, then 1/s), keyed by `ratelimit::peer_key(req.peer())` (an IPv6 client by its /64), state in a `:memory:` `Kv`. Behind a proxy `req.peer()` is the proxy's address, so every anonymous caller shares its bucket again.
- **Access lines**: `level=info msg=request request_id=.. client=alice method=GET path=/files/1 status=200`, warn for a 4xx, error for a 5xx; the path without its query.

## Authority

`kio check` of each program (the `dep` lines left out):

```
$ kio check server.kio --grants server.grants
init                   : conf read
main                   : req body header_names header_values method peer target, res send, db exec_rows query, files read remove write, hits get swap, clock now_ms, session sign verify, login verify, rng bytes, out write
cookie::sign_until     : key sign
cookie::verify_at      : key verify
filedrop::find         : db query
filedrop::insert       : db exec_rows
filedrop::list         : db query
filedrop::load         : conf read
filedrop::ready        : db query
filedrop::remove       : db exec_rows query
jwt::verify            : key verify, clock now_ms
jwt::verify_at         : key verify
log::request_id        : rng bytes
log::request_id_of     : rng bytes
ratelimit::allow       : kv get swap, clock now_ms
router::request        : req body header_names header_values method target
router::send           : res send
site::delete           : db exec_rows query, files remove
site::download         : db query, files read
site::handle           : env.db exec_rows query, env.files read remove write, env.hits get swap, env.clock now_ms, env.session sign verify, env.login verify, env.rng bytes
site::limited          : hits get swap, clock now_ms
site::list             : db query
site::login            : login verify, session sign, clock now_ms
site::serve            : env.db exec_rows query, env.files read remove write, env.hits get swap, env.clock now_ms, env.session sign, env.login verify
site::session_cookie   : session sign
site::session_owner    : session verify
site::upload           : db exec_rows, files write, clock now_ms
sqlmigrate::is_current : db query

216 more use no capability, 142 are unreached (14 use a capability); --all lists every function
```

```
$ kio check token.kio --grants token.grants --value sub=alice
main           : conf read, login sign, clock now_ms, sub get
filedrop::load : conf read
jwt::issue     : key sign, clock now_ms
jwt::sign      : key sign
```

```
$ kio check migrate.kio
main                : db query transaction
sqlmigrate::migrate : db query transaction
...
```

Read together: the server reads `conf` only in `init`; it can `verify` with the `login` key and never `sign` (the host refuses token.kio on a `:verify` grant, and the server with `session` on one: test.sh checks both); `session sign` is reached only through `site::login`, after a token verified. It reaches no `Http`. Its file writes are one call, `site::upload`'s `files write` under a name it computed from the hash; `files remove` is reached only through `site::delete`, after the owner's row was deleted; `files read` only through `site::download`, after the owner's row was found. Its SQL is `filedrop::insert` (`exec_rows`, an `INSERT .. RETURNING`), `remove` (`exec_rows`, a `DELETE .. RETURNING`, then a count) and reads; only migrate.kio holds `transaction` and creates tables. The `Rng` is drawn only by `log::request_id`.

## Run

```
kio run migrate.kio --db db=filedrop.db                               # at deploy; a rerun is "up to date"
mkdir -p store
FILEDROP_SESSION_KEY=... FILEDROP_LOGIN_KEY=... kio run server.kio --grants server.grants   # http://127.0.0.1:8080/
FILEDROP_LOGIN_KEY=... kio run token.kio --grants token.grants --value sub=alice             # prints the token
```

[server.grants](server.grants): `--dir conf=conf:ro --dir files=store --db db=filedrop.db --kv hits=:memory: --clock clock --hmac session=env:FILEDROP_SESSION_KEY --hmac login=env:FILEDROP_LOGIN_KEY:verify --rng rng --log out=server.log --listen 127.0.0.1:8080 --fuel 35000000`. A browser keeps a `__Host-` cookie only from a secure origin (`localhost` counts in Chrome and Firefox); behind TLS, run with `--host` for the public name.

```
$ curl -s -D - -o /dev/null -X POST -H "authorization: Bearer $TOKEN" localhost:8080/login | grep set-cookie
set-cookie: __Host-session=alice~1796245200000.Qm9..; Path=/; Max-Age=28800; Secure; HttpOnly; SameSite=Lax
$ curl -s -H "cookie: __Host-session=alice~1796245200000.Qm9.." -F file=@notes.txt localhost:8080/files
{"files":[{"id":1,"name":"notes.txt","size":16,"type":"text/plain","sha256":"504e6402..","created":"2026-12-02T14:03:14.325Z"}]}
```

## Tests

`kio test suite.kio --grants tests.grants`: 17 tests, 4 of them properties (100 cases each). Settings and their errors at line and column; display names, extensions, stored names, RFC 6266 headers and served types; the service through `site::handle` over a fresh database and directory, with tokens minted by testdata/login.key: login and its cookie, refused tokens (none, a changed signature, a session cookie as a token, the wrong audience), a forged, re-signed-for-another-cookie, old-format (plain `sign`) or expired session (expired and forged one message), login over a bad cookie, logout; upload, list, download, delete, owners kept apart, shared bytes kept until the last entry goes; each refused upload (413 per file, per count, per total, nothing stored; no file, 415, a cut body); a `text/html` upload served as bytes; 503 before migrating, 404, 405; both rate-limit buckets, an anonymous one per address (an IPv6 client by its /64); access lines. Properties: any filename (bare, after `../`, before `/..`, after `..\`) gives a display name that is one segment without control bytes and a stored name that is the hash and a short lowercase extension; any name gives a printable header with one quoted string whose `filename*` decodes back to it; any file with any name uploads and downloads byte for byte, named as `display_name` says; random bytes as a body, or a good body with any one byte changed, get a 400, 201 or 413, never a trap.

`KIO=path/to/kio ./test.sh`: the checks, the tests, the authority lines and three refusals (`session` on `:verify`, token.kio on `:verify`, `files` on `:ro`), then the server under `--listen` on a free port of `[::]` (dual-stack, reached from `127.0.0.1` and `::1`): 503 before migrating, migrate and its rerun; token.kio's token checked by `openssl dgst -hmac` (independently of kio); login refused without a token and with one signed by the other key; the cookie's attributes and its MAC (`__Host-session@expiry_ms=owner`) checked by openssl; the cookie round trip; forged cookies (another owner's name, another key, none), an expired one openssl signs (the forged message) and one in the format before `sign_until` refused, and one openssl signs with the session key accepted; a login over a forged cookie; a text and a binary upload (NUL, CR LF, `--` and 20 KB of random bytes) stored under their openssl hashes; list; downloads `cmp`-exact with type, name, sandbox and nosniff; a path-like `text/html` upload stored as `<hash>.html`, nothing outside the directory, served as bytes; a `%22` and non-ASCII name's header; a 70 KB file over a 64 KB limit refused and nothing stored; 415; owners apart; delete removing the file, then 404; logout; the anonymous bucket's 429 with `retry-after` for `127.0.0.1` while `::1` has its own (both peers in the audit log) and an owner is unaffected; access lines with the id and owner and never the query; a restart that keeps the files and the session. 62 checks.

## Size and cost

Code lines (no blanks or comments): filedrop.kio 131, site.kio 151, the three mains 25, so **307** of app; tests.kio 278; the ten libraries loaded, 2,794 (config 665, sqlmigrate 152, router 280, url 379, jwt 94, cookie 178, datetime 455, multipart 228, ratelimit 154, log 209); test.sh 180 lines.

Fuel per request (the audit log's `fuel_used`, kiolang 6ad9930, P22's sha256): login 227 K, list (7 entries) 310 K, download 205 K (6 B or 256 KB alike), delete 194 K, a 401 without a session 156 K (156 K with a forged cookie); an upload of 6 B 270 K, 64 KB 5.9 M, 256 KB 22.8 M, two of 160 KB (`max_total`, 320 KB) 28.6 M, 256 KB and 64 KB alike. `init` 667 K once. An upload is almost all `Bytes.sha256`, about 82 fuel a byte since kiolang P22 (was 130: 256 KB 35.3 M, two of 160 KB 44.1 M at kio 0.1.20), so `--listen`'s default 10 M a request holds about 110 KB: server.grants raises `--fuel` to 35 M, `max_total`'s 28.6 M and about 20% over (kiolang libs/FRICTION.md, LIB45 rows).
