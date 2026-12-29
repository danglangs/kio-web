# logstats

An access-log report over logs larger than memory (kiolang LIB83). logstats.kio reads every `*.log` under `logs` in 1 MB pieces with `Dir.read_range`, never a file whole, and writes `report.json` and `report.html`: per route the requests, 4xx and 5xx rates, p50/p95/p99 latency and bytes; requests per hour; the 10 slowest requests; bad lines counted, the first 5 shown with file, line and reason.

```
logs (:ro) ──> read_range, 1 MB at a time ──> lines (one split across pieces carried over)
                                                │ NDJSON or common log format, per file
                                                ▼
              per route: counts, bytes, a count per (route, ms); per hour; 10 slowest; bad lines
                                                │
out <── report.json, report.html (libs/template) ┘
```

| File | What it does |
|---|---|
| [logstats.kio](logstats.kio) | `fn main(logs: Dir, out: Dir) -> Result<Int, Str>`: the number of requests counted |
| [report.kio](report.kio) | reading in pieces, both line formats, the route normalizer, the fold, percentiles, the report as JSON and HTML |
| [reference.py](reference.py) | the same rules in Python, reading each file whole: test.sh's reference |
| [gen.py](gen.py) | seeded logs: `gen.py OUT BYTES [--seed N] [--format ndjson\|clf] [--bad N]`, every N-th line broken |

## Rules

- **Files**: every name ending `.log` under `logs`, subdirectories included, in `Dir.list`'s order (sorted by bytes, a directory as `name/`). Each file's format is set by its first non-empty line: `{` starts NDJSON, anything else is the common log format.
- **NDJSON**: an object with `ts` (ISO 8601, as `Str.parse_iso_utc` reads it), `method`, `path` (from `/`), `status` (100-599), `ms` and `bytes` (integers from 0).
- **Common log format**: `host ident user [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.0" 200 2326`, `-` for no bytes, optionally followed by the combined format's `"referer" "user agent"` (skipped; `\"` escapes a quote inside one), then by Apache's `%D` (microseconds, rounded down to ms). Without `%D` a request has no latency: it counts everywhere but percentiles and the slowest.
- **Lines**: split at `\n`, a `\r` before it dropped; a last line without `\n` counts. An empty line, one that is not UTF-8, one over 64 KB (never held whole) or one that breaks the rules above is a bad line.
- **Routes**: the path without query or fragment, each segment of ASCII digits or a UUID (8-4-4-4-12 hex) as `:id`: `/api/users/<uuid>/orders/7?x=1` is `/api/users/:id/orders/:id`; `/static/12.png` stays. Past 1,000 routes the rest count as `(other)`. Sorted by requests, then route.
- **Percentiles**: nearest rank. p50 of n requests is the smallest ms with at least ceil(50 n / 100) requests at or below it; so for p95 and p99. Exact, from a count per (route, ms): memory grows with distinct pairs, not with requests.
- **Hours**: UTC, `2026-11-20T12`. **Slowest**: by ms, ties in file and line order.

## Authority

```
$ kio check logstats.kio --grants logstats.grants
main              : logs list read_range, out write
report::log_files : logs list
report::read_all  : logs list read_range
report::read_file : logs read_range
```

The logs are read-only: `list` to find them, `read_range` to read them, never `read`. `out` is written, nothing else. test.sh checks the line, and checks that a `:ro` grant of `out` is refused.

## Run

```
mkdir -p out && kio run logstats.kio --grants logstats.grants              # 10, from testdata/logs
kio run logstats.kio --dir logs=/var/log/app:ro --dir out=out --fuel 100000000000 --io 300
```

Fuel is about 215 M a MB, so the default 10 G stops near 45 MB; `--io` (100 MB by default) must exceed the bytes read. Memory needs no flag: 200 MB runs in 4.2 MB, under `--memory 8` too.

## Tests

`kio test suite.kio --grants tests.grants`: 8 tests. The route normalizer (digits, UUIDs in either case, near misses, query and fragment); the percentile rule on counts; NDJSON, CLF and combined lines, each reason for a bad one (combined: a quoted referer and user agent, an escaped quote, then `%D`); the report on testdata/logs (a CRLF line, an empty line, bad lines of both formats, a non-UTF-8 line, no final line end, a `.txt` ignored); every piece size from 1 to 999 bytes giving the same result as 1 MB pieces; and lines over 64 KB at piece sizes around the cap.

`KIO=path/to/kio ./test.sh`: the check, the tests, the authority line and `out` refused on `:ro`. Then logstats.kio and reference.py on the same files, whose report.json must be equal (counts exact, percentiles by the rule above): testdata/logs, 1 KB of NDJSON beside 1 KB of CLF, and 10 MB of NDJSON (87,930 requests, 1,001 routes with `(other)`). `KIO_FULL=1` adds 200 MB of NDJSON (about 25 s more: gen.py 6 s, reference.py 14 s), run under the default `--memory` and required to peak under 16 MB. The logs are generated, never committed; `LOGSTATS_DATA=dir` keeps them between runs. 8 checks with `KIO_FULL=1`, 6 without.

## Size and cost

Code lines (no blanks or comments): report.kio 338 and its HTML template 38, logstats.kio 8, so **346** of kio. tests.kio 111, test.sh 61 lines, reference.py 198, gen.py 60.

Measured with kio 0.1.36 (Apple M3 Max), the run's own time from `--json`, Python 3 on the same files:

| | Fuel | Fuel a MB | kio | MB/s | reference.py | MB/s | Peak memory, kio / Python |
|---|---|---|---|---|---|---|---|
| 10 MB, 87,930 requests | 2.19 G | 219 M | 0.14 s | 71 | 0.68 s | 15 | 3.3 MB / 110 MB |
| 200 MB, 1,757,044 requests | 42.6 G | 213 M | 2.76 s | 72 | 14.1 s | 14 | 4.2 MB / 1.8 GB |

reference.py reads each file whole and keeps every latency; it is the rules' reference, not a tuned Python.

Where the fuel goes (10 MB, `--fuel-profile`): `Str.parse_json` 31%; the rest of `parse_ndjson` (six `get_*`, the tree freed) 26%; `add`, the fold, 29%, of which `route` 17% and map lookups 5%; finding line ends and slicing 4%.
