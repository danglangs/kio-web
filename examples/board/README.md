# board

A small message board built from kiolang's libraries (LIB51), written from kio's public docs and libs/ only: HTML pages, not JSON, and no Python or JavaScript. Pages come from libs/template, each inside one layout (`render_in`); a post's Markdown is rendered once, when it is posted, by libs/markdown (raw HTML shown as text, only http, https and mailto linked); forms are `application/x-www-form-urlencoded`, parsed once by libs/router (`form`), validated by libs/form (a refused post shows the form again with each field's message) and guarded by `router::protected` (every POST but /login: `dispatch_as` refuses one before its handler runs unless `site::post_guard` passes: the site's `Origin` or `Referer`, a live session, and libs/csrf's token bound to the session in a hidden field; its capabilities, the form-token key and the clock, are a `Csrf` struct the router hands back to the guard, `caps via authorize`); libs/router's own errors (404, 405, 400, 413, 415) become the board's error page (`errors_with`); a login token (libs/jwt, checked with a verify-only key) turns the session (libs/session, in a `Kv` grant) into a user's; each client address and each poster is rate limited (libs/ratelimit); every request is one access line (libs/log); threads and posts live in SQLite under libs/sqlmigrate; settings come from TOML (libs/config) read once in `init` with the templates.

```
conf/ (board.toml, *.html, style.css) ──> init (once): settings, parsed templates
                                            v
browser ── GET /login ──────────────> server.kio      nothing stored: a nonce in a __Host-csrf cookie
        <── form + csrf token ───────   (--listen)        (the form's token is bound to the nonce)
        ── POST /login (token.kio's) ─>   Origin, csrf ──> sessions.kv: a new session holding the user
        ── POST /t, /t/:id ──────────>   Origin, csrf ──> threads, posts (board.db) <── migrate.kio
        <── 303, then GET /t/:id ─────   posts' HTML as rendered when posted
```

| Program | Libraries | What it does |
|---|---|---|
| [migrate.kio](migrate.kio) | sqlmigrate | applies [board.kio](board.kio)'s migrations |
| [server.kio](server.kio) | router, url, csrf, session, jwt, template, markdown, form, ratelimit, log, config, sqlmigrate (and cookie, datetime under session; jsonschema under form) | the board ([site.kio](site.kio)) |
| [token.kio](token.kio) | jwt, config (and form, url, jsonschema under board.kio) | mints a login token for `sub`, valid 10 minutes |

## Routes

| Route | Answer |
|---|---|
| `GET /` (`?page=`) | the threads, most recently active first, 30 a page; a new-thread form when logged in |
| `GET /t/:id` (`?page=`) | the thread's posts, oldest first, 20 a page; a reply form when logged in |
| `GET /login` | the login form, its token bound to a nonce in a `__Host-csrf` cookie (`set-cookie`; libs/csrf `pre_token`); no session is stored |
| `POST /login` (`login_token`) | 303 to `/` with a new session holding the user (a session the browser had is destroyed first); 401 naming why the token was refused |
| `POST /t` (`title`, `body`, `idem`) | 303 to the new thread (the same 303 when this form's key was already posted); refused, 400 and the threads page with the form as typed and each field's message; no or a malformed key, 400 |
| `POST /t/:id` (`body`, `idem`) | 303 to the reply (`/t/1?page=2#p7`; the same 303 when this form's key was already posted); refused, 400 and the thread's last page, as `POST /t` |
| `POST /logout` | 303 to `/`, the session deleted and the cookie cleared |
| `GET /p/:id/edit` | the post's author: a form holding its Markdown; 403 for anyone else, or once a moderator hid it; 404 once deleted |
| `POST /p/:id/edit` (`body`) | its author: rendered again, marked edited; 303 to the post (`/t/1?page=1#p2`); refused as `POST /t/:id`, on the edit page |
| `POST /p/:id/delete` | its author: its text cleared, its place kept ("Deleted by its author."); 303 to it |
| `POST /p/:id/hide`, `/unhide` | a moderator (`auth.moderators`): hidden, its HTML sent to moderators only (marked "hidden by NAME"), or shown again; 303 to it |
| `GET /style.css` | the style sheet, cacheable |
| `GET /feed.xml` | the 20 most recently active threads as an Atom feed (libs/feed), for anyone: each entry's title, link and a line (`Started by ann, 3 posts`); links and ids from `site.origins`' first origin, else the request's own `Host` at `site.scheme`; a document libs/feed refuses (never, for what the board stores) is a 500 |
| anything else | an HTML page: 400 (a form body that does not decode), 401, 403 (each CSRF refusal, its own message), 404, 409 (a post changed by another request between the check and the write), 405 with `allow`, 413 over 32 KB, 415 not a urlencoded form, 429 with `retry-after` (`retry-after: 1` when the rate-limit store is too contended to decide), 503 before migrate.kio or when a store fails |

## Rules

- **Form posts.** Every `POST` (login and logout included) must come from an origin in `site.origins` (`csrf::same_origin`: the `Origin` header, else the `Referer`'s; neither is a 403), or, with `site.origins` left out, from the request's own `Host` at `site.scheme` (`csrf::same_origin_host`; `http` by default; safe where the `Host` is the site's name: a loopback `--listen` takes only `localhost` names and `--host`'s), carry a live session's cookie, and send that session's `csrf_token`, issued within `session.csrf_max_age_s` (an hour); `POST /login` instead sends the login form's token with the `__Host-csrf` cookie it was issued with (`csrf::check_pre`), and needs no session. The token is `<issued ms>.<HMAC-SHA256 of the issue time and session id>` under the `csrf` key, compared in the host in constant time. So a page on another site posting with the user's cookie is refused by its `Origin`, and, where a privacy proxy strips both headers, it is refused for having neither; a token from the attacker's own session is `Mismatch`. Nothing changes on a `GET`: `site::login_form`'s authority line has no `sessions`.
- **Sessions and login.** libs/session in the `sessions` `Kv` (a file, so sessions outlive a restart). The `__Host-session` cookie (`Secure; HttpOnly; SameSite=Lax`, no `Max-Age`) is a random 128-bit id; the store key is its SHA-256, so the audit log never holds one. A login creates a new session, its id never seen before login (so an id an attacker planted is worthless), and destroys one the browser already had. Login CSRF (a forged post logging the victim in as the attacker) is refused by `Origin` and by the login form's token: it is bound to a nonce in a `__Host-csrf` cookie (`Secure; HttpOnly; SameSite=Strict; Max-Age=3600`), which only this origin can set and a cross-site post does not carry, so an attacker's own form token fails in the victim's browser. The login token is HS256, checked by `jwt::verify` with the settings' `iss` and `aud` and `exp` required; the server's `login` grant is `:verify`, so it cannot mint one. Sessions end 30 minutes idle or 12 hours after they began, and at logout. libs/session deletes an expired record when its cookie comes back or a `session::sweep` passes it, and a `Kv` file has one writer process (a second `kio run` on it is refused), so no job beside the server can remove abandoned ones: each login has `session::sweep` remove the expired (and unreadable) among 16 records from a random point of the store (`site::sweep`, `sessions scan delete`; about 0.18 M fuel), so the store holds about the live sessions, not every login since it began. A cookie naming no live session shows pages anonymously and is cleared (on the login form, a second `set-cookie` beside the `__Host-csrf` one: `router::add_header`); a post with it is a 403. Cookies are read from every `Cookie` header (`router::cookies`), so a proxy forwarding HTTP/2 cookie crumbs unjoined does not hide the session's or the form's.
- **Rendering.** Templates escape every value (`&<>"'`); a thread's title is text, never Markdown. A post is stored as written and as the HTML libs/markdown renders, once, when it is posted; pages insert that HTML unescaped (`{{{html}}}`), so libs/markdown is the one renderer of user markup. No page has a script: `content-security-policy: default-src 'none'; style-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'`, with `x-content-type-options: nosniff`, `x-frame-options: DENY`, `referrer-policy: same-origin` and `cache-control: no-store` on every response.
- **Posts.** The new-thread and reply forms are libs/form declarations (`board::thread_form`, `reply_form`): a title is 1 to 120 characters, one line without control characters; a post 1 to 4,000 characters of Markdown, CR LF read as LF, no control character but LF and tab, and at most 4,000 bytes (the renderer's cost is per byte; checked once the rest passes). A refused post is a 400 showing the same page again: the form as typed (escaped), each field's message beside it, a new token. A thread and its first post are one `transaction_rows`, a reply and the thread's count and time another.
- **Resubmitting** (migration 3: `posts.idem`, nullable, with a unique index; existing posts keep `NULL`). Each page that shows the new-thread or reply form has its own key (libs/form `idem_key`, a hidden `idem` field); the post is saved with it in the same transaction. A request killed after its transaction committed but before its answer leaves the post saved, and the browser posts the same form again: the unique index refuses the second insert (a `Constraint` error, nothing written), `board::saved` finds the first post by the key, and the answer is the 303 the first would have been. A second, deliberate post is from a new page, with a new key. A refused post (400) shows its form with the key it came with, so the corrected post is still one post.
- **Edits, deletions and hiding** (migration 2, which adds `edited_ms`, `deleted_ms` and `hidden_by` to `posts`, existing posts kept as they were). Only a post's author edits or deletes it, only while it is not deleted and (for an edit) not hidden; only a user named in `auth.moderators` hides or shows one. Each is a form post under the same guard as a reply, and an edit counts against the poster's limit (it renders Markdown). Each write is one `UPDATE` whose `WHERE` repeats the check (author, not deleted, not hidden), so a request that lost a race changes nothing and is a 409. A deleted post's text is cleared from the database. A hidden post's HTML never reaches a page anyone but a moderator loads, its author's included. Who may do what is the app's own check, not a grant: `kio check` shows the three writes (`board::edit`, `delete`, `hide`, each `db exec`), not who reaches them.
- **Limits.** Each client address (`ratelimit::peer_key(req.peer())`; an IPv6 client by its /64): 60, then 10 a second, every route. Each user's posts: 5, then one every 10 seconds. State in a `:memory:` `Kv`. Only a login stores a session (`GET /login` stores nothing), so the store grows with logins, not visitors. Behind a proxy `req.peer()` is the proxy's address.
- **Access lines**: `level=info msg=request request_id=.. client=alice method=GET path=/t/1 status=200`, warn for a 4xx, error for a 5xx; the path without its query.

## Authority

`kio check` of each program (the `dep` lines left out):

```
$ kio check server.kio --grants server.grants
init                       : conf read
main                       : req body header_names header_values method peer target, res send, db exec query transaction_rows, sessions delete get scan swap, hits get swap, clock now_ms, login verify, csrf sign verify, rng bytes, out write
board::delete              : db exec
board::edit                : db exec
board::find                : db query
board::hide                : db exec
board::load                : conf read
board::not_ready           : db query
board::post                : db query
board::posts               : db query
board::ready               : db query
board::reply               : db transaction_rows
board::saved               : db query
board::start               : db transaction_rows
board::thread_count        : db query
board::threads             : db query
csrf::check                : key verify
csrf::check_pre            : key verify
csrf::pre_token            : key sign, rng bytes
csrf::token                : key sign
form::idem_key             : rng bytes
jwt::verify                : key verify, clock now_ms
jwt::verify_at             : key verify
log::request_id            : rng bytes
log::request_id_of         : rng bytes
ratelimit::allow           : kv get swap, clock now_ms
ratelimit::allow_or_refuse : kv get swap, clock now_ms
router::dispatch_as        : caps via authorize
router::request            : req body header_names header_values method target
router::send               : res send
session::create            : kv swap, clock now_ms, rng bytes
session::destroy           : kv delete
session::load              : kv delete get swap, clock now_ms
session::put_new           : kv swap, clock now_ms, rng bytes
session::sweep             : kv delete scan, clock now_ms
site::again                : db query
site::blank                : rng bytes
site::changeable           : db query
site::delete               : db exec query, clock now_ms
site::edit                 : db exec query, clock now_ms, key sign
site::edit_form            : db query
site::edit_page            : db query
site::editable             : db query
site::feed                 : db query
site::handle               : env.db exec query transaction_rows, env.sessions delete get scan swap, env.hits get swap, env.clock now_ms, env.login verify, env.csrf sign verify, env.rng bytes
site::index                : db query
site::login                : sessions delete scan swap, clock now_ms, rng bytes, key verify
site::login_form           : clock now_ms, rng bytes, key sign
site::login_guard          : key verify, clock now_ms
site::logout               : sessions delete
site::matched              : c.key verify, c.clock now_ms
site::moderate             : db exec query
site::page_file            : conf read
site::per_address          : hits get swap, clock now_ms
site::per_poster           : hits get swap, clock now_ms
site::post_guard           : c.key verify, c.clock now_ms
site::reader               : key sign, clock now_ms
site::reply                : db query transaction_rows, clock now_ms, key sign
site::serve                : env.db exec query transaction_rows, env.sessions delete scan swap, env.hits get swap, env.clock now_ms, env.login verify, env.csrf sign verify, env.rng bytes
site::spend                : hits get swap, clock now_ms
site::start                : db query transaction_rows, clock now_ms, key sign
site::startup              : conf read
site::sweep                : kv delete scan, clock now_ms, rng bytes
site::thread               : db query
site::viewer               : key sign, clock now_ms
sqlmigrate::applied        : db query
sqlmigrate::compat         : db query
sqlmigrate::ready          : db query

408 more use no capability, 196 are unreached (19 use a capability); --all lists every function
```

```
$ kio check token.kio --grants token.grants --value sub=alice
main        : conf read, login sign, clock now_ms, sub get
board::load : conf read
jwt::issue  : key sign, clock now_ms
jwt::sign   : key sign
```

```
$ kio check migrate.kio
main                : db query transaction
sqlmigrate::migrate : db query transaction
...
```

Read together: the server reads `conf` only in `init`. Its SQL writes are five calls: `board::start` and `board::reply`, each one `transaction_rows`, reached only through `site::start` and `site::reply`, and `board::edit`, `board::delete` and `board::hide`, each one `exec`, reached only through `site::edit`, `site::delete` and `site::moderate`; `site::serve` calls all five, reached only through a route `site::matched` let through; it holds no `exec` and creates no table (migrate.kio does). `site::post_guard`, the check every POST but /login passes (the router's guard, so a new protected route gets it without a call of its own), holds `c.key verify` and `c.clock now_ms` and nothing else, as does `site::matched`, which hands it the `Csrf` struct; `router::dispatch_as` holds only `caps via authorize`; form tokens are issued (`csrf sign`) by `site::viewer`, for pages, and `site::login_form`. The `login` key only verifies (`site::login`); token.kio signs, and the host refuses it on a `:verify` grant (test.sh checks that, and that the server is refused a `:verify` `csrf` grant, since it issues form tokens). Sessions are created (`sessions swap`, an `rng` draw) by `site::login`, deleted by `site::logout`, `site::login` (a user's session replaced, and `site::sweep`'s expired ones, the only `scan`) and a load that finds one expired. `site::per_address` and `site::per_poster` are the only writers of `hits`. Requests hold no `Dir` (`conf` is `init`'s alone) and no `Http`.

## Run

```
kio run migrate.kio --db db=board.db                                     # at deploy; a rerun is "up to date"
BOARD_LOGIN_KEY=... BOARD_CSRF_KEY=... kio run server.kio --grants server.grants         # http://127.0.0.1:8080/
BOARD_LOGIN_KEY=... kio run token.kio --grants token.grants --value sub=alice              # a token to paste at /login
```

[server.grants](server.grants): `--dir conf=conf:ro --db db=board.db --kv sessions=sessions.kv --kv hits=:memory: --clock clock --hmac login=env:BOARD_LOGIN_KEY:verify --hmac csrf=env:BOARD_CSRF_KEY --rng rng --log out=server.log --listen 127.0.0.1:8080 --fuel 34000000`. List the origin browsers use in `site.origins` (`conf/board.toml`); behind TLS that is `https://board.example`, with `--host board.example`. Or leave it out (test.sh does, on port 0) and set `site.scheme`: posts are then compared with the request's `Host`, which a proxy must pass on as the browser sent it. A browser keeps a `__Host-` cookie only from a secure origin (`localhost` and `127.0.0.1` count in current browsers).

## Tests

`kio test suite.kio --grants tests.grants`: 35 tests, 2 of them properties (100 cases each). Settings and their errors at line and column; the new-thread and reply forms (libs/form: every failing field, lengths in characters, a line break in a title, a post's byte cap); every page's security headers and no script or inline style; login through the form (`GET /login` storing nothing, its `__Host-csrf` cookie's attributes; refused without the cookie or with another visitor's, nothing stored; a new session after; the form's token not a session's; a login over a user's session making a new one, the page's logout form keeping the session's token); refused login tokens (none, a changed signature, the wrong audience, a form token); a thread and a reply, Markdown rendered, the title escaped, the index ordered by activity; a post holding a GFM table (aligned cells, emphasis and a `\|` in code, a short row padded, raw HTML in a cell escaped); a post's `<script>`, inline tag and comment escaped (board renders with `to_html`, never libs/markdown's trusted `raw_html`); pages of posts and threads; CSRF refusals (another `Origin`, a cross-site `Referer`, neither, `Origin: null`, no token, another session's token, no session) with nothing written, a same-site `Referer` taken; without `site.origins`, the request's `Host` deciding (another port, scheme or site refused); a form left open past the token's hour; logout (the copied cookie shown pages anonymously and cleared, its posts refused, the login form with it sending two `set-cookie`; logout itself needs the token); login and a page with each cookie in a second `Cookie` header; the login form's token cannot post (no session); a new protected route refused by the router's guard before its handler runs (no session, a session that ended, another origin; with a live session, no form token or a wrong one; matched with the session's token); bad forms shown again (400: the input escaped beside each field's message, a new token that posts the corrected form; a reply on the thread's last page), bad percent-encoding, a JSON body, a body over 32 KB); error pages (503 before migrating, 404, 405 with `allow`, 400, the message escaped); both rate limits; access lines; 13 XSS payloads (script, img, svg, `javascript:` in any case and with a tab, an HTML link, a closing `</div>` inside a code block) rendered inert. A post sent twice (a thread, a reply, a key already used: 303 to the first, one row, the thread's count right; the same text from a new page a new post) and a post without or with a malformed key (400, nothing saved; a refused form keeps its key). Migrations 2 and 3 over a version-1 database with posts (kept, none edited; the server 503 until it runs); an author's edit (the form with the Markdown escaped, a refused edit shown again, the new HTML and `edited` time) and deletion (its place kept, its text gone from the page and the database, then 404); another user's edit or deletion refused; a moderator's hide (anyone else refused; the HTML missing from the anonymous and the author's pages, the author's edit refused, shown and marked to the moderator) and unhide; a deleted post cannot be hidden; a database behind or ahead of the program (a 503 saying which); a full database (every test's is capped at 1 MB in tests.grants: a 503, nothing saved, counts matching); 40 abandoned sessions swept by 20 logins past the idle timeout (and an unreadable record), no live session removed. Properties: any post text, with `~`, `^` and `|` made a script tag, an image and a `javascript:` link, renders so that every `<` in the post's HTML begins a tag libs/markdown writes and no `javascript:` link, and any title shows as escaped text; any form token other than the session's own (whatever was sent, the good one with a character changed or one appended, none) is a 403 on each of the eight POST routes, and nothing is written.

`KIO=path/to/kio ./test.sh`: the checks, the tests, the authority lines and two refusals (token.kio on a `:verify` `login`, the server on a `:verify` `csrf`), then the server under `--listen` (on port 0, `site.origins` left out so the `Host` decides; the 503 before migrating, then migrate.kio while it runs): security headers; the login form's token checked by `openssl dgst -hmac` against the nonce in its `__Host-csrf` cookie (independently of kio), and the audit log showing no `sessions` write for `GET /login`, token.kio's token too; login refused without an `Origin`, from another origin, without a form token, without the cookie, with another visitor's cookie (no `sessions` write yet), with a login token signed by another key; then taken (303, a session written); the store's key in the audit log is openssl's SHA-256 of the id, and no id appears there; the session cookie read from a second `Cookie` header; a thread whose title and post are XSS payloads and a reply (an `<svg onload>`, a mixed-case `javascript:` link, a `</div><script>` in a code block): escaped text, no `<script`, `<img`, `<svg` or `javascript:` link, no tag with an event handler; the largest post (4,000 bytes of tabbed list items, the costliest Markdown found) within `--fuel`, a longer one 400; CSRF from another origin, a cross-site `Referer`, `Origin: null`, another port, no token, a token not this session's (a fresh `/login`'s), a token MAC'd by another key, a JSON body with the token in a header (415), each refused and nothing posted, and a same-site `Referer` taken; access lines with the id and user and never the query; logout refused without its token, then the session deleted, the copied cookie shown pages anonymously and cleared, the login form with it answered with two `set-cookie` (the form's `__Host-csrf` and the clearing one), and its post refused; an author's edit (303 to the post, the new HTML) and deletion, a moderator's hide (the post gone from an anonymous page, shown to the moderator), a non-moderator's hide and cross-origin edit and delete refused; the per-address limit's 429 with `retry-after`; a thread and a reply posted again with their key (the same 303, one thread, no second reply) and a post without a key refused. 101 checks.

## Load

`KIO=path/to/kio ./load.sh [N users] [M rounds] [K racers] [open|shipped]` (python3's standard library; the root test.sh runs `8 3 4`): a fresh database, the server under `--listen` with an audit log, N users logging in through the form and then, all at once, M rounds of the index, a reply to thread 1 and its page; then K sessions of one user racing to edit and delete one post. It fails on a reply answered 303 and missing, a thread count that does not match its rows, any 5xx but a documented 503 (the host's, when no worker frees up within 1 s, an empty body), or a raced post not deleted exactly once. `open` lifts the rate limits; `shipped` keeps conf/board.toml's, where every client is one address (127.0.0.1, as behind a proxy).

A1 (kiolang 371e0b0, Apple M3 Max, 16 cores; three runs each, ranges):

| Run | Requests | Wall | 429 | 503 | Lost | p50 / p95 / max ms, `POST /t/:id` | `GET /t/:id` |
|---|---|---|---|---|---|---|---|
| 16 x 25, open | 1,265 | 0.24 s | 1 | 0 | 0 | 3.3-3.4 / 4.7-4.9 / 5.4-7.1 | 2.7-2.8 / 3.9-4.1 / 5.1-5.4 |
| 64 x 10, open | 2,083-2,113 | 0.41 s | 8-15 | 0 | 0 | 13.0-13.3 / 16.0-16.8 / 19.2-22.0 | 11.8-12.1 / 14.9-15.2 / 17.6-18.9 |
| 128 x 5, open | 2,196-2,241 | 0.43-0.45 s | 8-14 | 0-1 | 0 | 23.8-25.4 / 28.0-28.8 / 31.8-34.9 | 22.4-24.2 / 27.0-27.9 / 30.1-32.3 |
| 16 x 10, shipped | 545 | 0.09 s | 488 | 0 | 0 | 2.7-2.8 / 4.7-4.8 / 5.8-6.2 | 2.3-2.4 / 3.8-4.1 / 4.7-6.0 |

Fuel per request (median, from the audit log's `fuel_used`, matched to the access line by `req N`): `GET /login` 0.58 M, `POST /login` 0.71 M (0.89 M with the sweep, A1 step 5), `GET /` 0.69 M, a one-line reply 0.67 M, `GET /t/:id` with 20 short posts 1.64 M, an edit 0.68 M, a delete 0.66 M, a 429 0.52-0.58 M. The open runs' 429s are libs/ratelimit's `Busy` (the one address's bucket changed under each of its 8 tries), which the board answers with `allow_or_refuse` as a 429 with `retry-after: 1`; before A1 they were 503s (14-25 of 2,100 at 64 clients). The raced post ended deleted once in every open run, the other racers 404 or 409 (an edit that lost to the delete between its check and its write).

## Failures

`KIO=path/to/kio python3 failures.py` (the root test.sh runs it; 20 checks, about 18 s) puts the server through each, on fresh files:

| Failure | What a user sees | After |
|---|---|---|
| The database at its `--db-mb` (1 MB: 125 replies of 4 KB) | a reply: 503 "the board's database is full; nothing was saved (its operator raises --db-mb)"; pages load | a deletion clears a post's text, and replies are taken again |
| Another process holds the database 4 s | pages load (WAL); a reply waits the host's 2 s, then 503 "the database is busy; nothing was saved", `retry-after: 5` | replies taken once it lets go |
| SIGKILL under 16 clients posting 3.6 KB replies | 16 connections cut | restarted on the same files: every reply answered 303 is there, thread counts match rows, `integrity_check` ok, sessions kept (a file `Kv`); a reply whose answer was cut may be saved too (1 of 16); every cut reply is posted again with its form's key, and none is there twice |
| migrate.kio stopped after migration 1 (`--calls 2`) | every page 503 "the database schema is behind this program's; run migrate.kio first" | the re-run applies 2; pages served at once (each request checks) |
| A newer version migrated the database while this one runs | every page 503 "the database has migrations this program does not know (a newer version ran migrate.kio); run that version" (a kio test; before A1 it said "run migrate.kio first") | |
| The session store full (`--kv-mb 1`: 8,300 logins) | a login: 503 "session store: store full"; pages and logged-in users go on | these are live sessions, so the store's size (`--kv-mb`) is the cap on users logged in at once; abandoned ones are swept at login (Rules) |

So a deploy has a window of 503s between migrate.kio and the new server (each version serves only its own schema): run migrate.kio, then restart, back to back.

## Size and cost

Code lines (no blanks or comments): board.kio 174, site.kio 417 (415 before LIB68), the three mains 24, so **615** of app (429 before A1), and 78 lines of templates; tests.kio 750; the fifteen libraries loaded, 5,307 (config 665, sqlmigrate 152, router 342, url 383, jwt 94, session 119, cookie 178, datetime 455, csrf 135, template 265, markdown 822, ratelimit 154, log 209, form 162, jsonschema 1,187); test.sh 224 lines.

Fuel per request (the audit log's `fuel_used`), at kiolang 476eca6 (the post rows; the others as at 94dc727; the 3.9 KB post is generated Markdown, about 1,200 fuel a byte):

| Request | Fuel |
|---|---|
| `GET /style.css` | 456 K |
| `GET /feed.xml`, 20 threads | about 1.4 M (estimated: libs/feed's 0.93 M for 20 entries plus the request's usual 0.45 M) |
| `GET /`, no threads, anonymous / logged in | 538 K / 605 K |
| `GET /`, 30 threads, anonymous / logged in | 1.36 M / 1.43 M |
| `GET /t/1`, 20 posts (19 of 862 bytes of prose, 1 of 3.9 KB of dense Markdown), anonymous / logged in | 1.30 M / 1.36 M |
| `GET /login`, nothing stored (LIB54, after P24) | 450 K |
| `POST /login`, a new session (LIB54, after P24) | 577 K |
| `POST /t`, 862 bytes of prose | 729 K |
| `POST /t/1`, a one-line reply | 574 K |
| `POST /t/1`, 3.9 KB of dense Markdown (headings, emphasis, code, links, lists) | 4.71 M |
| `POST /t/1`, a 4,000-byte list (`- a` 1,000 times) | 7.27 M |
| `POST /t/1`, 4,000 bytes of tabbed list items with lines after (`\t- _`, `\t*`, `_`, ``+ ` ``; the costliest found) | 25.50 M |
| 403 cross-origin / no token | 597 K / 613 K |
| 404 | 528 K |
| `POST /logout` | 624 K |

`init` 2.3 M once; its value (settings and five parsed templates) is 11.5 KB, which every request decodes: about 280 K of the 456 K a `/style.css` costs (173 K with empty templates). A post's cost is libs/markdown's, at most N = 8,000 fuel a byte of any input (its README, Cost; since P26): about 1,200 a byte of generated dense Markdown, 1,800 for a list of one-word items, and about 6,200 for the costliest shape it found, tabbed list items with lines after. So `--fuel` is N x max_body (8,000 x 4,000 = 32 M) plus the rest of the request (under 1 M), rounded up: 34 M in server.grants, against the default 10 M. The costliest post found takes 25.5 M, so the bound leaves a quarter. Rendering at post time keeps a thread page near 1.4 M whatever its posts hold (kiolang libs/FRICTION.md, LIB51 rows).
