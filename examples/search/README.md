# search

Full-text search over a folder of Markdown (kiolang LIB77), written from kio's public docs and libs/ only. index.kio splits each `.md` file into sections at the headings libs/markdown renders (`markdown::headings`) and stores each section's terms and counts in SQLite (schema through libs/sqlmigrate); a rerun reindexes only the files whose SHA-256 changed. site.kio serves the 10 best sections by BM25 for a query, with the terms marked in a snippet, as a page (libs/template) or as JSON, routed by libs/router, one access line per request (libs/log).

```
docs/**/*.md ──> index.kio ──> files, sections, postings (search.db)
                 (docs :ro)        │
                                   v  read-only
client ── GET /?q=capability+grant ──> site.kio ── the page, 10 sections, terms marked
       ── GET /api?q=fuel ──────────>  (--listen)  ── the same as JSON
```

| Program | Libraries | What it does |
|---|---|---|
| [index.kio](index.kio) | sqlmigrate, markdown | `fn main(docs: Dir, db: Db) -> Result<Int, Str>`: the number of files indexed or dropped ([search.kio](search.kio) `index_all`) |
| [site.kio](site.kio) | router, template, log, sqlmigrate (url under router, markdown under search) | the page and the API ([pages.kio](pages.kio)); conf/page.html parsed once in `init` |

## Rules

- **Terms**: each word lowercased, no stemming. A word is a run of ASCII letters and digits and non-ASCII characters, except U+0080-U+00BF and U+2000-U+2FFF (punctuation, symbols, arrows, box drawing), so `café` and `straße` are words and `a→b` is two. kio has no Unicode character classes, so those two blocks stand in for "not alphanumeric": `µs` is `s`.
- **Sections**: a heading and the text up to the next, the headings being those libs/markdown renders as `<h1>`-`<h6>` (`markdown::headings`, kiolang LIB79: ATX and setext, in quotes and list items too, never in code), so the split and a rendered page cannot disagree; a heading's text is as written, its closing `#`s dropped; text before the first heading is a section named by the file's path, left out when blank. A section's terms are its heading's and its body's.
- **Queries**: up to 8 distinct terms, all required; a 9th is a 400 naming the count.
- **Ranking**: BM25 with k1 1.2, b 0.75 and Lucene's idf, `ln((N - df + 0.5) / (df + 0.5) + 1)`, never negative; ties by path, then order in the file. kio has no `ln` (nor SQLite's math functions), so search.kio has one (the atanh series, to 1e-12 of Python's `math.log`, a contract `x > 0`). The sum is computed in SQL over the matching postings, `ORDER BY score DESC LIMIT 10`, so a query's fuel does not grow with how many sections match; `search::bm25` is the same formula in kio, and the tests check the two agree with a hand computation.
- **Snippets**: about 160 bytes around the place where the most distinct query terms fall together (40 bytes of context before), cut words dropped, `…` at a cut, every term marked `<mark>`, the rest escaped. The terms are found with `find_from` in a lowercased copy of the body stored at index time (`to_lowercase` costs about 50 fuel a byte, and one section of guide.md is 43 KB).
- **Reindexing**: a file is read and hashed on every run; one whose hash matches its row is skipped, a changed or new one is replaced in one transaction (its postings, sections and file row), one that is gone is dropped. `Dir` has no modification time, so an unchanged file still costs its read and hash.

| Route | Answer |
|---|---|
| `GET /?q=..` | the page: a search box, up to 10 sections (heading, path, snippet); "No section holds every term."; a 400 page for a bad query |
| `GET /api?q=..` | `{"q", "terms", "hits": [{"path", "heading", "score", "snippet"}]}`, `snippet` HTML with `<mark>`; 400 without `q` or for a bad query |
| anything else | 404, 405 with `allow`, 503 before index.kio has run |

## Authority

`kio check` of each program (the `dep` lines and functions without capabilities left out):

```
$ kio check index.kio --grants index.grants
main                   : docs list read, db query transaction
search::index_all      : docs list read, db query transaction
search::markdown_files : docs list
search::store          : db transaction
sqlmigrate::migrate    : db query transaction
...
$ kio check site.kio --grants site.grants
init                   : conf read
main                   : req body header_names header_values method target, res send, db query, out write
pages::handle          : db query
search::search         : db query
search::ready          : db query
...
```

Read together: index.kio reads the docs (`:ro`) and is the only writer, every write a `transaction`; the site reads `conf` only in `init` and the index only by `query`, so its grant is `--db db=search.db:ro` and the host refuses it any write. test.sh checks both lines and that index.kio is refused on a `:ro` database.

## Run

```
kio run index.kio --grants index.grants      # 48 the first time, then 0 until a file changes
kio run site.kio --grants site.grants        # http://127.0.0.1:8080/?q=capability+grant
```

[index.grants](index.grants): `--dir docs=testdata/docs:ro --db db=search.db`. [site.grants](site.grants): `--dir conf=conf:ro --db db=search.db:ro --log out=server.log --listen 127.0.0.1:8080`.

testdata/docs is a copy of kiolang's docs/ at 0.1.34 (936609c) without the task lists, open_questions.md, status.md and upgrading.md: 48 files, 1.1 MB, one subdirectory deep.

## Tests

`kio test suite.kio --grants tests.grants`: 12 tests, one a property. Terms (case, separators, non-ASCII, byte spans) and a property that no term holds an ASCII separator; query rules (dedupe, 8 terms, empty); sections (levels, fences, `#hashtag`, a preamble, setext, an item, indented code); `ln` against `math.log`; BM25 on a hand-computed example (three sections, lengths 4, 6 and 2), and the same scores from `search` in SQL; reindexing touches only changed and removed files; snippets (the densest window, escaping, marks, no hit); the page and the API through `pages::handle` (marks, 400s, 404, 503 before indexing, the query escaped).

`KIO=path/to/kio ./test.sh`: the checks, tests and authority lines, then index.kio over a copy of testdata/docs (48, a rerun 0, one changed file 1 with one `transaction` in the audit log) and site.kio on the read-only index: `capability grant`'s top hit is proposals/cap-groups.md "What must survive", `fuel`'s top 3 include proposals/fuel-model.md, `contended`'s top hit is guide.md "Kv"; 10 hits ranked, marks, all terms required, the changed file found without a restart, the page, errors and access lines without the query. 27 checks.

`KIO=path/to/kio ./load.sh [N] [M]`: N clients sending M queries each at once (a mix of one to three terms, page and API); fails on any status but 200 (or the host's 503).

## Size and cost

Code lines (no blanks or comments): search.kio 271, pages.kio 54, the two mains 16, so **341** of app; tests.kio 149; test.sh 78 and load.sh 54 lines.

Measured with kio 0.1.34 on testdata/docs (446 sections, 175 K terms, 70,825 postings; search.db 7.5 MB):

| Run | Fuel |
|---|---|
| index.kio, the first time (48 files) | 766 M (of `kio run`'s 10 G; 742 M with the line scanner before LIB79, same kio) |
| index.kio, nothing changed | 88.5 M (mostly `sha256`, about 76 a byte) |
| index.kio, one file changed | 101 M |
| `init` (conf/page.html) | 414 K, once |
| a query: `capability grant`, `fuel`, `contended` | 1.82 M, 1.49 M, 1.67 M (of `--listen`'s 10 M) |
| a query of a common word (`the`) | 2.5 M |

Most of a query's fuel is its 10 snippets. Before the stored lowercase copy, `contended` (9 hits, one a 43 KB section) ran out of fuel at 10 M: lowercasing the bodies took 4.4 M of it, and splitting each whole body into words most of the rest.

`load.sh` (Apple M3 Max, 16 cores, every status 200): 16 clients x 50 requests, 1,271 requests/s, latency **p50 10.5 ms**, p95 26 ms; one client, p50 3.2 ms; fuel per request p50 1.67 M, max 2.97 M.
