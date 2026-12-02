# monitor

An uptime monitor built from kiolang's libraries (LIB31), written from kio's public docs and libs/ only. Targets and schedules come from a TOML file; checks run on cron schedules with retries; results live in SQLite; a target going down or coming back is an alert, queued and delivered as a signed webhook; a status page and a JSON API show it all.

```
conf/monitor.toml ──┐
                    ├─ checker.kio  (every minute)  GET target URLs  ──> checks, target_state ─┐
                    │                               state change ─────> alerts queue ─────────┤ monitor.db
                    ├─ notifier.kio (after checker) alerts queue ──> POST webhook, x-monitor-token (HS256)
                    └─ server.kio   (--listen)      GET /  /api/targets[/:name]  /api/alerts <── monitor.db :ro
migrate.kio (at deploy): the schema, the only CREATE
```

| Program | Libraries | What it does |
|---|---|---|
| [migrate.kio](migrate.kio) | sqlmigrate, jobqueue (schema steps) | applies [monitor.kio](monitor.kio)'s migrations: checks, target state, the alert queue |
| [checker.kio](checker.kio) | config, cron, httpjson, retry, jobqueue, log | one pass: each target whose schedule fired since its last check is probed, recorded, and on a state change an alert is queued ([check.kio](check.kio)) |
| [notifier.kio](notifier.kio) | config, jobqueue, httpjson, jwt | one pass: each due alert POSTed with a token signed by the host's key, then done or retried with backoff ([alert.kio](alert.kio)) |
| [server.kio](server.kio) | router, ratelimit, template, markdown, log, config, jobqueue | the status page and API, read-only ([site.kio](site.kio)) |

## Design

- **A target is down** after `alert_after` failed checks in a row (default 2) and up again on the first success; each change is one alert, `{"target","url","event":"down"|"up","at","status","error","fails","seq"}`. A check is a `GET` through libs/httpjson, retried by libs/retry (3 tries, 250 ms full-jitter backoff, 8 s deadline) on what `httpjson::retryable` names (no answer, 408, 429, 5xx); a 418 is one try. A 2xx is up, unless the target sets `expect`, which the JSON reply's `status` field must equal; a 2xx that is not JSON is up when nothing is expected ([FRICTION.md](FRICTION.md) 4).
- **Due** is `cron::prev(schedule, now + 1) > last check`: a missed minute is caught once, not replayed. The checker has no loop or sleep; the operator runs it every minute, one pass at a time.
- **No lost or doubled alert.** The check row, the target's state and, for a change, its alert (`jobqueue::enqueue_stmt`, id `<target>:<transitions>`) are one `transaction` (the outbox): the change and its alert commit together or not at all ([FRICTION.md](FRICTION.md) 1).
- **Delivery** is at least once: the job id is the `idempotency-key`, and the token's `jti`. The token (`x-monitor-token`, libs/jwt `issue`, `ttl_s` from the config) carries `iss: kio-monitor`, the config's `aud`, `sub` (the target) and `body_sha256` of the exact bytes posted, so a receiver that verifies it knows the body is the monitor's. The key is `--hmac key=env:MONITOR_KEY`: no program holds it. A failed POST is retried with jobqueue's backoff (5 s doubling to 10 min), dead after 8 attempts.
- **The server only reads.** Every `Db` call it can make is `query`, so it runs on `--db db=monitor.db:ro`. Rate limits (libs/ratelimit, state in a `:memory:` `Kv`): an `x-api-key` whose sha256 is listed in `[api] keys_sha256` gets its own bucket (60, then 10/s); every other caller shares one (20, then 2/s), since `Incoming` has no client address ([FRICTION.md](FRICTION.md) 10). The page is conf/status.html through libs/template, escaped by default, with the config's `intro` through libs/markdown (raw HTML shown as text, only http/https/mailto linked), under `content-security-policy: default-src 'none'; style-src 'unsafe-inline'`. One logfmt line per request through libs/log, with the client's `x-request-id` or a random one.
- **Every program but migrate.kio refuses** a database whose schema is not its own (`sqlmigrate::is_current`, per run and per request): 503 or `run migrate.kio first`.
- **Targets on any granted host.** A target is a URL (`url = "https://api.example/health"`); checker.grants grants every target's origin in one `Http` grant, `--http target=api.example,search.example` (kio's origin set, up to 256). A target whose origin the grant lacks is `denied` without a request: its check fails with `denied`, and the audit log names the URL ([FRICTION.md](FRICTION.md) 9).

## Authority

`kio check` of each program (the `dep` lines, one per vendored library with its sha256, left out). What each grant can do is in the first line; the rest is which function holds what.

```
$ kio check migrate.kio
main                : db query transaction
sqlmigrate::applied : db query
sqlmigrate::migrate : db query transaction
sqlmigrate::plan    : db query
sqlmigrate::status  : db query

7 more use no capability, 150 are unreached (16 use a capability); --all lists every function
```

```
$ kio check checker.kio --grants checker.grants
main                   : conf read, db query transaction, target send GET, clock now_ms sleep_ms, rng int, out write
check::pass            : db query transaction, target send GET, clock now_ms sleep_ms, rng int, out write
check::probe           : target send GET, clock now_ms sleep_ms, rng int
check::record          : db transaction
httpjson::get          : api send GET
httpjson::send         : api send *
log::write             : out write
monitor::load          : conf read
monitor::ready         : db query
monitor::status        : db query
retry::delay           : rng int
retry::failed          : clock now_ms sleep_ms, rng int
retry::remaining_ms    : clock now_ms
retry::sleep           : clock sleep_ms
retry::start           : clock now_ms
retry::timeout_ms      : clock now_ms
sqlmigrate::is_current : db query

141 more use no capability, 95 are unreached (31 use a capability); --all lists every function
target: Http https://api.example:443, https://search.example:443 (GET)
```

```
$ kio check notifier.kio
main                   : conf read, db exec exec_rows query, hook send POST, key sign, clock now_ms
alert::deliver         : db exec exec_rows query, hook send POST, key sign, clock now_ms
alert::send            : hook send POST, key sign, clock now_ms
httpjson::post         : api send POST
httpjson::send         : api send *
jobqueue::claim        : db exec exec_rows query
jobqueue::done         : db exec
jobqueue::fail         : db exec
jobqueue::try_claim    : db exec_rows
jwt::issue             : key sign, clock now_ms
jwt::sign              : key sign
monitor::load          : conf read
monitor::ready         : db query
sqlmigrate::is_current : db query

105 more use no capability, 87 are unreached (23 use a capability); --all lists every function
```

```
$ kio check server.kio
init                   : conf read
main                   : req body header_names header_values method target, res send, db query, hits get swap, clock now_ms, out write, rng bytes
jobqueue::counts       : db query
jobqueue::list         : db query
log::request_id        : req header_names header_values, rng bytes
log::request_id_of     : rng bytes
monitor::load          : conf read
monitor::ready         : db query
monitor::recent        : db query
monitor::status        : db query
ratelimit::allow       : kv get swap, clock now_ms
router::request        : req body header_names header_values method target
router::send           : res send
site::alerts           : db query
site::handle           : db query, hits get swap, clock now_ms
site::limited          : hits get swap, clock now_ms
site::page             : db query, clock now_ms
site::serve            : db query, hits get swap, clock now_ms
site::startup          : conf read
site::strip            : db query
site::summary          : db query
site::targets          : db query
sqlmigrate::is_current : db query

232 more use no capability, 93 are unreached (19 use a capability); --all lists every function
```

Read together: only migrate.kio and the checker hold `transaction`, and the checker writes through nothing else (no `exec`); only the checker reaches the targets (GET only, on the origins its grants file lists: the last line, which `kio check --grants` adds for an origin set) and only the notifier the webhook (POST only) and the key (`sign`); the server holds `db query` alone, so the host refuses it any writable use of the database; none of them can write `conf`, and the server reads it only in `init`, once at startup. test.sh holds the split: the checker on a `:ro` database and the notifier on a `:verify` key are refused at startup.

## Run

The grants files ([checker.grants](checker.grants), [notifier.grants](notifier.grants), [server.grants](server.grants)) hold `--dir conf=conf:ro --db db=monitor.db` and each program's own grants; `kio check P.kio --grants P.grants` binds them without running.

```
kio run migrate.kio --db db=monitor.db                       # at deploy; a rerun is "up to date"
kio run checker.kio --grants checker.grants                   # every minute
MONITOR_KEY=... kio run notifier.kio --grants notifier.grants # after each checker pass
kio run server.kio --grants server.grants                     # http://127.0.0.1:8080/
```

| Route | Answer |
|---|---|
| `GET /` | the status page: a banner, the intro, per target its state, since, uptime over the last `history` checks and a strip of them |
| `GET /api/targets` | `{"title", "targets": [{name, url, schedule, state, since, fails, uptime_pct, last}]}` |
| `GET /api/targets/:name?limit=1..100` | the same object for one target, plus `checks`, newest first |
| `GET /api/alerts?state=&after=&limit=` | the alert queue in arrival order, with `counts` and `next` |
| anything else | 404, 405 with `allow`, 400 for a bad query, 429 with `retry-after`, 503 before migrate.kio |

## Tests

`kio test suite.kio --grants tests.grants`: 16 tests, one a property (100 cases). suite.kio declares the modules; the tests are tests.kio ([FRICTION.md](FRICTION.md) 12). [target.http](target.http) and [hook.http](hook.http) are fakes; `--http-record hook=sent` keeps each webhook request byte for byte.

- settings: the shipped file; seventeen bad files, each error naming its key (`targets[1]: \`name\` \`a\` is used twice`, a cron error with its byte, `monitor.toml: line 2, column 9: ..`)
- schedules: due at a fire, not before it, a missed fire caught once
- state changes: the sequence `up up up up down!down down up!up up`; property: over any results and `alert_after` 1-4, alerts alternate down/up starting with down, a down fires only after that many failures in a row and an up only on a success, and `transitions` counts them
- checker pass against the fake target: a retried 503 then 200 (2 tries), unreachable (3 tries, `out of tries`), `degraded` against `expect`, a 418 not retried, a text `OK`, two origins told apart (b.example's `/ok` answers `degraded`) and a third `denied` without a retry, nothing due in the same minute, two alerts a minute later; recovery alerts once; an alert kept only with its state (a transaction that fails keeps neither, the next pass queues the change once)
- delivery against the fake webhook: the recorded request's method, path, `idempotency-key` and body; its token verified with `jwt::verify_at` (issuer, audience, `exp` = now + 300 s, `body_sha256` equal to the sha256 of the recorded body), expired past `ttl_s` and the leeway; a 500 retried after the 5 s backoff with the same key
- API and page: states, uptime, since, a limited check list, the queue; 404, 405 with `allow`, 400s, 503 before migrating; the page's markdown, links and an error holding `<script>` escaped in the cell and the strip; the CSP and nosniff headers; rate limits per bucket and the refill
- the access log line; the migration list valid and idempotent

`KIO=path/to/kio ./test.sh` runs the checks and the tests, then the programs against [target.py](target.py) on two ports, one origin per target under one `Http` grant (a service whose answers the script sets) and [hook.py](hook.py) (a receiver that verifies each token with Python's `hmac`, independently of kio, and dedups by `idempotency-key`): 57 checks. The checker runs on fixed clocks a minute apart, so retries and schedules take no wall time; the notifier on the system clock, since the receiver checks `exp` against its own. It covers migrate and its rerun; the refusals before migrating; a target on a third port, outside the grant, denied with nothing sent and audited `denied`; each port hit by its own target; schedules (search every 5 minutes is not hit at 10:01); retries in the target's own log; down, delivered, verified; a hook 500 then the retry after the backoff, applied once; a token under the wrong key refused by the receiver, then delivered; the server on the read-only database: the API, 404, 405, the page, CSP, request ids in headers and the log, a check written while it runs seen at once, and anonymous callers limited while a listed key is not.

## Size

Code lines (no blanks or comments), from `grep -cvE '^\s*(//.*)?$'`:

| | Lines |
|---|---|
| app: monitor.kio 142, check.kio 106, site.kio 139, alert.kio 35, four mains 60 | **482** |
| app tests: tests.kio, suite.kio | 332 |
| libraries vendored and loaded (kiolang 65dcd5a): config 705, cron 366, httpjson 209, retry 92, sqlmigrate 152, jobqueue 176, jwt 94, template 231, markdown 826, router 262, ratelimit 125, log 204 | **3,442** |
| test.sh, target.py, hook.py (lines) | 318 |

So 1 line of app for 7.1 of library. The app is mostly settings validation (monitor.kio), the API's JSON (site.kio) and the check-and-record pass (check.kio).

## Cost

A checker pass over the two shipped targets is about 1.0M fuel (both unreachable, 3 tries each). The server parses monitor.toml (libs/config, ~590K), status.html (libs/template, ~330K) and the intro (libs/markdown, ~90K) once, in `init` (~2.0M); a request then decodes that value (~360K, kio's cost for 7.8 KB) and serves, of `--listen`'s 10M: `/` 666,927 fuel and `/api/targets` 564,795 on an empty database, 948,231 and 645,527 on test.sh's at its end (kio 1387df2; 1,567,711 and 1,018,223 when every request parsed both files).

## Friction

[FRICTION.md](FRICTION.md): eight library rows (jobqueue could not join a transaction, closed; config's errors lose the line and the array element; httpjson's JSON-only replies and re-serialized bodies; ..) and five kio rows. No library bug was found.
