# filedrop

A small file-drop service built from kiolang's libraries (LIB45), written from kio's public docs and libs/ only: no Python, no wrapper. A login token (libs/jwt, checked with a verify-only key) is traded for a server-side session (libs/session, in a `Kv` grant; the `__Host-session` cookie carries only its random id); uploads are `multipart/form-data` (libs/multipart) up to 1 MB, or one file up to 32 MB as a `PUT /files` body read in 1 MB pieces (kio H74), stored under their SHA-256 in a granted directory, never under the client's name; downloads are sent in 1 MB pieces (kio H75), so a request's guest memory stays near 2.4 MB whatever the file's size; entries live in SQLite under libs/sqlmigrate; each owner, and each client address without a session, is rate limited (libs/ratelimit); every request is one access line (libs/log); settings come from TOML (libs/config) read once in `init`.

```
conf/filedrop.toml ──> init (once) ──┐
                                     v
token.kio (login sign) ── token ──> POST /login ──> set-cookie __Host-session=<id>
                                                 └─> sessions.kv: session:<sha256(id)> = {owner, times}
browser, curl ── cookie ──────────> server.kio ──> files/<sha256>.<ext>   (--dir files)
                                     (--listen)  └─> files table (filedrop.db) <── migrate.kio (the only CREATE)
```

| Program | Libraries | What it does |
|---|---|---|
| [migrate.kio](migrate.kio) | sqlmigrate | applies [filedrop.kio](filedrop.kio)'s migrations |
| [server.kio](server.kio) | router, jwt, session, multipart, ratelimit, log, config, sqlmigrate | the service ([site.kio](site.kio)) |
| [token.kio](token.kio) | jwt, config | mints a login token for `sub`, valid 10 minutes |

## Routes

| Route | Answer |
|---|---|
| `POST /login` with `authorization: Bearer <token>` | 200 `{owner, expires}` (`expires`: the absolute timeout) and `set-cookie: __Host-session=<id>; Path=/; Secure; HttpOnly; SameSite=Lax`; 401 naming why the token was refused (`www-authenticate` too) |
| `POST /logout` | 204, the session deleted and the cookie cleared |
| `POST /files` (`multipart/form-data`, each file a part with a filename) | 201 `{files: [{id, name, size, type, sha256, created}]}`; 400 for a body multipart refuses or no file, 413 for a file over `max_bytes`, more than `max_files` or over `max_total` (nothing is stored), 415 for another content type |
| `PUT /files` (the body the file, `x-file-name: <name>`, `content-type` optional) | 201 `{files: [{..}]}` as above; 400 without `x-file-name` or with an empty body, 413 over `max_put` (32 MB) |
| `GET /files` | the owner's entries, newest first |
| `GET /files/:id` | the bytes, in 1 MB pieces with `content-length`, `content-type` the stored type, `content-disposition: attachment; filename=".."` (RFC 6266), `content-security-policy: sandbox`, `nosniff`; 404 for another owner's |
| `DELETE /files/:id` | 204; the stored file goes when no other entry has the same bytes |
| anything else | 401 without a good session, 404, 405 with `allow`, 413 over 1 MB (any route but `PUT /files`; the host's own 413 over 32 MB, `--body-mb`), 429 with `retry-after`, 503 before migrate.kio |

## Rules

- **Sessions**: libs/session in the `sessions` `Kv` (its own grant, a file, so sessions outlive a restart; the rate limits' store is `:memory:`). Login makes a session holding `{"owner": sub}`; the cookie's value is its id alone, 16 random bytes in 22 characters of base64url, with no owner, MAC or `Max-Age`; the store's key is `session:` + the id's SHA-256, so the audit log, which records keys, never holds a live id. Every request loads it; it ends `session.idle_s` after the last request (30 minutes) or `session.absolute_s` after login (8 hours), whichever is first, and at logout, which deletes it: a copied cookie is refused from then on, as is an id the store does not hold (one message, `session refused: unknown or expired; log in again`). `POST /login` and `/logout` ignore a refused cookie, so an expired session can log in again; a login over a live session destroys it and creates a new one for the new owner (a new id, so the old one is worthless after, against session fixation; and a new `absolute_s` from this login, which `expires` reports). `__Host-` makes browsers keep the cookie only from a secure origin, for `/`, with no `Domain`; `SameSite=Lax` keeps it off cross-site `POST` and `DELETE` (the CSRF rule). Revocation: logout ends one session; deleting sessions.kv (server stopped) ends them all. Before LIB48 the cookie was `owner~expiry_ms.mac` from `cookie::sign_until` with a `session` key, which only a key change could revoke; such a cookie is now refused, so the upgrade ended every session once.
- **Login tokens**: HS256, verified by `jwt::verify` with `iss` and `aud` from the settings and `exp` required. The server's grant is `--hmac login=env:FILEDROP_LOGIN_KEY:verify`, so it cannot mint one; token.kio holds `sign` and is run by whoever lets people in. A session cookie holds no MAC, so it is never a login token.
- **Stored names**: `<sha256 hex>.<ext>`, the extension the display name's last one when 1 to 8 letters and digits, lowercased, else none. The client's filename never reaches a path.
- **Display names**: the client's filename after its last `/` or `\` (RFC 7578 4.2), control characters as `_`, at most 255 bytes, `file` if nothing is left: `../../etc/cron.d/x.HTML` is shown as `x.HTML`, stored as `<hash>.html`. As browsers do, curl sends a `"` in a filename as `%22`; it is kept as sent.
- **Downloads**: `filename="..."` with every byte outside printable ASCII and every `"` and `\` as `_`, and `filename*=UTF-8''..` (percent-encoded) when that changed anything. The type is the client's when `files.types` lists it (parameters dropped), else `application/octet-stream`: an uploaded `text/html` page is served as bytes, as an attachment, in a sandbox.
- **Large files**: `PUT /files` is checked (session, limits, name, size) before a byte is read; `site::receive` then hashes the host's spooled body in 1 MB `body_range` pieces (`Sha256::new().update(..)`), and `site::land` appends it in 1 MB pieces to `<hash>.<ext>.<32 hex>.part`, then `Dir.rename`s that to `<hash>.<ext>`, which never replaces: the stored name is known only after a first pass, and the file appears under it whole or not at all. The 32 hex digits are 16 bytes from `rng`, drawn per request: two requests' parts share a name with odds of 2^-128, so two `PUT`s of the same new bytes at once each append to their own part; the second rename finds the name taken (`IoErr::Exists`), the bytes there are the same, so its part is removed and its entry recorded. A request ID would not do: a client may send its own `x-request-id`, the same on two requests. A part that fails (append or rename) is removed; one left by a run stopped mid-append (`--fuel`, `--timeout`, a killed host) stays, under a name no request will draw again, never listed or served (no entry names it). The app cannot tell such a part from a live upload's (a `Dir.stat` has no time), so it never sweeps them: delete `*.part` in the files directory while the server is stopped. `GET /files/:id` checks the stored file's size against the entry's (500 if they differ), then `site::send` sends the head with `begin` and the file in 1 MB `read_range` pieces with `write` and `end`; a file cut short meanwhile stops the run, and the client gets a 500, never part of the body.
- **Shared bytes**: the same bytes with the same extension are one stored file (a form's by `write`, which replaces atomically; a `PUT`'s by `rename`, which never replaces, so the first of two at once lands and the second keeps it). A delete removes the entry, counts the entries left with that name, then removes the file if none; an upload of the same bytes landing between the count and the remove leaves an entry whose file is gone, and its download says so (500). kio has no lock across a `Dir` and a `Db` (kiolang libs/FRICTION.md, LIB45 rows).
- **Limits**: each owner (60, then 10/s) and each client address without a session (10, then 1/s), keyed by `ratelimit::peer_key(req.peer())` (an IPv6 client by its /64), state in a `:memory:` `Kv`. A refused session cookie (forged, expired, logged out) spends from its address's `refused:` bucket instead (the anonymous rate, its own bucket so logins do not hold up owners), and a request with a session cookie is let through to the sessions store only while that bucket has room (looked at, not spent): forged ids reach the store no faster than `anon_per_s`, and an owner on an address sending them waits too. Behind a proxy `req.peer()` is the proxy's address, so every anonymous caller shares its bucket again.
- **Access lines**: `level=info msg=request request_id=.. client=alice method=GET path=/files/1 status=200`, warn for a 4xx, error for a 5xx; the path without its query.

## Authority

`kio check` of each program (the `dep` lines left out):

```
$ kio check server.kio --grants server.grants
init                   : conf read
main                   : req body body_len body_range header_names header_values method peer target, res begin end send write, db exec_rows query, files append read_range remove rename stat write, hits get swap, sessions delete get swap, clock now_ms, login verify, rng bytes, out write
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
router::send           : res send
session::create        : kv swap, clock now_ms, rng bytes
session::destroy       : kv delete
session::load          : kv delete get swap, clock now_ms
session::put_new       : kv swap, clock now_ms, rng bytes
site::caller           : sessions delete get swap, clock now_ms
site::delete           : db exec_rows query, files remove
site::download         : db query, files stat
site::gate             : hits get, clock now_ms
site::handle           : env.db exec_rows query, env.files remove stat write, env.hits get swap, env.sessions delete get swap, env.clock now_ms, env.login verify, env.rng bytes
site::land             : req body_len body_range, files append remove rename
site::limited          : hits get swap, clock now_ms
site::list             : db query
site::login            : env.sessions delete swap, env.clock now_ms, env.login verify, env.rng bytes
site::logout           : sessions delete
site::put              : clock now_ms
site::receive          : req body_len body_range, db exec_rows, files append remove rename, rng bytes
site::send             : res begin end send write, files read_range
site::serve            : env.db exec_rows query, env.files remove stat write, env.hits get swap, env.sessions delete swap, env.clock now_ms, env.login verify, env.rng bytes
site::spend            : hits get swap, clock now_ms
site::upload           : db exec_rows, files write, clock now_ms
sqlmigrate::is_current : db query

237 more use no capability, 166 are unreached (25 use a capability); --all lists every function
```

Before LIB48 (signed cookies), `main` held `session sign verify` (an `Hmac` grant, `FILEDROP_SESSION_KEY`) where it now holds a store:

```
before: .. hits get swap, clock now_ms, session sign verify, login verify, rng bytes, out write
after:  .. hits get swap, sessions delete get swap, clock now_ms, login verify, rng bytes, out write
```

The server signs nothing any more: its one key verifies login tokens, and no secret of its own needs keeping or rotating. A forged session is no longer stopped by a MAC but by the store (an id it does not hold is refused), and the store's grant adds `delete`: a load deletes an expired record, logout a live one.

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

Read together: the server reads `conf` only in `init`; it can `verify` with the `login` key and never `sign` (the host refuses token.kio on a `:verify` grant: test.sh checks it); a session is written (`sessions swap`, with an `rng` draw) by `site::login`, after a token verified, and deleted (`sessions delete`) only by a load that finds it expired, by `site::logout`, and by `site::login` replacing the request's live session. `site::gate` only reads the rate limits' store. It reaches no `Http`. Its file writes are `site::upload`'s `files write` and `site::land`'s `files append` and `rename`, each under a name it computed from the hash (`land`'s append to a part, the rename onto the stored name, never replacing); `files remove` is reached through `site::delete`, after the owner's row was deleted, and `site::receive` and `site::land`, for the request's own part; `files read_range` only through `site::send`, for the entry `site::download` found the owner's (`files stat`). The request body past 1 MB is read only by `site::receive` (`req body_len body_range`), and the response in pieces only by `site::send` (`res begin end write`). Its SQL is `filedrop::insert` (`exec_rows`, an `INSERT .. RETURNING`), `remove` (`exec_rows`, a `DELETE .. RETURNING`, then a count) and reads; only migrate.kio holds `transaction` and creates tables. The `Rng` is drawn by `log::request_id`, for session ids by `site::login`, and for a part's name by `site::receive`.

## Run

```
kio run migrate.kio --db db=filedrop.db                               # at deploy; a rerun is "up to date"
mkdir -p store
FILEDROP_LOGIN_KEY=... kio run server.kio --grants server.grants                            # http://127.0.0.1:8080/
FILEDROP_LOGIN_KEY=... kio run token.kio --grants token.grants --value sub=alice             # prints the token
```

[server.grants](server.grants): `--dir conf=conf:ro --dir files=store --db db=filedrop.db --kv hits=:memory: --kv sessions=sessions.kv --clock clock --hmac login=env:FILEDROP_LOGIN_KEY:verify --rng rng --log out=server.log --listen 127.0.0.1:8080 --body-mb 32 --fuel 3000000000`. Every request may now send 32 MB, which the host receives (spooled to its temp directory, under its spool budget) before `main` runs and before the session is checked: `main` refuses one over 1 MB on any route but `PUT /files` without reading it. A browser keeps a `__Host-` cookie only from a secure origin (`localhost` counts in Chrome and Firefox); behind TLS, run with `--host` for the public name.

```
$ curl -s -D - -o /dev/null -X POST -H "authorization: Bearer $TOKEN" localhost:8080/login | grep set-cookie
set-cookie: __Host-session=x3Kq9vB0aLr2T5mWc8YpZg; Path=/; Secure; HttpOnly; SameSite=Lax
$ curl -s -H "cookie: __Host-session=x3Kq9vB0aLr2T5mWc8YpZg" -F file=@notes.txt localhost:8080/files
{"files":[{"id":1,"name":"notes.txt","size":16,"type":"text/plain","sha256":"504e6402..","created":"2026-12-02T14:03:14.325Z"}]}
$ curl -s -H "cookie: __Host-session=x3Kq9vB0aLr2T5mWc8YpZg" -H "x-file-name: disk.img" -T disk.img localhost:8080/files
{"files":[{"id":2,"name":"disk.img","size":26214400,"type":"application/octet-stream","sha256":"9f2c41d0..","created":"2026-12-02T14:03:20.811Z"}]}
```

## Tests

`kio test suite.kio --grants tests.grants`: 21 tests, 4 of them properties (100 cases each). Settings and their errors at line and column; display names, extensions, stored names, RFC 6266 headers and served types; the service through `site::handle` over a fresh database and directory, with tokens minted by testdata/login.key: login and its cookie (a 22-character id, only its hash a store key), refused tokens (none, a changed signature, a session cookie as a token, the wrong audience), an unknown id, a cookie that is not an id, a signed cookie from before LIB48 and the id under another cookie name refused (one message), login over a refused cookie, a login over a live session replacing it (a new id, the old one refused, a new absolute limit that outlasts the first), refused cookies spending their address's bucket on any route until session cookies from it, forged or live, get 429 before the store while anonymous calls and other addresses go on, logout deleting the session (its cookie refused after); under kio test's fixed clock (`sleep_ms`), the idle timeout (each request moves it; 120 s without one ends the session at that millisecond and deletes its record) and the absolute one (a session used every 100 s still ends 600 s after login); upload, list, download, delete, owners kept apart, shared bytes kept until the last entry goes; each refused upload (413 per file, per count, per total, nothing stored; no file, 415, a cut body); `PUT /files` checked before its body is read (the display name and served type it will store, 400 without `x-file-name` or with an empty body, 413 over `max_put`, 401 without a session) and a body over 1 MB on another route 413 (the reading and storing need an `Incoming`, so test.sh's); a `text/html` upload served as bytes; 503 before migrating, 404, 405; both rate-limit buckets, an anonymous one per address (an IPv6 client by its /64); access lines. Properties: any filename (bare, after `../`, before `/..`, after `..\`) gives a display name that is one segment without control bytes and a stored name that is the hash and a short lowercase extension; any name gives a printable header with one quoted string whose `filename*` decodes back to it; any file with any name uploads and downloads byte for byte, named as `display_name` says; random bytes as a body, or a good body with any one byte changed, get a 400, 201 or 413, never a trap.

`KIO=path/to/kio ./test.sh`: the checks, the tests, the authority lines and two refusals (token.kio on `:verify`, `files` on `:ro`), then the server under `--listen` on a free port of `[::]` (dual-stack, reached from `127.0.0.1` and `::1`): 503 before migrating, migrate and its rerun; token.kio's token checked by `openssl dgst -hmac` (independently of kio); login refused without a token and with one signed by the other key; the cookie's attributes (no `Max-Age`) and its value, 22 characters of base64url; the cookie round trip; the store's key in the audit log is `session:` and openssl's SHA-256 of the id, and the id appears nowhere in it; an unknown id (16 bytes from `openssl rand`), a cookie that is not an id and one in the signed format before LIB48 refused with one message, no cookie; a login over an unknown id; a text and a binary upload (NUL, CR LF, `--` and 20 KB of random bytes) stored under their openssl hashes; list; downloads `cmp`-exact with type, name, sandbox and nosniff; a path-like `text/html` upload stored as `<hash>.html`, nothing outside the directory, served as bytes; a `%22` and non-ASCII name's header; a 70 KB file over a 64 KB limit refused and nothing stored; 415; a 2.5 MB form 413; a 25 MB `PUT` (curl `-T`) whose entry's sha256 is openssl's and whose stored file is `cmp`-exact, and its download `cmp`-exact with `content-length: 26214400`, each under `--memory 8` (the whole server runs under it) with the audit's `peak_memory` under 8 MB; the same 25 MB again, one stored file; two `PUT`s of the same new 3 MB at once, both 201, one stored file `cmp`-exact, the audit log's two renames onto it one `ok` and one `exists`, no part left but a stale one planted beforehand, untouched; owners apart; delete removing the file, then 404; logout; the anonymous bucket's 429 with `retry-after` for `127.0.0.1` while `::1` has its own (both peers in the audit log) and an owner is unaffected; access lines with the id and owner and never the query; a restart that keeps the files and the session (sessions.kv); logout with the cookie, then that cookie reused: 401; a logout without a session; a burst of 40 forged ids from `::1` gets 429s once its refused bucket (30 here) is spent, the audit log showing one sessions-store `get` per id let through and none for a 429, and the owner from `127.0.0.1` unaffected. 83 checks.

## Size and cost

Code lines (no blanks or comments): filedrop.kio 135, site.kio 250, the three mains 28, so **413** of app; tests.kio 386; the eleven libraries loaded, 2,913 (config 665, sqlmigrate 152, router 280, url 379, jwt 94, session 119, cookie 178, datetime 455, multipart 228, ratelimit 154, log 209); test.sh 232 lines.

Large files (test.sh, kiolang 057ccc4, `--memory 8`; the audit's `end` line):

| Request | fuel | peak memory | `--io` |
|---|---|---|---|
| `PUT /files`, 25 MB | 2,151,977,332 (86 a byte: the hash) | 2,424,832 | 75 MB (read twice, appended once; the rename none) |
| `GET /files/:id`, 25 MB | 303,752 (the host copies) | 2,424,832 | 50 MB (read, then written: twice its size) |

A 32 MB `PUT` (`max_put`) needs about 2.9 G, so server.grants gives each request 3 G; the 25 MB `PUT` took 0.08 s here (curl's total), far inside `--timeout`'s 5 s. `--io`'s default 100 MB holds it (96 MB) and its download (64 MB).

Fuel per request (the audit log's `fuel_used`), signed cookies (before LIB48) and server-side sessions, both at kiolang 21fbaae:

| Request | signed cookie | session | change |
|---|---|---|---|
| login | 227 K | 251 K | +24 K (`create`, the cookie gate) |
| login over a live session | | 344 K | (`load`, `destroy`, `create`) |
| list (7 entries) | 309 K | 358 K | +49 K (the gate's bucket read, `load`) |
| download | 206 K | 255 K | +49 K |
| delete | 194 K | 243 K | +49 K |
| upload of 6 B | 272 K | 321 K | +49 K |
| logout | 178 K | 247 K | +69 K (gate, `load`, `destroy`) |
| 401, no cookie | 157 K | 165 K | +8 K |
| 401, forged cookie (a 22-character id) | 153 K | 210 K | +57 K (gate, a store `get`, the refused bucket) |

The gate (a look at the address's refused bucket before the store is read) is about 17 K of each request with a cookie, `load` about 32 K. A `load` that touches the record (a request a minute or more after the session's last write) adds about 9 K more (libs/session Cost). Under 0.7% of a request's 10 M default; the upload costs below are the signed-cookie ones, about 49 K under the session's.

Before LIB48 (kiolang 6ad9930, P22's sha256): login 227 K, list (7 entries) 310 K, download 205 K (6 B or 256 KB alike), delete 194 K, a 401 without a session 156 K (156 K with a forged cookie); an upload of 6 B 270 K, 64 KB 5.9 M, 256 KB 22.8 M, two of 160 KB (`max_total`, 320 KB) 28.6 M, 256 KB and 64 KB alike. `init` 667 K once. An upload is almost all `Bytes.sha256`, about 82 fuel a byte since kiolang P22 (was 130: 256 KB 35.3 M, two of 160 KB 44.1 M at kio 0.1.20), so `--listen`'s default 10 M a request holds about 110 KB: server.grants raised `--fuel` to 35 M, `max_total`'s 28.6 M and about 20% over (kiolang libs/FRICTION.md, LIB45 rows), until `PUT /files` took it to 3 G.
