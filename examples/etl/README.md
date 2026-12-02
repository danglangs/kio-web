# etl

A nightly import built from kiolang's libraries (LIB33), written from kio's public docs and libs/ only. Each night a shop drops CSV exports into an inbox; the job validates every row against a JSON Schema, normalises its dates, replaces each table with the night's valid rows, and writes a report of what changed since the last night, rendered from a template. Settings are TOML, logs are structured, and the night is the clock's date, so a fixed `--clock` replays one.

```
conf/etl.toml, *.schema.json, report.html ──┐
inbox/<day>/customers.csv, orders.csv ──────┼─ import.kio (nightly) ──> customers, orders  ┐
                                            │    per source, one transaction: the table,   ├ etl.db
                                            │    the night's snapshot, rejects, run record ┘
                                            └──> reports/<day>.html (changes since the last snapshot), etl.log
migrate.kio (at deploy): the schema, the only CREATE
```

| Program | Libraries | What it does |
|---|---|---|
| [migrate.kio](migrate.kio) | sqlmigrate | applies [etl.kio](etl.kio)'s migrations: the two tables, snapshots, rejects, runs |
| [import.kio](import.kio) | config, csv, jsonschema, datetime, sqlmigrate, diff, template, log | one night ([night.kio](night.kio)): each source read, checked, loaded or refused; the report and the log |

## Design

- **A source** is a `[[sources]]` entry in [conf/etl.toml](conf/etl.toml): its file in the inbox (`{day}/customers.csv` by default, `{day}` the night's UTC date), its table, its JSON Schema in conf, its key column, the offset its timestamps assume when they have none, and how many rejects it tolerates. The schema's `properties` are the columns; a property with `format: date` is a date column, `format: date-time` a timestamp column; the table must have each of them (checked against `pragma_table_info` before anything is read, the error at the source's line in etl.toml). Table and column names must be `[a-z_][a-z0-9_]*`, since they are written into SQL.
- **A row** (libs/csv `parse_rows`, so each keeps its line, and a record with too many or too few fields rejects only its row) becomes a `Json` object: an empty field is left out, so `required` names it (`/id: missing required property ..`); a date column is normalised to `2026-01-05` (ISO, or `5/1/2026` read as `slash_dates` says: dmy, mdy or ymd, by libs/datetime `parse_date_order`) and a timestamp to UTC with milliseconds (a date and a time, as libs/datetime reads them; one without an offset is at the source's `assume_offset`, by `parse_with`; a bare date is refused); `integer`, `number` and `boolean` columns are typed. Then libs/jsonschema validates it. A row with any error is rejected with every error (`/signup_date: ..; /country: "AT" is not one of [..]`, `/cents: expected integer, got string "abc"`); a date that does not read has its own error, not the schema's `format` error too. A repeated key is rejected, the first kept.
- **A whole file is refused**, and its table left as it was, when it is missing, is not CSV, has a column the schema lacks or one named twice, has no valid rows (an empty export must not empty the table), or rejects more than `max_reject_pct` of its rows, or when a later night has already been loaded. The other sources still load. `main` is then `Err` (exit 1) with the same summary, so a scheduler sees it; the report is written either way.
- **Each source is one transaction**: `DELETE` the table, insert the night's rows (multi-row `INSERT`s of at most 4,096 parameters: a `transaction` takes 1,000 statements), store the night's snapshot, replace the night's rejects and run record. A refused source writes only its rejects and run record.
- **The snapshot** is the table as canonical CSV (columns in the table's order, rows by key, LF). The report compares it with the source's last snapshot before tonight: rows added, removed and changed by key, and a libs/diff unified diff (`diff_context` lines around each change). Past `diff_max_lines` changed lines it gives the counts alone, from the key counts; libs/diff would refuse too, but after counting lines, 14-27M fuel at 2,000 rows ([FRICTION.md](FRICTION.md) 7).
- **Replay.** The night is `now.now_ms()`'s UTC date. Rerunning a night with `--clock now=fixed:<that day>` reads the same inbox directory and compares with the same earlier snapshot, so it writes the same tables, the same report byte for byte and the same log lines (a test and test.sh). An earlier night than the last loaded is refused per source.
- **The report** is [conf/report.html](conf/report.html) through libs/template, escaped by default: a customer named `<script>` reaches the diff as `&lt;script&gt;`. Every value from the data is in element text, never in an attribute or URL.
- **The log** is libs/log, logfmt or JSON (`log_format`), with `job` and `day` on every line: `start`, a `warn` per rejected row with its line and errors, `loaded` with the counts or an `error` `refused` with the reason, `done`.

## Authority

`kio check` of each program (the `dep` lines, one per vendored library with its sha256, left out):

```
$ kio check import.kio
main                   : conf read, inbox read, db query transaction, reports write, now now_ms, out write
etl::load              : conf read
etl::load_schema       : conf read
etl::read_text         : d read
log::write             : out write
night::check_columns   : db query
night::import          : inbox read, db query transaction
night::logged          : out write
night::plan            : inbox read, db query
night::run             : conf read, inbox read, db query transaction, reports write, now now_ms, out write
night::say             : out write
sqlmigrate::is_current : db query

238 more use no capability, 80 are unreached (10 use a capability); --all lists every function
```

```
$ kio check migrate.kio
main                : db query transaction
sqlmigrate::applied : db query
sqlmigrate::migrate : db query transaction
sqlmigrate::plan    : db query
sqlmigrate::status  : db query

4 more use no capability, 288 are unreached (11 use a capability); --all lists every function
```

Read together: the import only reads `conf` and `inbox` (both granted `:ro`), so it can neither change its own settings nor touch an export; it writes the database only through `transaction` (never a bare `exec`), each source's writes all-or-nothing; `reports` is only ever written (`write`, not `read`, `list` or `remove`); it has no network, no randomness, and its only clock call is one `now_ms`. Of all its functions, only `night::import` writes the database, and only `night::plan` and `night::import` read the inbox. The libraries take nothing on their own: config, csv, jsonschema, datetime, diff and template use no capability; log writes only to the `Log` it is passed. migrate.kio holds the database alone. test.sh checks that the import on a `:ro` database is refused at startup and that the audit log shows calls on these capabilities only.

## Run

```
mkdir -p reports
kio run migrate.kio --db db=etl.db                                    # at deploy; a rerun is "up to date"
kio run import.kio --grants import.grants                             # nightly, after the exports land
kio run import.kio --grants import.grants --clock now=fixed:2026-01-06T02:00:00Z   # replay a night
```

[import.grants](import.grants) holds `--dir conf=conf:ro --dir inbox=inbox:ro --db db=etl.db --dir reports=reports --log out=etl.log` and `--clock now` (drop that line to give a fixed one on the command line). [inbox/](inbox) ships three nights: 2026-01-05 (a negative amount rejected), 2026-01-06 (a customer added, one removed, one changed, a bad date and country rejected, a duplicate order rejected, orders' local times read as `+01:00`), and 2026-01-07 (a customer named `<script>`; orders refused, 4 of 5 rows bad).

```
$ kio run import.kio --grants import.grants --clock now=fixed:2026-01-07T02:00:00Z   # after the two nights before
..
Err("2026-01-07: customers 6 loaded, 0 rejected (+1 -0 ~1 since 2026-01-06); orders refused: 4 of 5 rows rejected, over max_reject_pct 20; report 2026-01-07.html")
```

## Tests

`kio test suite.kio --grants tests.grants`: 18 tests, one a property (100 cases). suite.kio declares the modules; the tests are [tests.kio](tests.kio) ([FRICTION.md](FRICTION.md) 13). tests.grants grants `conf` and the shipped inbox read-only and a fixed clock per shipped night (`d5`, `d6`, `d7`); databases are `:memory:`.

- settings: the shipped file; eleven bad files, each error at its line and column (`etl.toml: line 6, column 18: `max_reject_pct` must be 0 to 100`); a schema that does not fit its source (key not required, `format: email`, no `properties`, a bad column name); `format` making a string a date, not an integer
- dates and timestamps: each accepted form, Feb 29, each refusal with its byte; an assumed offset, and none; a bare date as a timestamp refused
- rows: typing, empty fields left out, every error of a row in order, an unread date named once, a ragged record rejecting its row, header order free; a file sorted by key (numeric), duplicates rejected naming the first line, CRLF and quoted fields; whole-file refusals; the reject threshold at and past its edge; snapshots and their change counts
- property: any export of `(id, name)` rows: each loaded or rejected, keys distinct and ascending with the first kept, the snapshot reading back as exactly those rows (names with commas, quotes, CR and LF included), no changes against itself
- database: inserts chunked under 4,096 parameters (1,500 rows loaded); the table's columns checked and ordered; an unmigrated database refused with no report; the three shipped nights end to end (tables, timestamps in UTC, the refused night leaving orders as they were, snapshots, runs, rejects, the report escaped, a replay byte-identical, an earlier night refused); a missing export; counts only past `diff_max_lines`; the report's data and summary lines

Twelve hand mutants of the app (at LIB33: the reject threshold `>` as `>=`, keys sorted backwards, `assume_offset` ignored, the table not replaced, an earlier night allowed, duplicates kept, dmy read as mdy, `true` read as false, the diff taken against tonight's own snapshot, empty fields kept, a rerun keeping old rejects, columns dropped) each fail a test.

`KIO=path/to/kio ./test.sh` runs the checks and the tests, then the programs on a fresh database: 33 checks. migrate and its rerun; the import refused before migrating, with no report; the three nights on fixed clocks with their summaries and exit codes; the tables read back by Python's `sqlite3`; the report's diff equal to the system's `diff -U1` on the two snapshots read from the database, and the snapshot read back by Python's `csv`; the report escaped; log lines; a replay byte-identical; an earlier night refused; the audit log naming only the expected capability calls and nothing denied; and a night with `log_format = "json"` through a `:json` log, each line parsed by Python.

## Size

Code lines (no blanks or comments), from `grep -cvE '^\s*(//.*)?$'`:

| | Lines |
|---|---|
| app: etl.kio 272 (types and migrations 39, settings 66, schema to columns 39, dates 8, rows and files 76, values out 44), night.kio 180 (a source 114, the report and the log 66), two mains 26 (18 of them `mod` lines) | **478** |
| app tests: tests.kio, suite.kio | 298 |
| libraries vendored and loaded: config 705, csv 199, datetime 455, diff 282, jsonschema 866, log 204, sqlmigrate 152, template 231 | **3,094** |
| test.sh (lines) | 119 |

So about 1 line of app for 6.5 of library. At LIB33 the app was 526 lines; the LIB34 library APIs (csv `parse_rows` and `write_lf`, datetime `parse_date_order` and `parse_with`, jsonschema `format` and `property_path`, template's `{{#rejects.0}}`) took 48 of them, and the date and timestamp column lists out of etl.toml. Most of what is left is what the libraries leave to the caller: checking settings against each other, the CSV-to-typed-row step (CSV is text, a schema wants types), and the SQL for a bulk replace.

## Cost

A shipped night (a few rows each) is 3.5-4.0M fuel. At 2,000 customers and 2,000 orders: the first night 388M, a second with 1,600 changed customers and 1,600 changed orders 442M, about 100K a row, a quarter of a second of wall time (kio 0.1.15, libraries at kiolang 65dcd5a; 4-5% over the LIB33 app on the same exports, 368M and 425M, mostly libs/csv's `Map` per row). Of the second night, `etl::row` (typing, dates, jsonschema) is 43% (jsonschema 24%, its `format` checks included), counting changes 21% (re-parsing both snapshots with libs/csv), the snapshot 10%; the diff was skipped (over the cap). Before the diff was skipped past the cap and changes compared field lists rather than re-serialised rows, that night was 729M: 228M of it libs/diff reaching its cap only to refuse ([FRICTION.md](FRICTION.md) 7).

## Friction

[FRICTION.md](FRICTION.md): eleven library rows (csv's table without line numbers, jsonschema without `format` or `pattern`, libs/diff paying for a refused diff, ..), all closed by kiolang LIB34, and five kio rows. No library bug was found.
