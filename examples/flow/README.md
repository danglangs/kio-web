# flow

One section per step (F1.1 Ingest, F1.2 Worker, F1.3 API, F1.4 CLI and upgrade); each shows the code and reports as they were at that step. Since F1.4 the database is created by `migrate.kio`, not by the server's first request (F1.4, below). Since LIB25 the queue (states, leases, backoff, requeue, its schema) is kiolang's libs/jobqueue, vendored; flow.kio keeps its functions' signatures over it (LIB25, at the end).

A durable workflow service in kio-web, built in steps. **F1.1, Ingest** is the front door: `POST /events` takes a signed JSON event and stores it as a job for the worker step to pick up later.

| Request | Answer |
|---|---|
| `POST /events`, good `X-Signature`, new `id` | 202 `{"accepted":true}`, after the row is committed: `jobs(id, body, state='pending', attempts=0, received_ms)` |
| same `id` again (any body) | 200 `{"duplicate":true}`, nothing changes, the first body stays |
| `X-Signature` missing, not hex, or not the HMAC-SHA256 hex of the raw body | 401, nothing parsed or stored |
| signed, but not JSON, not UTF-8, or no string `id` | 400 |
| database failure | 500 |
| any other route or method | 404 (since F1.3: 405 with `allow` for a known path, JSON bodies; routing is libs/router's) |

Files: [app.kio](app.kio) (`main`, 23 lines), [flow.kio](flow.kio) (`ingest`, the handler: capabilities plus plain values, so tests call it), [tests.kio](tests.kio) (kio tests and properties), [test.sh](test.sh) (end to end over HTTP), [app.grants](app.grants), [test.grants](test.grants).

## Authority

`kio check app.kio` (the `web::` and `api::` lines are kio-web's library, `none` or request/response plumbing; the lines that matter are `flow::`, `main`, `tests::`):

```
api::body         : none
api::count        : none
api::error        : none
api::first        : none
api::flatten      : none
api::int_param    : none
api::json         : none
api::page         : none
api::str_fields   : none
flow::accepted    : none
flow::ingest      : key verify, db exec
flow::rows        : db query
flow::store       : db exec
main              : req body header_names header_values method target, res send, key verify, now now_ms, db exec
tests::body_of    : none
tests::gen_body   : none
tests::sig_of     : key sign
tests::signed     : key sign verify, db exec
web::bearer       : none
web::ctype        : none
web::decode       : none
web::delete       : none
web::digit        : none
web::dispatch     : none
web::dispatch_as  : none
web::file         : files read
web::get          : none
web::header       : none
web::hex          : none
web::html         : none
web::html_escape  : none
web::json         : none
web::json_str     : none
web::not_found    : none
web::param        : none
web::post         : none
web::protected    : none
web::put          : none
web::query        : none
web::redirect     : none
web::request      : req body header_names header_values method target
web::respond      : none
web::route        : none
web::send         : res send
web::strip_slash  : none
web::text         : none
web::unauthorized : none
web::upgrade      : msg target
web::ws_bearer    : msg header
```

`main` can `verify` with `key` (never `sign`: the grant is `:verify`), run `exec` on `db` (create the table, insert), and read the clock. It cannot read jobs back (`query` is only in `flow::rows`, used by tests). `tests::sig_of` is the only `sign`; it is test code, and `kio run` refuses a program whose `main` could call `sign` on a `:verify` grant.

## Run

```
FLOW_KEY=<secret> kio run app.kio --grants app.grants
curl -X POST localhost:8080/events -H "X-Signature: $(python3 sign.py "$FLOW_KEY" "$body")" -d "$body"
```

`app.grants` holds `--hmac key=env:FLOW_KEY:verify`, `--clock now`, `--db db=flow.db`, `--timeout 20`, `--listen 127.0.0.1:8080`. `kio check app.kio --grants app.grants` binds them without running.

## Tests

```
FLOW_KEY=test-key kio test app.kio --grants test.grants
```

`test.grants` is `--hmac key=env:FLOW_KEY` without `:verify`, so tests can sign. Example tests: each answer above, plus bad signature beats bad JSON and a signed non-UTF-8 body. Properties:

- `replay_equals_each_distinct_event_once`: a generated list of events over 4 ids (so repeats are common) goes into one `Db`; each distinct id (first occurrence) goes into a second `Db`; the answers are 202 then 200 and the two tables' rows are equal.
- `bad_signature_never_inserts`: a one-character-tampered signature, arbitrary text, and a valid signature of a different body all give 401 and zero rows.
- `any_signed_bytes_get_an_answer`: any signed bytes give 400 or 202, never a stopped run.

Mutation check (done by hand): dropping `verify` fails three tests including the property; `INSERT OR REPLACE` for `INSERT OR IGNORE` fails the replay property.

```
ok   tests::any_signed_bytes_get_an_answer  (100 cases compiled; seed 1)
ok   tests::bad_signature_beats_bad_json
ok   tests::bad_signature_is_401_and_never_inserts
ok   tests::bad_signature_never_inserts  (100 cases compiled; seed 1; 5 discarded)
ok   tests::malformed_json_is_400
ok   tests::missing_signature_is_401
ok   tests::new_event_is_202_and_a_pending_row
ok   tests::repeated_id_is_200_and_changes_nothing
ok   tests::replay_equals_each_distinct_event_once  (100 cases compiled; seed 1)
ok   tests::signed_non_utf8_body_is_400
10 passed, 0 failed
```

`KIO=path/to/kio ./test.sh` runs check, `kio test`, then starts the server and makes 27 HTTP checks: every answer above, replays keep the first body, forged signatures on malformed JSON are 401, the row is visible to another process (Python sqlite3) as soon as the 202 arrives, and rows survive a restart.

## Friction

Every place kio made this harder than it should be, and what I did.

1. **A signed non-UTF-8 body stopped the run.** `Bytes.to_str` had no checked form, so the client got a 500 with an empty body. Workaround was a 28-line `valid_utf8` in `flow.kio`. **Resolved** by kio L27 (v0.1.1): `body.try_to_str()` returns `None`, answered 400; the property that feeds arbitrary signed bytes still runs.
2. **`mod` loads files only from beside the root.** `web.kio` and `api.kio` must be copied next to `app.kio` (`test.sh` does, and deletes them); `kio test`/`kio check` fail with "cannot read web.kio" until then. Workaround: `cp`, and a `.gitignore`.
3. **Tests make the authority report noisy and the module list longer.** Tests must be in a module declared by the root (`mod tests;`) to be found without being in `main`'s file; the report then lists test helpers (`tests::sig_of : key sign`) beside real authority, and 40 lines of unused `web::`/`api::` functions drown the 8 that matter. Workaround: none; read the `flow::` and `main` lines. Wanted: a report that leaves out functions `main` cannot reach, or tests' helpers marked.
4. **`:verify` and tests need two grants files.** A test cannot sign with the production grant, which is the point, but there is no way to say "this grant, but signing, for tests" in `app.grants`. Workaround: `test.grants` with the same key variable minus `:verify`, kept in sync by hand. The key also has to be in the environment for `kio test`.
5. **"Answered after commit" cannot be tested in kio.** A test sees one connection and no clock between `exec` and the reply, so it can show the row exists when `ingest` returns, not that the 202 was sent after it. Workaround: `test.sh` reads the file with another process the moment the 202 arrives; the ordering itself is by construction (`main` sends after `ingest` returns, and `INSERT` is one autocommitted statement per the docs).
6. **No `\u{..}` escape in `Str` literals** ("unknown escape `\u`", hint lists `\n \r \t \0 \" \\`). Workaround: literal UTF-8 characters in the source.
7. **No JSON object literal or builder.** Building `{"id":..,"note":..}` is `Map::new()`, an `insert` per field, `Json::Obj(..).to_json()`: five lines for two fields (`accepted`, `gen_body`). **Resolved** by kio L31 (v0.1.8): `Json::obj().with("id", ..).with("note", ..)`.
8. **`--listen` and `--db` in the grants file cannot be overridden on the command line** ("given in app.grants:6 and on the command line"). `test.sh` has to `grep -v` those lines out into a copy, as payhook's does, to pick a free port and a temp database.
9. **Mutating one character of a `Str` means `slice` three ways** (`s.slice(0, i) + c + s.slice(i + 1, n)`), used to tamper a signature in the property. No `replace_at`.
10. **A route with one fixed action is awkward in `web::dispatch`**: `enum Act { Ingest }` and `Some(_) =>` exist only to satisfy the generic router.
11. **Formatting rows for comparison is `+` chains** (`r[0].as_str().unwrap_or("") + "|" + ..`), since there is no `format!` and no way to compare `List<List<SqlValue>>` rows readably in `assert_eq` output except by joining them.

`kio check` errors hit: 1 (the `\u` escape, item 6; its hint was clear). Other stops were not check errors: `kio test` and `kio run` failing on a missing `web.kio` (item 2, my own `cd`/copy mistakes, the message said exactly what was missing) and the `--listen` given twice (item 8, clear hint). Nothing confused me; the first `kio check` of the whole program passed with no errors, and the first `kio test` run passed 8 of 8, so I verified the tests by mutation instead of trusting them.

# F1.2, Worker

`kio run worker.kio` is one pass: it claims each due job with a lease, `POST`s its stored body to the destination, then marks it `done`, or schedules a retry with exponential backoff (1 s, 2 s, 4 s, ..), or marks it `dead` after 5 attempts. It prints how many jobs it attempted. kio has no sleep, so polling is running it again (cron, or a shell loop).

**Delivery contract: at least once, deduplicated by the destination.** A lease cannot make an outside effect happen exactly once: the worker may POST, die before recording `done`, and the job is retried when the lease expires. So every attempt of one job sends the same `Idempotency-Key: <event id>` header, and the destination must apply a key once. This is not exactly-once; the guarantee is only as good as the destination's dedup.

| Transition | Rule |
|---|---|
| pending / retry -> claimed | one conditional `UPDATE` (job still due, attempts still as seen): `attempts += 1`, `lease = attempts`, `lease_until = now + 3 s`. 1 row changed means this worker holds it |
| claimed -> done / retry / dead | `WHERE id = ? AND lease = ? AND state = 'claimed'`: a worker whose lease was taken over changes nothing |
| retry | `next_ms = now + 1 s * 2^(attempts-1)`; dead instead when `attempts >= 5` |
| claimed, lease expired | claimable again; dead (by the next claim) if `attempts >= 5` |

Schema (F1.1's table, three columns added with defaults): `lease`, `lease_until`, `next_ms`. An F1.1 database made before F1.2 has no migration. Files: [worker.kio](worker.kio) (`main`, `deliver`), [flow.kio](flow.kio) (`claim`, `try_claim`, `finish`, `backoff_ms`, `headers`: plain values and `Db`, so tests drive them), [worker.grants](worker.grants), [dest.py](dest.py) (stand-in destination for `test.sh` and `bench.sh`).

The worker holds `db`, `now`, and `dest: Http` (POST only, `Authorization` injected by `--http-header dest=Authorization:env:DEST_AUTH`; the program never holds it). It has no `Incoming`, `Outgoing` or `Hmac`.

## Authority

`kio check worker.kio --grants worker.grants` (kio-web's `web::`/`api::` lines omitted; the report lists every function, ingest's included, though the worker never calls them):

```
deliver           : dest send POST
flow::accepted    : none
flow::backoff_ms  : none
flow::claim       : db exec query
flow::finish      : db exec
flow::headers     : none
flow::ingest      : key verify, db exec
flow::init        : db exec
flow::jobs        : db query
flow::rows        : db query
flow::store       : db exec
flow::try_claim   : db exec query
main              : db exec query, now now_ms, dest send POST
tests::add        : db exec
tests::body_of    : none
tests::claimed    : db exec query
tests::clamp      : none
tests::due        : none
tests::find       : none
tests::gen_body   : none
tests::job_line   : db query
tests::key_of     : none
tests::mline      : none
tests::sig_of     : key sign
tests::signed     : key sign verify, db exec
tests::step       : db exec query
tests::take       : none
```

`kio check worker.kio --base app.kio` (the worker against the F1.1 server; they are different programs, so this reads as the move from one to the other):

```
authority added (exit 3); --detail lists each function
~ db: Db (+query)
+ dest: Http (send POST)
- req: Incoming (body header_names header_values method target)
- res: Outgoing (send)
- key: Hmac (verify)
```

## Tests

`FLOW_KEY=test-key kio test worker.kio --grants test.grants` (also `kio test app.kio`, which runs the same file). New: six example tests (one per transition and the stale, limit and key cases) and two properties against a reference model in [tests.kio](tests.kio):

- `db_equals_model_and_nothing_is_stranded`: a generated list of `Ingest`, `Claim`, `Poach` (a claim of a given job and attempt count, taken or stale), `Work(job, ok, crash)` (`Crash::Never | BeforePost | AfterPost`; works on any earlier claim, so late and stale workers are included) and `Advance` (0-3 s against a 1 s lease) and a limit of 1-4. After every operation the `Db` rows equal the model's, attempts are at most the limit, and a done job's id is among the keys posted (the key is read from the real request headers). Then the clock passes every lease and backoff and the worker drains: every job is `done` or `dead`.
- `stale_completion_changes_nothing`: a finish under an old lease, at any later time, with either result, leaves every row as it was.

```
ok   tests::a_claim_needs_the_job_still_due_and_unchanged
ok   tests::any_signed_bytes_get_an_answer  (100 cases compiled; seed 1)
ok   tests::bad_signature_beats_bad_json
ok   tests::bad_signature_is_401_and_never_inserts
ok   tests::bad_signature_never_inserts  (100 cases compiled; seed 1; 5 discarded)
ok   tests::db_equals_model_and_nothing_is_stranded  (100 cases compiled; seed 1)
ok   tests::every_attempt_carries_the_event_id_as_the_key
ok   tests::expired_lease_at_the_limit_is_dead_not_stranded
ok   tests::expired_lease_is_reclaimed_and_the_old_worker_changes_nothing
ok   tests::failure_retries_with_doubling_backoff_then_dies
ok   tests::malformed_json_is_400
ok   tests::missing_signature_is_401
ok   tests::new_event_is_202_and_a_pending_row
ok   tests::pending_claim_done
ok   tests::repeated_id_is_200_and_changes_nothing
ok   tests::replay_equals_each_distinct_event_once  (100 cases compiled; seed 1)
ok   tests::signed_non_utf8_body_is_400
ok   tests::stale_completion_changes_nothing  (100 cases compiled; seed 1)
18 passed, 0 failed
```

`./test.sh` adds 34 worker checks to F1.1's 27, against `dest.py` (logs every request, dedups by `Idempotency-Key`, needs the injected `Authorization`): the first pass delivers three stored jobs once each with the stored body and the granted key; a 500 retries after 1 s, again after 2 s, not before, and a retry that succeeds is `done` (3 posts, applied once); **SIGKILL of the worker while the destination holds the reply**, restart inside the lease (nothing is claimable), restart after it: the destination saw the event twice with the same key and applied it once; **two workers on one database** and ten jobs: each job is posted once and both workers did work. A lease is wall-clock time, so if the machine sleeps mid-POST the lease has expired on waking and the other worker attempts that job again (`lease expired`, same key, applied once); the checks allow such a repeat only when the machine slept (wall time ran ahead of `time.monotonic`, kio LIB78). Dead-after-5 is tested in `kio test` only (it would take 15 s of backoff here).

## Mutation checks

The four checks this section once listed by hand are [flow.mutants](flow.mutants), each a function, what the mutant breaks and one `-`/`+` edit: the done update ignoring the lease, no `Idempotency-Key` header, the claim `UPDATE` without its conditions, and `>` for `>=` on the limit. `kio review` applies each to `flow.kio`, runs the tests that reach it, and names the test that failed (kio 0.1.6 or later):

```
$ FLOW_KEY=test-key kio review worker.kio --base worker.kio --test-grants test.grants --mutations flow.mutants --mutants 0
  ...
  tested       mutants: 4 of 4 killed (flow.mutants (inside NEW's tree) 4 of 4)
  tested       killed by: tests::a_claim_needs_the_job_still_due_and_unchanged 1, tests::every_attempt_carries_the_event_id_as_the_key 1, tests::expired_lease_is_reclaimed_and_the_old_worker_changes_nothing 1, tests::failure_retries_with_doubling_backoff_then_dies 1
```

The same program on both sides, so the page holds only the tests and the mutants; in a real review, `--base` is the old version and generated mutants run too. A mutant no test kills is `survived:` and exit 3. Beyond `kio test`, `test.sh` also catches the missing header ("e1 body": the destination logged no key) and a claim without its conditions ("all attempted once between them": 11, not 10). A fifth mutant, `<=` for `<` only in the claim's `SELECT`, is not caught and cannot matter: `try_claim` re-checks the limit.

## Friction

1. **No sleep, so no worker loop.** `Clock` only reads; the "worker" is a single pass that returns, and polling is outside kio. Workaround: `main` drains the due jobs (capped at 500 per pass, the host-call limit is 10,000) and `test.sh` sleeps between passes. Wanted: `now.sleep_ms(n)` as a `Clock` method (still a grant), or a run mode that repeats `main`. (Since kio 0.1.6: `Clock.sleep_ms`.)
2. **A claim that says which row it took.** `exec` returns only the rows changed, and the docs do not say whether `RETURNING` works through `query` (I did not try), so a claim is a `SELECT` of up to 5 candidates plus one conditional `UPDATE` each, then a `SELECT` of the body. Correct (the `UPDATE` is the claim), but three statements where one `UPDATE .. RETURNING` would do. Wanted: `exec` that can return rows, or documented `RETURNING` through `query`. (Since kio 0.1.6: `exec_rows` returns a write's rows, and `query` only reads.)
3. **No way to interleave two workers in a kio test.** The race fenced by the conditional `UPDATE` cannot be reproduced from one test (one connection, no scheduler). Workaround: `try_claim` is `pub` and tests call it with a stale `seen` (the `Poach` op); the real two-process race is only in `test.sh`. Wanted: a test helper that runs two functions against one `Db` with a chosen interleaving.
4. **Mutations are slow to confirm when a property fails.** A failing case is shrunk by compiled reruns; a mutation that fails many cases took 1-3 minutes of the 100-case run plus shrinking (`kio test` on two roots runs the worker properties twice). Workaround: `--filter`.
5. **`test.sh` removes `web.kio`/`api.kio` on exit**, so a `kio test worker.kio` run right after fails "cannot read web.kio" (F1.1's friction 2 again; it cost me a wrong mutation table before I noticed).
6. **A tests module that needs `web::` forces the worker root to declare `mod web; mod api;`** though it never serves HTTP: `flow.kio` holds both ingest and worker functions, so `worker.kio` carries ingest's `key verify` in the report (unreached, but listed). Workaround: none; splitting `flow.kio` would need tests to name both halves.
7. **No integer power or shift:** backoff is a loop doubling `d` (`for _i in 1..attempts`).
8. **An event id with a CR/LF or non-ASCII byte** is `HttpErr::Invalid` as a header, so such a job is retried to `dead`; F1.1 accepts any string id. Not fixed: validating ids belongs in ingest (a new 400), which F1.1's contract does not have.

`kio check` errors hit: 0. Failures along the way were `kio test` assertions that were my own mistakes (the model's `next_ms` for a dead job, and `add` asserting a new id in a property that repeats ids); both were clear. A mutation run once failed silently into the wrong table because of friction 5.

# F1.3, API

Needs kio 0.1.13 or later. Three routes on the same server (`app.kio`), routed with kiolang's [libs/router](https://github.com/danglangs/kiolang/tree/main/libs/router) (its first real user), each behind a bearer token:

| Request | Answer |
|---|---|
| `GET /jobs?state=S&limit=N&after=C` | 200 `{"jobs":[{"id","state","attempts","received_ms","next_ms"}..],"next":C2}` in arrival order; `state` one of pending, claimed, retry, done, dead (else 400); `limit` 1-500, default 100; `next` is the `after` for the next page, `null` at the end |
| `GET /jobs/:id` | 200, the row plus `lease_until` and `body` (the stored event, as JSON); 404 `no job `id``. `:id` is percent-decoded (`a%20b%2Fc` is `a b/c`) |
| `POST /jobs/:id/requeue` | a `dead` job: 200, now `pending`, attempts 0, due now; the worker delivers it again with the same `Idempotency-Key`, so a destination that applied it already does not apply it twice. Any other state: 409, nothing changes. 404 for no job |
| any `/jobs` route without `Authorization: Bearer <token>` of a stored token | 401 + `www-authenticate: Bearer`; 503 if the token store fails |

**Tokens.** `tokens: Kv` holds `token:<sha256 hex of the token>` -> a name; the server never stores or sees a token at rest, and the lookup is by hash, so its timing says nothing about a stored token. The server has `--kv tokens=tokens.kv:ro` (its report line is `tokens get`; `kio run` refuses a program that could write a `:ro` store), and reads the file on every request, so tokens added or removed by [token.kio](token.kio) count at once. token.kio never sees the token either: the operator hashes it.

```
kio run token.kio --kv tokens=tokens.kv --value hash=$(printf %s "$T" | shasum -a 256 | cut -c1-64) --value name=ops   # add
kio run token.kio --kv tokens=tokens.kv --value hash=... --value name=                                                  # remove
curl -H "Authorization: Bearer $T" 'localhost:8080/jobs?state=dead'
```

A read-only store must exist before the server starts (`--kv tokens=tokens.kv:ro: tokens.kv does not exist`, hint: run the writer once first).

**A fencing bug requeue would have caused, and the fix.** F1.2's lease was the attempt number. A requeue resets attempts to 0, so the lease numbers repeat: a worker that lost its job (lease 1, expired, the job reaped `dead`) could, after a requeue and a new claim (lease 1 again), complete a claim it does not hold. `a_worker_that_lost_a_requeued_job_changes_nothing` failed on F1.2's scheme. The fix: `lease = lease + 1` on every claim, a requeue never touches `lease`, and `Job` carries the lease it was claimed under (`flow::try_claim` is now one `UPDATE .. RETURNING body, lease` through `exec_rows`, hence the worker's `+exec_rows`). The reference model's `Requeue` op found nothing in 3,000 cases at seed 2 under the old scheme (the sequence it needs is 6 specific operations long); the example test and the `try_claim` mutant in flow.mutants are what hold it.

Files: [app.kio](app.kio) (`routes`, `handle`: each `/jobs` branch calls `admin::authorize` first, on one line), [admin.kio](admin.kio) (`authorize`, `list`, `show`, `requeue`), [flow.kio](flow.kio) (`requeue`; the lease change), [token.kio](token.kio), [api.mutants](api.mutants), [FRICTION-F1.3.md](FRICTION-F1.3.md).

**Dependencies.** `kio.deps` lists only `router`, vendored at `../../vendor/router.kio` (a copy of kiolang's `libs/router/router.kio`, pinned by sha256; vendor/README.md says how to update it).

## Authority

`kio check app.kio --grants app.grants`:

```
main             : req body header_names header_values method target, res send, key verify, now now_ms, db exec query, tokens get
admin::authorize : tokens get
admin::find      : db exec query
admin::list      : db exec query
admin::requeue   : db exec query
admin::show      : db exec query
flow::ingest     : key verify, db exec
flow::init       : db exec
flow::requeue    : db exec
flow::store      : db exec
handle           : key verify, now now_ms, db exec query, tokens get
router::request  : req body header_names header_values method target
router::send     : res send
```

`kio check app.kio --base <F1.2>/app.kio` and the same for the worker (`--detail` for the per-function lines):

```
authority added (exit 3); --detail lists each function
~ db: Db (+query)
+ tokens: Kv (get)

dep api removed
dep router added
dep web removed
```

```
authority added (exit 3); --detail lists each function
~ db: Db (+exec_rows)

dep api removed
dep router added
dep web removed
```

The server gains `query` (reading jobs: before F1.3 it could only write them) and `tokens get`, never a write to the token store; the worker gains `exec_rows` for the claim. Router adds no authority of its own: only `router::request` and `router::send` touch the host, as kio-web's `web::request`/`web::send` did. `kio check token.kio`: `main : tokens delete set, hash get, name get`.

## Tests

`FLOW_KEY=test-key kio test app.kio --grants test.grants`: 26 passed (F1.2's 18, 8 new); `kio test worker.kio` 24 (the two in app.kio are the root's); `kio test token.kio` 1. New:

- `every_route_reaches_its_handler` (in app.kio: tests cannot call the root's `handle` from tests.kio): a signed `POST /events` through `handle` is 202 with no token; each `/jobs` route is 401 with no token or an unknown one, and with the token 200, 200, 409, 404; a wrong method is 405.
- `only_a_stored_token_is_authorized`, and the property `no_other_header_is_authorized` (any header: authorized exactly when it is `Bearer ` and the stored token).
- `lists_filter_by_state_and_page`, `show_has_the_body_and_404s`, `only_a_dead_job_is_requeued`, `a_worker_that_lost_a_requeued_job_changes_nothing`.
- `db_equals_model_and_nothing_is_stranded` gains a `Requeue` op: a requeue succeeds exactly when the model's job is dead, and the Db equals the model after it.

`./test.sh` adds 37 API checks to F1.1's 27 and F1.2's 34, against the running server and worker: 401s (none, unknown, `Basic`, each route), lists by state and page, `limit`/`state` 400s, a percent-decoded id, 405 `allow` lines, requeue of a done job (409), of a job set `dead` in SQL (200, then the worker delivers it once and it is `done|1`), a second requeue (409), and token rotation while the server runs (a token added by token.kio works at once; a removed one is 401 at once).

**Mutants.** [api.mutants](api.mutants), 7 entries, all killed (`kio review app.kio --base app.kio --test-grants test.grants --mutations api.mutants --mutants 0`): requeue of any state, requeue resetting the lease, an unknown token passing, the token looked up unhashed, the state filter ignored, `next` one row too far, and `GET /jobs/:id` without its token check. flow.mutants gains F1.2's lease scheme (`lease = attempts + 1`), killed by the requeue test; its four others still killed. `kio review app.kio --base <F1.2>/app.kio --test-grants test.grants --entry worker.kio --mutations api.mutants`: exit 3 (authority added); 20 of 27 killed (generated 13 of 20 at seed 1, of 156 sites). After it, a test was added for the one survivor that mattered (`handle` reading `""` for the `x-signature` header); the others are error texts no test reads (`database error`, `a bearer token is required`, since read), `db_err`'s 500, a `unwrap_or(0)` fallback, and `show`'s `Ok` to `Err` (equivalent: both sides are sent).

Not shown by kio: what a list or show reveals (bodies are customer data; the report says `db query`, not which columns), and the SQL text.

# F1.4, CLI and upgrade

Tested with kio 0.1.13 (8ad4067). Two new programs over the same database, and the schema moves from "every request runs `CREATE TABLE IF NOT EXISTS`" to ordered migrations ([schema.kio](schema.kio)) applied by kiolang's [libs/sqlmigrate](https://github.com/danglangs/kiolang/tree/main/libs/sqlmigrate), vendored at `../../vendor/sqlmigrate.kio` and pinned in `kio.deps`.

| Migration | What |
|---|---|
| 1 `jobs` | F1.1-F1.3's `CREATE TABLE IF NOT EXISTS jobs ..`, byte for byte: on a database from those steps it changes nothing and is only recorded |
| 2 `last_error` | `ALTER TABLE jobs ADD COLUMN last_error TEXT NOT NULL DEFAULT ''`; `retry` and `dead` jobs get `not recorded (before schema 2)`; `CREATE INDEX jobs_state ON jobs (state, next_ms)` |

`last_error` is why the latest attempt failed: `HTTP 503`, `timed out`, `unreachable` (the worker's `deliver` now returns it), or `lease expired` (a claim over an expired lease, or the reaper at the limit: the worker was lost mid-attempt). It survives a later success and a requeue. `GET /jobs/:id` shows it.

**Rollout.** `kio run migrate.kio --db db=flow.db` before starting the new server or worker. Each migration is one transaction with its row in `schema_migrations`; a rerun is `up to date`; a failed migration changes nothing and every one before it stays applied, so the fix is "remove the cause, run again". The server and worker no longer create or change the schema: each request (and each worker pass) checks the recorded versions with two reads and, if the database is behind or ahead of the program, answers 503 (the worker: exits 1) with what to run:

```
{"error":"the database schema is 2 migration(s) behind this program; run migrate.kio first"}
{"error":"the database has migration 3 later, which this program does not know; run the newer version"}
```

A forged event is still 401 before the check. The per-request check compares versions only; whether an applied migration was *edited* is sqlmigrate's hash check, run by `migrate.kio` and `cli.kio schema` (`sqlmigrate::plan` on every request cost about 110,000 fuel, 2.9x an ingest; the version check about 10,000: `new_event_is_202_and_a_pending_row` 61,101 fuel in F1.3, 71,347 now less its setup migration).

**CLI.** [cli.kio](cli.kio), one command per run in `--value cmd=..`, grants in [cli.grants](cli.grants) (`--db`, `--clock`):

| `cmd` | Output |
|---|---|
| `counts` | `pending N`, `claimed N`, `retry N`, `done N`, `dead N`, `total N`, one per line |
| `dead` | each dead job, oldest first: `"id" N attempts: last_error` (the id as a JSON string: ids are any text) or `no dead jobs` |
| `requeue ID` | `requeued ID`, as `POST /jobs/:id/requeue` (attempts 0, due now, lease kept); else exit 1: `job `ID` is done; only a dead job is requeued`, `no job `ID`` |
| `requeue-dead` | every dead job, in one `UPDATE`: `requeued N dead job(s)` |
| `schema` | each migration's state and what `migrate.kio` would apply; read-only, works before migrating |

```
$ kio run migrate.kio --db db=flow.db        # an F1.3 database
main                : db query transaction
...
applied 1, 2
$ kio run migrate.kio --db db=flow.db
up to date
$ kio run cli.kio --grants cli.grants --value cmd=counts
main                : db exec query, now now_ms, cmd get
...
pending 1
claimed 0
retry 0
done 2
dead 1
total 4
$ kio run cli.kio --grants cli.grants --value cmd=dead
"evt_3" 5 attempts: not recorded (before schema 2)
$ kio run cli.kio --grants cli.grants --value "cmd=requeue evt_3"
requeued evt_3
```

kio prints a `Result<Str, _>` from `main` as a literal, so multi-line output is escaped; `--json` has the text in `value` (`kio run cli.kio .. --json | jq -r .value`, what test.sh does).

Files: [schema.kio](schema.kio) (the migrations, `ready`, `migrate`), [migrate.kio](migrate.kio) (the step, and the upgrade tests), [cli.kio](cli.kio) (and its tests), [cli.grants](cli.grants), [f14.mutants](f14.mutants), [cli.mutants](cli.mutants), [FRICTION-F1.4.md](FRICTION-F1.4.md); flow.kio (`finish` takes `Option<Str>`, the failure; `requeue_dead`, `counts`, `states`), admin.kio (`ready`, `last_error`), worker.kio (`deliver` returns the failure).

## Authority

`kio check app.kio --base <F1.3>/app.kio` (the same lines with `--detail`):

```
grants unchanged; new functions reach: admin::ready, flow::ingest, flow::requeue, schema::ready, sqlmigrate::applied (exit 3: review these)
- admin::find: db exec
- admin::list: db exec
+ admin::ready: db query
- admin::show: db exec
+ flow::ingest: db query
- flow::init: db exec
+ flow::requeue: db query
+ schema::ready: db query
+ sqlmigrate::applied: db query

dep sqlmigrate added
```

`kio check worker.kio --base <F1.3>/worker.kio`:

```
grants unchanged; new functions reach: schema::ready, sqlmigrate::applied (exit 3: review these)
- flow::init: db exec
+ schema::ready: db query
+ sqlmigrate::applied: db query

dep sqlmigrate added
```

`main`'s line is unchanged for both (the first line says so; before kiolang H60 it read `authority added (exit 3)`, FRICTION-F1.4.md 10): the exit 3 is new functions that read. The read routes (`GET /jobs`, `GET /jobs/:id`) lost `db exec` (F1.3's `init` wrote on every request). Neither the server nor the worker can migrate: `transaction` is only in migrate.kio.

New programs (no base):

```
kio check migrate.kio:  main : db query transaction
kio check cli.kio:      main : db exec query, now now_ms, cmd get
```

`cli.kio`'s line is the union of its commands: `counts` cannot run on a `:ro` grant because `requeue` writes (FRICTION-F1.4.md 7).

## Tests

`FLOW_KEY=test-key kio test app.kio --grants test.grants`: 29 passed (F1.3's 26, 3 new); `worker.kio` 27; `kio test migrate.kio` 5; `kio test cli.kio` 3; `token.kio` 1. Every earlier test now starts from a migrated database (`fresh(db)`).

- migrate.kio: `an_f13_database_upgrades_with_its_rows_kept` (five jobs in every state written with F1.3's own `CREATE TABLE`: every F1.3 column of every row identical after, the backfill only on retry/dead, both migrations recorded, the index made, a second run `Ok([])` and the whole dump unchanged); **`migrating_twice_equals_once`** (property, 100 cases: any generated F1.3 database migrated twice dumps exactly as one migrated once: schema SQL, every column of every row, `schema_migrations` with hashes); `a_fresh_database_gets_every_migration`; **`a_failed_migration_changes_nothing_and_a_rerun_finishes`** (migration 2 fails at its last statement, a hand-made table named `jobs_state`: no column, no backfill, not recorded, migration 1 kept, the program still refuses the database; the table dropped, a rerun applies 2 alone with the rows kept); `a_newer_database_is_refused`.
- tests.kio: `each_failure_is_recorded_as_last_error`, `counts_cover_every_state_and_requeue_dead_takes_only_dead`, `an_unmigrated_database_is_refused_with_what_to_run` (503 with the text; 401 still first; API, requeue and counts refused; at schema 1 still refused, at 2 accepted).
- cli.kio: `counts_and_dead_jobs`, `requeue_one_or_every_dead_job`, `schema_shows_the_plan_and_the_rest_waits_for_it`.

`./test.sh` adds 28 checks and changes F1.1's start: a signed event before `migrate.kio` is 503, a forged one 401, then `applied 1, 2` and `up to date`; the worker records `HTTP 500` and `lease expired`; `GET /jobs/:id` shows `last_error`. Then the CLI on the live database (counts, dead, requeue one, twice, missing, `requeue-dead`, an unknown command, exit 1 on an error, the worker delivering the requeued jobs once each, `schema`). Then **an F1.3 database** written by Python with F1.3's `CREATE TABLE`: the new CLI and worker refuse it and change nothing, `schema` shows the plan; **a failed run**: another process holds the write lock past kio's 2 s busy wait, `migrate.kio` exits 1 with `migration 1 not applied: another writer holds the database: run again`, and nothing is applied (no `schema_migrations`, no column); the rerun applies 1 and 2, every F1.3 column of every row is identical, the backfill is right, a third run is `up to date` and leaves schema and rows byte-identical.

**Mutants**, all killed: [f14.mutants](f14.mutants) 3 of 3 (`ready` passing one migration behind; `ready` passing a newer database; the backfill skipping retry), with `kio review app.kio --base app.kio --test-grants test.grants --entry migrate.kio --mutations f14.mutants --mutants 0`; flow.mutants gains 2 (no `last_error` on failure; no `lease expired` on a re-claim), 7 of 7 with `kio review worker.kio ..`; [cli.mutants](cli.mutants) 2 of 2 (`requeue-dead` taking every job; a count left at zero), `kio review cli.kio --base cli.kio --mutations cli.mutants --mutants 0`. A written mutant is applied only to a function the root's `main` reaches, so each set runs under its own root (FRICTION-F1.4.md 9).

`kio review app.kio --base <F1.3>/app.kio --test-grants test.grants --entry worker.kio --mutants 0`: exit 3, `grants unchanged; new functions reach: admin::ready, flow::ingest, flow::requeue, schema::ready, sqlmigrate::applied` (worker: `schema::ready, sqlmigrate::applied`); 26 -> 29 tests; Resources: total fuel +47%, most example tests +100-430%, almost all of it the ~136,000-fuel migration each test now runs to set up (`bad_signature_beats_bad_json`, which never reaches the database, 31,642 -> 168,136; FRICTION-F1.4.md 12). The unchanged-code test `routes_have_no_problems` is +16% from declaring `mod sqlmigrate; mod schema;` alone (F1.3 friction 51).

Not shown by kio: that `last_error` holds no secret (it is a status or an `HttpErr`'s text, never a response body), and that migration 2's SQL is the change described above (the report says `transaction`, not the statements).

# LIB25, the queue as a library

F1.2-F1.4's queue moved to kiolang's [libs/jobqueue](https://github.com/danglangs/kiolang/tree/main/libs/jobqueue), vendored as [vendor/jobqueue.kio](../../vendor/jobqueue.kio) and pinned in [kio.deps](kio.deps). Its SQL, states, lease fencing, backoff and the F1.2 model property are the library's, tested there. flow.kio keeps `store`, `claim`, `try_claim`, `finish`, `requeue`, `requeue_dead`, `counts`, `jobs`, `rows`, `backoff_ms` and `Job` as thin wrappers with the same signatures, so tests.kio, cli.kio's tests and test.sh are unchanged; admin.kio reads through `jobqueue::list`/`get`, cli.kio's `dead` and `requeue` too. schema.kio's migrations are `jobqueue::migrations(queue(), 1)` for table `jobs` (since kiolang LIB39 `sqlmigrate::Migration`s; step 2 keeps F1.4's name `last_error`), byte for byte F1.4's (a new test, `the_migrations_are_f14s`, holds the two hashes), so a database migrated before reads as current.

`kio check <prog>.kio --base <F1.4>/<prog>.kio`: every `main` line unchanged; the diff is only the library functions now reached (first lines, then the function lines):

```
app.kio:     grants unchanged; new functions reach: jobqueue::enqueue, jobqueue::get, jobqueue::list, jobqueue::requeue (exit 3: review these)
             + jobqueue::enqueue: db exec  + jobqueue::get: db query  + jobqueue::list: db query  + jobqueue::requeue: db exec
worker.kio:  grants unchanged; new functions reach: jobqueue::claim, jobqueue::done, jobqueue::fail, jobqueue::try_claim (exit 3: review these)
             - flow::try_claim: db exec_rows  + jobqueue::claim: db exec exec_rows query  + jobqueue::done: db exec
             + jobqueue::fail: db exec  + jobqueue::try_claim: db exec_rows
cli.kio:     grants unchanged; new functions reach: jobqueue::counts, jobqueue::get, jobqueue::list, jobqueue::requeue, jobqueue::requeue_dead (exit 3: review these)
             + jobqueue::counts: db query  + jobqueue::get: db query  + jobqueue::list: db query
             + jobqueue::requeue: db exec  + jobqueue::requeue_dead: db exec
migrate.kio, token.kio: no change in authority
```

Tests: app 29, worker 27, cli 3, token 1 as before; migrate 6 (one new). test.sh: 31 + 36 + 38 + 28 checks, as before. Mutants: `kio review` refuses a mutant inside a pinned dependency ("a dependency is tested where it is written"), so the ones that edited the queue's SQL are now hand mutants of libs/jobqueue, each failing its tests; the mutants files keep flow's own (headers, how `finish` and `q` use the library, routing, auth, paging, counts, `dead`, the schema gate, migration 2's statements): flow 4/4, api 6/6, cli 2/2, f14 3/3.

# kio H84, a proved caller

`flow::retry_at(attempts, now, limit) -> Option<Int>` is what `finish` records for a failed attempt, without the database: None when the job is dead, else when it is due. Its contract, proved by `kio check flow.kio --prove` (z3 4.15.3, `tools/install-z3.sh` in kiolang) from the contracts of `schema::queue` and `jobqueue::after_failure` alone, never their bodies:

```
#[requires(attempts >= 1 && limit >= 1 && now <= jobqueue::MAX_MS)]
#[ensures(result.is_none() == (attempts >= limit))]
#[ensures(match result { Some(t) => t >= now && t <= now + schema::queue().max_backoff_ms, None => true })]
```

`schema::queue` is now jobqueue's defaults as a literal with `#[ensures(jobqueue::limits_ok(result))]`, proved by unfolding `limits_ok` on it (a test holds it equal to `jobqueue::queue("jobs")`). vendor/jobqueue.kio is re-copied: its contracts require `limits_ok(q)` and `now <= MAX_MS` (kiolang upgrading.md), and `after_failure` is proved through `backoff`'s contract; `backoff` stays `tested` (its loop). Tests: worker 29 (`retry_at_is_what_finish_records`, and `retry_at_holds`, a property whose oracle is the contract). kiolang contracts.md "Stages 3-4 result" has the planted bugs and replacements.

# kio LIB75, K workers

The worker scales by running more of it: K processes on one database, each looping passes. Leases keep them apart (each claim is one conditional `UPDATE`; SQLite serializes the writes), so the program does not change.

```
while :; do DEST_AUTH=.. kio run worker.kio --grants worker.grants; sleep 1; done &   # once per worker
```

[bench.sh](bench.sh) `K [JOBS]` measures it: JOBS jobs (default 100) in a fresh database, [dest.py](dest.py) in `mixed` mode (0.3 s a POST, every 16th 2.5 s, past `POST_TIMEOUT_MS`, so retried after 1 s), K processes looping passes until no job is pending, claimed or retry (`--timeout 300`: one worker's pass over 100 jobs is longer than the grants' 20 s). `KIO=path/to/kio ./bench.sh 16`, M3 Max, kio 0.1.33 (e245a72d44f7, release), `nice -n 10`:

| Workers | 1 | 4 | 16 |
|---|---|---|---|
| Wall | 43.7 s | 13.2 s | 6.0 s |
| POSTs, applied | 106, 100 | 106, 100 | 106, 100 |
| Jobs | 94 `done` on attempt 1, 6 on attempt 2 | same | same |

No worker failed, no `Busy`, no job lost or applied twice. 16 workers give each job about its own completion: the wall is the slow POSTs' timeout and retry backoff plus process startup, not the sum of the POSTs. (kiolang next-2026-12.md section 1 measured 43.2, 13.0, 6.5 s; it replaces batching with `send_all` in one process, 14.7 s at 16.)

`./test.sh` runs four workers at once on a fresh database of 40 jobs (destination `slow`, 0.3 s a POST): every worker exits 0, none reports busy or locked, 40 attempted between them and all four took part, every job is `done` on attempt 1, and the destination received and applied each exactly once; if the machine slept during it, a repeat over an expired lease is allowed, posted per attempt and applied once, as in F1.2 (10 checks, about 4 s).
