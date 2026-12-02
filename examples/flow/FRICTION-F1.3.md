# F1.3 friction

Where libs/router or kio got in the way while building F1.3 (the `/jobs` API). kio 0.1.13 (8a116c2), router at sha256:451676e35b75.. No correctness bug was found in router: 26 kio tests, 37 HTTP checks and 7 written mutants through it behaved as its README says.

| # | library | friction | where it bit | suggested fix | severity |
|---|---|---|---|---|---|
| 1 | kio (`kio.deps`) | A library outside the repo can only be a relative path to a sibling checkout; kio-web alone no longer runs `examples/flow` | `kio.deps`: `router  ../../../kiolang/libs/router/router.kio`; a fresh clone of kio-web stops at `cannot read ../../../kiolang/libs/router/router.kio` | a source kio.deps can fetch and pin (git URL + commit + sha256), or `kio deps vendor` that copies the pinned file into the tree | medium |
| 2 | router | Middleware holds no capability, so a token check against a `Kv` is called by hand in each protected branch; forgetting one leaves a route open, and only a test notices | `app.kio` `handle`: `admin::authorize(tokens, r)?;` three times; api.mutants' last entry drops one and only `every_route_reaches_its_handler` kills it | a route-level marker and an authorized flag, as kio-web's own `web::protected(route)` + `dispatch_as(routes, r, authorized)`: the app computes `authorized` once with its grant, the router answers 401 for marked routes | medium |
| 3 | router | No `bearer(r)` and no 401 with `www-authenticate`; kio-web's web.kio has both | `admin::authorize`: `header(r, "authorization")`, `strip_prefix("Bearer ")`, `with_header(error(401, ..), "www-authenticate", "Bearer")` written out | `router::bearer(r) -> Option<Str>`, `router::unauthorized(msg)` | low |
| 4 | router | No way to read a header of a `Response`; `header` takes a `Request` | tests.kio `only_a_stored_token_is_authorized`: `router::header(router::Request { headers: e.headers, ..req("/", "") }, "www-authenticate")` | `header_of(headers: List<Header>, name)` or `res_header(res, name)` | low |
| 5 | router | `query_int` always needs an upper bound; a cursor has none | `admin::list`: `router::query_int(q, "after", 0, 0, 9007199254740991)` | an `Option<Int>` bound, or `query_nat(q, name, default)` | low |
| 6 | router | Moving from kio-web's `web`/`api` changes answers a client may rely on: `GET /events` was 404 text, is 405 JSON with `allow`; `flow::ingest` had to change type (`web::Response` to `router::Response`), and tests with it, since the two `Response` types do not mix | test.sh's `GET /events` check (404 -> 405); `sed` over flow.kio and tests.kio | not a bug; a "moving from kio-web" note in router's README listing the status and body changes | low |
| 7 | kio (fuel) | Declaring a module costs fuel on every run and test even when nothing in it runs: an empty test is 6,247 fuel, 11,995 with `mod router;` added and unused (14,364 with web, api and router). Each `--listen` request pays it, and `kio review`'s Resources shows F1.1's ingest tests up 4-18% with no behaviour change | repro below; review F1.2 -> F1.3: `bad_signature_beats_bad_json: fuel 26722 -> 31642 (+18.42%)` | instantiate-time work proportional to what `main` (or the test) reaches, or report the fixed start cost apart from the test's own fuel | low |
| 8 | kio (`kio test`) | A property's generator cannot be steered: the model's new `Requeue` op did not find the requeue fencing bug in 3,000 cases at seed 2; it needs 6 specific operations in order (claim at the limit, lease expiry, reap, requeue, claim, stale finish) | tests.kio `db_equals_model_and_nothing_is_stranded` under F1.2's `lease = attempts + 1`; the example test `a_worker_that_lost_a_requeued_job_changes_nothing` caught it | weights per enum variant or a longer list length for a parameter (`#[test(len = 40)]`), or a coverage line ("Requeue followed a dead job in N cases") | medium |
| 9 | kio (`kio review`) | A written mutant is one line; text that repeats in a function (the auth call in three branches) cannot be targeted, so the code was reformatted to put each branch on one line | api.mutants: two-line `-` text is `api.mutants:29: expected `+ text``; with one line, ``the `-` text occurs 3 times`` | multi-line `-`/`+` blocks, or an occurrence index (`- @2 text`) | low |
| 10 | kio (modules) | tests.kio cannot call the root's functions, so the routing test lives in app.kio beside `main` | `unknown function `t::helper`` (repro below); `every_route_reaches_its_handler` in app.kio | none needed if documented; or let a `tests` module name `root::f` | low |
| 11 | kio (modules) | worker.kio must declare `mod router;` and `mod admin;` because tests.kio uses them, though the worker serves no HTTP (F1.2 friction 6 again) | worker.kio's `mod` lines | per-root test modules, or test modules that declare their own `mod`s | low; closed: kiolang L43, tests.kio declares `router` and `admin` itself; worker.kio declares `schema`, `flow`, `tests` |

## Repros

7 (fuel of an unused module):

```
$ printf 'fn main() -> Int { 0 }\n#[test]\nfn n() { assert_eq(1, 1); }\n' > b.kio
$ printf 'mod router;\nfn main() -> Int { 0 }\n#[test]\nfn n() { assert_eq(1, 1); }\n' > c.kio   # router.kio beside it
$ kio test b.kio --json   # n: fuel 6247
$ kio test c.kio --json   # n: fuel 11995
```

8 (the property under F1.2's lease scheme): set `lease = attempts + 1` in `flow::try_claim` (flow.mutants' last entry), then

```
$ FLOW_KEY=test-key kio test app.kio --grants test.grants --filter db_equals_model --cases 3000 --seed 2
ok   tests::db_equals_model_and_nothing_is_stranded  (3000 cases compiled; seed 2)
$ FLOW_KEY=test-key kio test app.kio --grants test.grants --filter a_worker_that
FAIL tests::a_worker_that_lost_a_requeued_job_changes_nothing
  tests.kio:358:5: assertion failed: the old worker completed the requeued job
```

10 (tests and the root):

```
$ printf 'mod t;\nfn helper() -> Int { 1 }\nfn main() -> Int { helper() }\n' > a.kio
$ printf '#[test]\nfn x() { assert_eq(helper(), 1); }\n' > t.kio
$ kio test a.kio
t.kio:2:20: error: unknown function `t::helper`
  hint: a module cannot use the root's items; define it in this module or pass values as arguments
```

2, 3, 4, 5, 9: the lines named in the table, in this directory.
