# vendor

Libraries copied from kiolang's `libs/` (each file unchanged; its sha256 is pinned in the
`kio.deps` of every example that uses it). To update: copy the new file, review the diff,
then `kio deps repin .` at the top of the tree (every `kio.deps`, libraries before their users);
`kio deps repin . --check` exits 1 while a pin is stale; the root test.sh runs it first.

| File | From |
|---|---|
| router.kio | kiolang `libs/router/router.kio` (LIB2); re-copied at LIB40, where it declares `mod url;`; re-copied at LIB42 (`redirect`, `unauthorized_because`); examples/filedrop; re-copied at LIB52 (`form`, `html_error`, `error_message`, `errors_with`); re-copied at LIB56 (`cookies`: every `Cookie` header joined; `add_header` for repeated `set-cookie`); re-copied at LIB63 (kiolang 2c561a6: `protected`, `dispatch_as`, `around`; used by examples/board and examples/shortlinks); re-copied at LIB68 (kiolang 1e68429, LIB67: `dispatch_as` and `around` over any capability, `C: Cap`; examples/board's `Csrf`); examples/search |
| sqlmigrate.kio | kiolang `libs/sqlmigrate/sqlmigrate.kio` (LIB8), used by examples/flow since F1.4; examples/filedrop; examples/search |
| jobqueue.kio | kiolang `libs/jobqueue/jobqueue.kio` (LIB25), the queue under examples/flow; examples/monitor; re-copied at H84 (`limits_ok`, `MAX_MS`, `after_failure`'s proved contract; used by flow's `retry_at`) |
| config.kio | kiolang `libs/config/config.kio` (LIB29, LIB32), used by examples/monitor (LIB31) and examples/etl; examples/filedrop; re-copied at LIB46 (`doc_str_list`, `doc_str_list_opt`) |
| cron.kio | kiolang `libs/cron/cron.kio` (LIB22), used by examples/monitor; re-copied at L43, where it declares `mod datetime;` (datetime.kio, pinned in monitor's kio.deps `# datetime: declared by cron`) |
| httpjson.kio | kiolang `libs/httpjson/httpjson.kio`, used by examples/monitor; re-copied at LIB40, where it declares `mod url;`; re-copied at LIB73 (kiolang a120515, LIB72: `get_text_all`, monitor's probes in rounds) |
| url.kio | kiolang `libs/url/url.kio` (LIB40), declared by router and httpjson; pinned by flow, monitor and etl (`# url: declared by router`); used directly by examples/shortlinks (LIB41); re-copied at LIB42 (`normalize`, `parse_http`); re-copied at LIB52 (`form_parse`); examples/search |
| retry.kio | kiolang `libs/retry/retry.kio`, used by examples/monitor; re-copied at LIB73 (kiolang a120515, LIB72: `decide`, `failed` unchanged in behaviour) |
| jwt.kio | kiolang `libs/jwt/jwt.kio` (LIB28), used by examples/monitor and examples/shortlinks; examples/filedrop |
| template.kio | kiolang `libs/template/template.kio`, used by examples/monitor; examples/board; re-copied at LIB52 (`render_in`); examples/search; examples/sitegen; examples/logstats |
| markdown.kio | kiolang `libs/markdown/markdown.kio`, used by examples/monitor; examples/board; re-copied at P23 (worst case 4,306 -> 1,455 fuel a byte) and LIB53 (emphasis no longer crosses a link's bounds); re-copied at P25, LIB55 and P26 (kiolang 476eca6): fuel a byte tested to at most N = 8,000 for any input (costliest found, tabbed list items, about 6,200), nesting capped at 8 levels, lazy lines decided once for all levels; re-copied at LIB79 (`headings`, from the renderer's own block parse; `to_html` unchanged); examples/search; examples/sitegen; re-copied at LIB81 (GFM tables, as cmark-gfm renders them, at most 64 columns; N still 8,000 fuel a byte): sitegen renders the site's 35 tables, board posts may hold tables; re-copied at LIB82 (`to_html_with`: heading ids and trusted raw HTML, opt-in; `to_html` unchanged; `Heading.id`): sitegen drops its own slugs and raw-HTML splitting |
| ratelimit.kio | kiolang `libs/ratelimit/ratelimit.kio`, used by examples/monitor and examples/shortlinks; examples/filedrop; re-copied at H64 (`peer_key`, kiolang 6ad9930); re-copied at LIB62 (`allow_or_refuse`, `refuse_busy`; used by examples/board) |
| log.kio | kiolang `libs/log/log.kio`, used by examples/monitor, examples/etl and examples/shortlinks; examples/filedrop; examples/search |
| csv.kio | kiolang `libs/csv/csv.kio`, used by examples/etl (LIB33) |
| jsonschema.kio | kiolang `libs/jsonschema/jsonschema.kio`, used by examples/etl, examples/agent-tools and examples/shortlinks; re-copied at L45 (with LIB38: `allOf`, `anyOf`, `oneOf`, `not`, `$ref`, `$defs`, format `email` and `uri`; `enum`/`const` compare objects in any key order); re-copied at P20 (a pattern's states packed into `Int`s: a compiled `Schema` is small enough for an `init` value; examples/shortlinks measured it and keeps the JSON); re-copied at LIB57 (`is_email` public, for form; declared by form in examples/board) |
| datetime.kio | kiolang `libs/datetime/datetime.kio`, used by examples/etl and examples/filedrop (declared by cookie) |
| encoding.kio | kiolang `libs/encoding/encoding.kio` (copied at LIB41, kiolang ab8234b), used by examples/shortlinks |
| diff.kio | kiolang `libs/diff/diff.kio` (LIB30), used by examples/etl |
| cookie.kio | kiolang `libs/cookie/cookie.kio` (LIB43, copied at LIB45, kiolang cb60a66), used by examples/filedrop (declared by session since LIB48); declares `mod datetime;`; re-copied at LIB46 (`sign_until`, `verify_at`, kiolang 6ad9930) |
| session.kio | kiolang `libs/session/session.kio` (LIB48, kiolang 21fbaae), used by examples/filedrop and examples/board; declares `mod cookie;`; re-copied at LIB49 (`load` returns `Loaded`, `ends_at`, kiolang c2d0b7c); re-copied at LIB60 (`sweep`) |
| csrf.kio | kiolang `libs/csrf/csrf.kio` (LIB50, copied at LIB51, kiolang 5ae8f23), used by examples/board; declares `mod router;` and `mod url;`; re-copied at LIB52 (`same_origin_host`; `submitted(r, form)` takes the parsed fields); re-copied at LIB54 (`pre_token`, `check_pre`: a login form without a session; declares `mod cookie;` too); re-copied at LIB56 (`token`/`pre_token` refuse a `now_ms` of 16 digits or more) |
| multipart.kio | kiolang `libs/multipart/multipart.kio` (LIB44 with P21, copied at LIB45, kiolang cb60a66), used by examples/filedrop |
| form.kio | kiolang `libs/form/form.kio` (LIB57), used by examples/board (its new-thread and reply forms); re-copied at LIB58 (`max_bytes`); re-copied at LIB65 (`idem_key`, `idem_of`: a form key, so a post sent twice is saved once; examples/board); declares `mod url;` and `mod jsonschema;` |
| feed.kio | kiolang `libs/feed/feed.kio` (LIB59), used by examples/board (`GET /feed.xml`); declares `mod datetime;` and `mod url;` |

Every file copied at kiolang 65dcd5a (LIB32-LIB34, L37-L39), every `kio.deps` re-pinned. What
changed for callers: csv `parse_rows`, `record`, `write_lf`; datetime `parse_local`,
`parse_date_time`, `parse_with`, `parse_date_order`, and `date_part` returns `Option` (L38 `priv`
fields on `Date`); jsonschema `format` (date, date-time), `pattern`, `property_path`, and type
errors that end in the value; template's `{{xs.0}}` indexes a list, and a dotted name through a
list is a render error; config places array elements and inline-table keys; diff refuses an
over-cap diff at once; jobqueue `enqueue_stmt` and `list_before`; httpjson `get_text`,
`post_bytes`, `with_headers`. router, sqlmigrate and jobqueue are also used by examples/monitor;
config, sqlmigrate, template and log by examples/etl.

Re-copied at kiolang LIB39 (libraries use each other's types): log.kio declares `mod router;`
(`request_id(r: router::Request, rng)`, `request_line`), jobqueue.kio `mod sqlmigrate;`
(`migrations(q, first) -> List<sqlmigrate::Migration>`), httpjson.kio `mod retry;`
(`get_retrying`, `follow_*_retrying`). examples/etl now pins router (declared by log).

Re-copied at kiolang LIB40 (libs/url): router.kio's `query` is `url::query_parse_strict` (a bad
encoding's 400 now reads ``query parameter `a`: <why> (at byte N)``), httpjson.kio's `to_path`
parses links with `url::parse` (scheme and host in any case, fragment dropped, user info and
unparsable links refused). flow, monitor and etl pin url.kio.
