# shortlinks

A link shortener built from kiolang's libraries (LIB41), written from kio's public docs and libs/ only: no Python, no wrapper. URLs are checked and normalized with libs/url, bodies with libs/jsonschema, slugs drawn through libs/encoding; links and hit counts live in SQLite under libs/sqlmigrate; deletes need an admin's token (libs/jwt over an `Hmac` grant); the API is rate limited per client (libs/ratelimit); every request is one access line (libs/log); settings come from TOML (libs/config) read once in `init`.

```
conf/shortlinks.toml, conf/link.schema.json ──> init (once) ──┐
                                                             v
client ── POST /api/links ──────────> server.kio ──> links table (shortlinks.db)
       <─ 301 GET /:slug (hits + 1) ─   (--listen)     <── migrate.kio (at deploy: the only CREATE)
       ── DELETE + Bearer <admin> ──>   key: verify only <── token.kio (signs; run by the operator)
```

| Program | Libraries | What it does |
|---|---|---|
| [migrate.kio](migrate.kio) | sqlmigrate | applies [shortlinks.kio](shortlinks.kio)'s migrations |
| [server.kio](server.kio) | router, url, jsonschema, encoding, jwt, ratelimit, log, config, sqlmigrate | the redirects and the API ([site.kio](site.kio)) |
| [token.kio](token.kio) | jwt, config | mints a bearer token: `role` admin (may delete) or client (its own rate limit) |

## Routes

| Route | Answer |
|---|---|
| `POST /api/links` `{"url", "slug"?}` | 201 with `{slug, short, url, hits, created, created_by, last_hit}` and `location`; 400 for a body [link.schema.json](conf/link.schema.json) refuses or a URL the rules below refuse; 409 for a taken slug |
| `GET /:slug` | 301 to the URL with `cache-control: no-store` (so each visit is asked for and counted); 404 |
| `GET /api/links/:slug` | the link's object, its `hits` and `last_hit` |
| `DELETE /api/links/:slug` | 204 with an admin's token; 401 without one, 403 with a client's, 404 |
| anything else | 404, 405 with `allow`, 413 over 4 KB, 429 with `retry-after`, 503 before migrate.kio |

## Rules

- **URLs** (`shortlinks::link_url`: `url::parse_http`, then `url::normalize`): an absolute `http` or `https` URL with a host. Refused, with why and the byte: any other scheme (`javascript:`, `data:`, `ftp:`, in any case), no host (`http:path`, `http:///x`), user info (`https://bank.example@evil.example/` hides where it goes), what `url::parse` refuses (text with no scheme, a space, non-ASCII: write IDNs as `xn--`), and a link to the shortener's own origin (a loop). Stored normalized (RFC 3986 section 6.2.2): scheme and host lowercase, `%xx` uppercased and unreserved ones decoded, dot segments removed, the scheme's default port dropped, an empty path `/`. Storing a stored URL again changes nothing (a property).
- **Slugs**: 3-64 of `A-Z a-z 0-9 - _`, not `api`. A generated one is `slug_bytes` (6) random bytes as unpadded base64url, 8 characters, whose alphabet is a slug's; a collision draws again, three times at most. The grant is `--rng rng` (the OS): a seeded `Rng` makes every slug predictable.
- **Tokens**: HS256, verified by `jwt::verify` with `iss` and `aud` from the settings and `exp` required; a token that fails is a 401 naming why (body and `www-authenticate`'s `error_description`, `router::unauthorized_because`), never read as anonymous. `role: admin` may delete: the delete route is `router::protected`, and `router::dispatch_checked` refuses it (401 or 403) before its handler runs. Its guard is a closure over the caller verified first, not `dispatch_as` with the key and clock as board's form-token check is: every route needs the caller anyway (the rate-limit bucket, the access line's client), so verifying it again in the guard would only repeat the work. The server's grant is `--hmac key=env:SHORTLINKS_KEY:verify`, so it cannot mint a token; token.kio holds `sign` and is run by whoever administers the server.
- **Limits**: the API (create, stats, delete) per token `sub` (60, then 10/s) and one per client address for callers without a token (10, then 1/s), `ratelimit::peer_key(req.peer())` (an IPv6 client by its /64; kiolang H64 closed libs/FRICTION.md 107, 128 here), state in a `:memory:` `Kv`. Behind a proxy `req.peer()` is the proxy's, and every anonymous caller shares its bucket. Redirects are not limited.
- **Access lines**: `level=info msg=request request_id=.. client=app method=GET path=/api/links/x status=200`, warn for a 4xx, error for a 5xx; the path without its query; the client's `x-request-id` if it is a plain token, else a random one, on the response too.

## Authority

`kio check` of each program (the `dep` lines left out):

```
$ kio check server.kio --grants server.grants
init                    : conf read
main                    : req body header_names header_values method peer target, res send, db exec exec_rows query, hits get swap, clock now_ms, key verify, rng bytes, out write
jwt::verify             : key verify, clock now_ms
jwt::verify_at          : key verify
log::request_id         : rng bytes
log::request_id_of      : rng bytes
ratelimit::allow        : kv get swap, clock now_ms
router::request         : req body header_names header_values method target
router::send            : res send
shortlinks::find        : db query
shortlinks::hit         : db exec_rows
shortlinks::insert      : db exec
shortlinks::load        : conf read
shortlinks::load_schema : conf read
shortlinks::read_text   : conf read
shortlinks::ready       : db query
shortlinks::remove      : db exec
site::caller            : key verify, clock now_ms
site::create            : db exec, clock now_ms, rng bytes
site::delete            : db exec
site::generated         : db exec, rng bytes
site::go                : db exec_rows, clock now_ms
site::handle            : db exec exec_rows query, hits get swap, clock now_ms, key verify, rng bytes
site::limited           : hits get swap, clock now_ms
site::serve             : db exec exec_rows query, hits get swap, clock now_ms, rng bytes
site::startup           : conf read
site::stats             : db query
sqlmigrate::is_current  : db query

253 more use no capability, 104 are unreached (12 use a capability); --all lists every function
```

```
$ kio check token.kio --grants token.grants --value sub=ops --value role=admin
main                  : conf read, key sign, clock now_ms, sub get, role get
jwt::issue            : key sign, clock now_ms
jwt::sign             : key sign
shortlinks::load      : conf read
shortlinks::read_text : conf read
```

```
$ kio check migrate.kio
main                : db query transaction
sqlmigrate::migrate : db query transaction
...
```

Read together: the server reads `conf` only in `init`, at startup; it can `verify` with the key and never `sign` (the host refuses token.kio on a `:verify` grant, and test.sh checks that); it reaches no `Http` and no `Dir` per request; its writes are three statements, `shortlinks::insert` (`exec`), `hit` (`exec_rows`, the counted redirect) and `remove` (`exec`, reached only through `site::delete`, after the admin check); only migrate.kio holds `transaction` and creates tables. The `Rng` is drawn by `generated` (slugs) and `log::request_id`.

## Run

```
kio run migrate.kio --db db=shortlinks.db                     # at deploy; a rerun is "up to date"
SHORTLINKS_KEY=... kio run server.kio --grants server.grants   # http://127.0.0.1:8080/
SHORTLINKS_KEY=... kio run token.kio --grants token.grants --value sub=ops --value role=admin --json
```

[server.grants](server.grants): `--dir conf=conf:ro --db db=shortlinks.db --kv hits=:memory: --clock clock --hmac key=env:SHORTLINKS_KEY:verify --rng rng --log out=server.log --listen 127.0.0.1:8080`. token.kio prints the bare token (kiolang H62).

```
$ curl -s -X POST -H 'content-type: application/json' -d '{"url":"https://example.com/a/b?c=d"}' localhost:8080/api/links
{"slug":"CeQfWdXJ","short":"http://127.0.0.1:8080/CeQfWdXJ","url":"https://example.com/a/b?c=d","hits":0,"created":"2026-12-02T09:00:03.571Z","created_by":"-","last_hit":null}
```

## Tests

`kio test suite.kio --grants tests.grants`: 18 tests, 5 of them properties (100 cases each). Settings and their errors at line and column; URLs normalized and refused (each message), a link to itself; slugs; the API through `site::handle` over a fresh database with tokens signed by test.key: create, redirect and count, a chosen and a taken slug, each refused body (schema, scheme, user info, 413, 404, 405), admin-only delete (401, 403, 204, then 404), bad tokens (wrong audience, a changed signature, no `exp`, expired, `Basic`), rate limits per bucket (an anonymous one per address, an IPv6 client by its /64) and the refill, access lines, 503 before migrating. Properties: whatever `link_url` stores is http(s) with a host and no user info and stores as itself; URLs built from a scheme, host, port and path lose exactly the default port; any other scheme is refused; `valid_slug` agrees with link.schema.json's `pattern` (but for `api`) on any string; a generated slug is valid, needs no escaping and routes to the redirect.

`KIO=path/to/kio ./test.sh`: the checks, the tests, the authority lines and the two refusals (token.kio on `:verify`, the server on a `:ro` database), then the server under `--listen` on `[::]` (dual-stack, reached from `127.0.0.1` and `::1`): 503 before migrating, migrate and its rerun, create (normalized, generated and chosen slugs, 409), redirects with `location` and `no-store` counted, 404, a bad URL, `javascript:`, user info and a self link refused, a schema error, delete without a token (401), with a client's (403), a forged one (401) and an admin's (204, then 404); token.kio's token verified by Python's `hmac` (independently of kio) and a Python-signed token accepted; the anonymous bucket's 429 with `retry-after` for `127.0.0.1` while `::1` has its own and a token holder and redirects are not limited; access lines with the id and client and never the query; a restart that keeps the links and their counts. 45 checks.

## Size and cost

Code lines (no blanks or comments): shortlinks.kio 105, site.kio 129, the three mains 26, so **260** of app; tests.kio 265; the nine libraries loaded, 3,299 (config 665, sqlmigrate 152, url 379, encoding 179, jsonschema 1,187, router 280, jwt 94, ratelimit 154, log 209); test.sh 151 lines.

Fuel per request (the audit log's `fuel_used`, kio 0.1.20, of `--listen`'s 10M), with `init` keeping the schema's JSON (as shipped) and with it keeping the compiled `Schema` (kiolang P20 packed a pattern's states: link.schema.json's is 4.4 KB encoded, was 29 KB):

| request | JSON in `init` (shipped) | compiled `Schema` in `init` |
|---|---|---|
| redirect | 180 K | 254 K |
| 404 | 175 K | 249 K |
| stats (with a token: `verify` about 50 K) | 202 K (252 K) | 275 K (326 K) |
| delete, an admin's token | 235 K | 309 K |
| create, generated slug to chosen | 548 K to 574 K | 295 K to 322 K |
| a refused `javascript:` | 521 K | 268 K |
| `init` (TOML, the schema's `compile`), once | 1.1 M | 1.4 M |

Every request decodes `init`'s value, so the compiled `Schema` costs each one about 74 K and saves a create about 253 K (`validate` compiling the JSON, mostly the `pattern`'s NFA). A shortener serves far more redirects than creates, so it keeps the JSON; an app that validates on most requests would keep the compiled `Schema`. kiolang libs/FRICTION.md 168.
