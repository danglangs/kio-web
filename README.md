# kio-web

A small web framework written in [kio](https://github.com/danglangs/kiolang), a capability-typed language for code that AI agents write.

The kio host accepts connections and hands each request to a fresh sandbox as raw parts: a capability `Incoming` with the method, target, headers and body, and `Outgoing` to send the response. kio-web defines `Request`, `Response` and the helpers on top, as axum does over hyper. A handler can touch only what its signature names, and kio's report says what that is:

```rust
mod web;

fn main(req: Incoming, res: Outgoing, public: Dir) -> Result<(), WebErr> {
    let r = web::request(req);
    let out = match web::route(r, "GET", "/hello/:name") {
        Some(p) => web::json(200, "{\"hello\": " + web::json_str(p.get(":name").unwrap_or("")) + "}"),
        None => web::file(public, r.path),
    };
    web::send(res, out)
}
```

```
$ kio check app.kio | grep '^main'
main              : req body header_names header_values method target, res send, public read
```

**Status:** the library, its tests and the example apps run today under `kio run --listen`.

## Use

Write `mod web;` and list [web.kio](web.kio) in a `kio.deps` beside your app: a line `web  path/to/web.kio`, then `kio deps pin app.kio` adds its sha256, and kio refuses a web.kio that no longer matches (kio guide, Dependencies). Each example here ships one. Needs kio 0.1.8 or later (or kio built from main): api.kio and the examples use its `Json` and `SqlValue` built-ins.

| Function | Does |
|---|---|
| `request(req)`, `send(res, r)` | convert between the host's raw parts and `Request` / `Response` |
| `route(r, method, pattern)` | match `"/hello/:name"` or `"/static/*path"`; `Some(params)` keyed by `":name"` / `"*path"` |
| `get`, `post`, `put`, `delete`, `protected(route)`, `dispatch(routes, r)`, `dispatch_as(routes, r, authorized)`, `param(m, name)` | a route table; see Routing |
| `query(r)`, `decode(s)` | query parameters, form-decoded (`+` is a space, `a=b=c` is `a` = `"b=c"`, a bare `flag` is `""`); `None` when one is not UTF-8 (`%ff`): answer 400 |
| `header(r, name)`, `bearer(r)` | a header value (names are lowercase); the `authorization: Bearer` token |
| `unauthorized()` | a 401 with `www-authenticate: Bearer` |
| `text`, `json`, `html`, `respond`, `not_found`, `redirect(status, location)` | build responses |
| `html_escape(s)` | `s` safe in HTML text and quoted attributes (`& < > " '`) |
| `json_str(s)` | a JSON string literal (`Json::Str(s).to_json()`: quotes, backslashes and control bytes escaped) |
| `file(dir, name)` | serve a file from a granted `Dir`; a `..` segment is a 404 |
| `upgrade(msg)`, `ws_bearer(msg)` | a WebSocket's upgrade request as a `Request`; its `authorization: Bearer` token; see WebSockets |

## Routing

`dispatch` replaces a chain of `if let Some(p) = web::route(..)`. A table is a `List<web::Route<A>>` of the app's own action values; `dispatch` returns the first match as `Option<Matched<A>>`, with `m.action` and the path parameters (`web::param(m, "id")`).

```rust
enum Act { List, Show }

fn handle(r: web::Request, notes: Dir) -> web::Response {
    let routes = [web::get("/notes", Act::List), web::get("/notes/:id", Act::Show)];
    match web::dispatch(routes, r) {
        Some(m) => match m.action {
            Act::List => list(notes),
            Act::Show => show(notes, web::param(m, "id")),
        },
        None => web::not_found(),
    }
}
```

**Wildcard.** A last segment `*name` matches the rest of the path, slashes included: `web::get("/static/*path", Act::Static)` then `web::file(assets, web::param(m, "path"))`. `file` refuses `..` segments itself.

**HEAD.** A HEAD request matches GET routes, so handlers answer it as GET. The host sends the headers, with the content-length of the body the handler built, and no body.

**Auth.** `web::protected(web::post("/notes", Act::Make))` marks a route. `web::dispatch_as(routes, r, authorized)` returns `Ok(Some(m))`, `Ok(None)` for no route, or `Err(401 response)` when the first matching route is protected and `authorized` is false; the app computes `authorized` (for example from `web::bearer(r)` and a stored token). Plain `dispatch` never matches a protected route.

```rust
let m = match web::dispatch_as(routes(), r, authorized(r, auth)) {
    Ok(Some(m)) => m,
    Ok(None) => return web::not_found(),
    Err(res) => return res,
};
```

**Why the table holds an enum, not handlers.** kio's rule 1: a function value or closure cannot take, capture or return a capability, so `Route { handler: fn(Request) -> Response }` cannot hold a handler that needs the app's `Dir` or `Kv`. The table is pure data and `handle` calls the named function, passing only the capability it needs. The authority report stays exact: `list` shows `notes list read`, `show` shows `notes read`, and `routes`/`dispatch` show none. Handlers that need no capability could be function values, but one mixed style would split the table, so the examples use one enum.

## JSON

`Json` is built into kio (see kio's language.md): `Null`, `Bool(Bool)`, `Num(Int)`, `Float(Float)`, `Str(Str)`, `Arr(List<Json>)`, `Obj(Map<Str, Json>)`. No `mod json;` and no file to copy.

```rust
// The "name" field of a JSON body, or "anonymous".
fn name(body: Str) -> Str {
    match body.parse_json() {
        Ok(j) => j.get_str("name").unwrap_or("anonymous"),
        Err(_) => "anonymous",
    }
}
```

`s.parse_json()` gives `Result<Json, Str>`; `j.to_json()` gives compact text; `get`, `at`, `as_str`, `as_int`, `as_float`, `as_bool`, `as_list`, `as_map` return `Option`, and `j.get_str(k)` (likewise `get_int`, `get_float`, `get_bool`, `get_list`) is `j.get(k).and_then(|x| x.as_str())`. `Json::obj().with("id", Json::Num(7))` builds an object.

Migrating from json.kio (removed): delete `mod json;` and the copy of json.kio, then `json::parse(s)` is `s.parse_json()`, `json::encode(j)` is `j.to_json()`, `json::Json::X` is `Json::X`, `json::get(j, k)` is `j.get(k)`, and `json::as_str(x)` is `x.as_str()` (likewise the other accessors). Nesting limit is now 128 (was 64).

## API helpers

List [api.kio](api.kio) too and declare `mod web; mod api;`. It builds on web.kio and the built-in `Json`; an app that uses only web.kio does not need api.kio.

| Function | Does |
|---|---|
| `json(status, j)` | respond with `Json` `j` encoded as `application/json` |
| `error(status, msg)` | respond with `{"error": msg}` |
| `body(r)` | the request body as `Ok(Json)`, or `Err(response)`, a 400 carrying the parse message |
| `int_param(s, what)` | `s` as `Ok(Int)`, or a 400 saying `what` must be an integer |
| `first(xs)`, `flatten(opts)` | the first element; the present values of a `List<Option<T>>` |
| `page(xs, r)` | `Ok(Page<T> { items, total, offset, limit })` from the query's `offset` (default 0) and `limit` (default 50, at most 500), or a 400 for a negative or non-integer value, a limit over 500, or a query that is not UTF-8 |
| `str_fields(r, keys)` | the body's string fields in order as `Ok(List<Str>)`, or a 400 naming the bad JSON or missing field |

```rust
fn create(r: web::Request) -> web::Response {
    let j = match api::body(r) { Ok(j) => j, Err(e) => return e };
    match j.get_str("title") {
        Some(t) => api::json(201, Json::Str(t)),
        None => api::error(400, "missing string field \"title\""),
    }
}
```

Four full apps are built this way: [examples/notes](examples/notes) stores notes as files in a `Dir` (list, create, write, remove), [examples/kvnotes](examples/kvnotes) is the same API over a `Kv` with a `swap`-based id counter, [examples/sqlnotes](examples/sqlnotes) the same API over a SQLite `Db` (one table, `RETURNING`, `LIMIT ? OFFSET ?`), and [examples/links](examples/links) is a link shortener: bearer-token auth, redirects that count hits, links that expire (a `Clock`), random slugs (an `Rng`), a `Log` of creates and deletes, a webhook POSTed after each create (an `Http` grant, after the response is sent), an HTML page, static files, and a `Kv` file that survives restarts.

The links app lists with two `scan`s (records and hit counts, a page at a time) and counts a hit with one `add`. It stores only the SHA-256 hex of the bearer token and compares a presented token's hash with `ct_eq`.

## WebSockets

A WebSocket server's `main` takes `msg: WsMessage, conn: WsSend` (kio runs it once per event: open, each message, close). Every event of a connection sees the same upgrade request, so `web::upgrade(msg)` routes it with `route` or `dispatch`, and `web::ws_bearer(msg)` reads its token (`web::bearer(r)` is the HTTP one):

```rust
fn main(msg: WsMessage, conn: WsSend, auth: Kv, counts: Kv) -> Result<(), WsErr> {
    if msg.kind() == "close" { return forget(msg, counts); }
    if !authorized(msg, auth) { return conn.close(4401); }
    match web::dispatch(routes(), web::upgrade(msg)) {
        Some(m) => match m.action { Act::Echo => echo(msg, conn), Act::Count => count(msg, conn, counts) },
        None => conn.close(4404),
    }
}
```

The upgrade is answered before `main` runs, so a refused client is closed (here 4401) on its `open` event; its later messages are refused the same way. [examples/ws](examples/ws) is the full app: `/echo` and a per-connection `/count`, for clients whose token matches one stored in a `Kv` by a separate program.

## HTTP client

List [http.kio](http.kio) in `kio.deps` and declare `mod http;` to call an API from a program or a handler; it needs no web.kio. The operator grants the host with `--http api=api.example` (GET only) and the other methods with `--http-methods api=POST,PUT,DELETE`; the program can reach nothing else, and kio's audit log records each call's method, path, status and header names, never a header value.

| Function | Does |
|---|---|
| `json_request(api, method, path, body)` | send `body` as JSON (`Json::Null` sends none) and parse the response: `Ok(Json)` for a 2xx (an empty body is `Json::Null`), or `Err(Str)` naming the status with the start of the body, the failure (`"denied: .."`, `"unreachable: .."`, `"timeout"`) or the parse error |
| `json_req(method, path, body, timeout_ms)`, `json_response(r)` | the same for `api.send_all`: build each request, read each result |
| `header(r, name)` | a response header's value, the name in any case |
| `describe(e)` | an `HttpErr` as text |

```rust
mod http;

fn main(api: Http) -> Result<Str, Str> {
    let made = http::json_request(api, "POST", "/notes", Json::obj().with("title", Json::Str("from kio")))?;
    let id = made.get_int("id").ok_or("no id in the response")?;
    // Two reads at once; the results come back in list order.
    let both = api.send_all([http::json_req("GET", "/notes/" + id.to_str(), Json::Null, 2000), http::json_req("GET", "/notes", Json::Null, 2000)]);
    let one = http::json_response(both[0])?;
    Ok(one.get_str("title").unwrap_or(""))
}
```

```
$ kio run fetch.kio --http api=http://127.0.0.1:8080 --http-methods api=POST
```

## Test

```
KIO=../kiolang/target/release/kio ./test.sh
```

[examples/flow](examples/flow) routes with kiolang's `libs/router`, keeps its jobs in `libs/jobqueue` and migrates its schema with `libs/sqlmigrate`, all vendored in [vendor/](vendor) and pinned in its `kio.deps`; it needs kio 0.1.13 or later.

[examples/monitor](examples/monitor) is an uptime monitor built from twelve kiolang libraries (config, cron, httpjson, retry, sqlmigrate, jobqueue, jwt, template, markdown, router, ratelimit, log), all vendored: a checker on cron schedules, signed webhook alerts through a queue, and a read-only status page and JSON API, each a program with its own authority report; callers without an API key are rate limited per address. It needs kio 0.1.31 or later (function values over capabilities in the vendored retry, httpjson and router). The checker probes every due target at once, in rounds (kiolang LIB73).

[examples/etl](examples/etl) is a nightly CSV import built from eight kiolang libraries (csv, jsonschema, datetime, sqlmigrate, diff, template, config, log), all vendored: rows validated against a JSON Schema with dates normalised, each table replaced in one transaction or the source refused, and a report of what changed since the last night; a fixed `--clock` replays a night byte for byte. It needs kio 0.1.15 (kiolang 65dcd5a) or later.

[examples/agent-tools](examples/agent-tools) is five tools an AI agent calls over MCP, each a kio program on one vendored library (csv, jsonschema, markdown, diff, cron) with its own grants: a CSV query on a read-only dataset, JSON Schema validation, safe Markdown rendering, a file diff and cron's next runs. `kio mcp --tools tools.json` serves them: each call runs with the grants file the operator gave the tool, and each tool shows its authority to the agent. It needs a kio with `kio mcp --tools` (kiolang H59).

[examples/shortlinks](examples/shortlinks) is a link shortener built from nine kiolang libraries (url, jsonschema, encoding, jwt, ratelimit, log, router, sqlmigrate, config), all vendored: URLs normalized and refused by libs/url (http and https only, no user info), 301 redirects that count hits in SQLite, a JSON API whose deletes need an admin's token, and rate limits per token holder and per address. The server holds the key with `:verify` only; token.kio mints the tokens. It needs kio 0.1.21 or later (`req.peer()`).

[examples/filedrop](examples/filedrop) is a file-drop service built from eleven kiolang libraries (session, multipart, jwt, ratelimit, log, router, sqlmigrate, config, and cookie, url and datetime under them), all vendored. A login token, checked with a verify-only key, is traded for a server-side session in a `Kv` grant: the `__Host-session` cookie carries only a random id, and logout deletes the session, so a copied cookie stops working. Uploads are `multipart/form-data` up to 1 MB, or one file up to 32 MB as a `PUT /files` body read in 1 MB pieces, stored under their SHA-256 and never under the client's name, and served as sandboxed attachments with RFC 6266 names, sent in 1 MB pieces: a 25 MB file goes up and comes back under `--memory 8`. Each owner sees only their own files and is rate limited, as is each address without a session. It needs kio 0.1.31 or later: spooled request bodies (`body_range`, H74), responses in pieces (`begin`/`write`/`end`, H75) and `Dir.rename` (H86), with which an upload lands whole under its hash; its `--fuel` is 3 G a request, a 32 MB `PUT`'s hash.

[examples/board](examples/board) is a message board served as HTML, built from fourteen kiolang libraries (csrf, session, jwt, template, markdown, form, feed, url, router, ratelimit, log, sqlmigrate, config, and cookie and datetime under session), all vendored, with no JavaScript. Every form post must come from the site's origin and carry a token bound to the session (libs/csrf; the login form's to a short-lived cookie, so nothing is stored before login); posts are Markdown rendered once when posted, raw HTML shown as text, and every page is served under a CSP that allows no script. A login token, checked with a verify-only key, starts a new session. It needs kio 0.1.31 or later: its form-token check is the router's guard, over a capability struct (`C: Cap`, L57).
[examples/search](examples/search) is full-text search over a folder of Markdown, built from five kiolang libraries (router, template, log, sqlmigrate, and url under router), all vendored. index.kio splits each file into sections by heading and stores terms and counts in SQLite, reindexing only files whose SHA-256 changed; site.kio, holding the index read-only, answers the 10 best sections by BM25 with the terms marked in a snippet, as a page or as JSON. test.sh indexes 48 of kio's own docs.

[examples/sitegen](examples/sitegen) builds kio's website from its Markdown with two kiolang libraries (markdown, template), as kiolang's site/build.py does: heading anchors as GitHub makes them, links to the pages rewritten and to any other repo file sent to GitHub, the layout from site/template.html; then every relative link and `#anchor` checked, and a broken one fails the run with nothing written. The repo is granted read-only; `out` is its only write. test.sh compares its output with build.py's.

[examples/logstats](examples/logstats) reports on access logs larger than memory with one kiolang library (template): every `*.log` read in 1 MB pieces with `read_range`, NDJSON or the common log format per file, and per route the requests, error rates, exact p50/p95/p99 and bytes, per hour counts, the slowest requests and the bad lines. The logs are granted read-only; 200 MB runs in 4.2 MB of memory. test.sh checks its report against a Python reference on generated logs.

[examples/unzip](examples/unzip) extracts zip archives with no library: the central directory and DEFLATE (stored, fixed and dynamic Huffman blocks) written in kio, CRC-32 by the built-in `Bytes.crc32`. Every entry is checked before anything is written (zip-slip names, encryption, methods, a declared size over 64 MB), and each entry is decoded and its CRC checked before it is written. The archive is granted read-only; `out` is written only. test.sh compares its trees with Python's zipfile and refuses 16 malformed zips.

## License

MIT or Apache-2.0, as kiolang.

