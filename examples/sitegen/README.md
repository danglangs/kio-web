# sitegen

kio's website built by a kio program (kiolang LIB80), as kiolang's `site/build.py --no-playground` builds it, from kio's public docs and libs/ only. sitegen.kio renders the seven pages with libs/markdown, gives each heading GitHub's anchor, rewrites relative links, wraps each page in site/template.html through libs/template, copies the stylesheet and the mascot, and checks that every relative link and `#anchor` resolves. A broken one fails the run, listing each, and nothing is written.

```
repo (:ro) ──> site/index.md, docs/*.md, README.md ──> markdown::to_html, anchors, links
               site/template.html ──> template::render_map ──> 7 pages, in memory
                                                                  │ every href, src and #anchor checked
out <── 7 pages, style.css, assets/kio-unicorn.svg <──────────────┘ only if all resolve
```

| File | What it does |
|---|---|
| [sitegen.kio](sitegen.kio) | `fn main(repo: Dir, out: Dir) -> Result<Int, Str>`: the number of pages written |
| [site.kio](site.kio) | the pages, the body (libs/markdown with heading ids and raw HTML, a `#` link in each heading), `resolve`, the layout and the link check; no capability |

## Rules

- **Pages**: build.py's PAGES less the playground: site/index.md (links relative to the repo root), docs/first-job.md, review-a-change.md, guide.md, language.md, primer.md and README.md, to `index.html`, `first-job.html` and so on. The nav lists the seven, the current one `aria-current=page`.
- **Anchors**: each heading gets libs/markdown's GitHub id (`to_html_with`'s `ids`: its text as rendered, lowercased, everything but letters and digits of any script, `_`, `-` and spaces dropped, spaces to `-`; a repeat on the page gets `-1`, `-2`) and a `#` link to it, as build.py writes them.
- **Links**: a link with a scheme, or one that starts with `#`, stays as it is; a page goes to its `.html` with the anchor kept; the mascot goes to its copy; any other repo file or directory goes to GitHub (`blob` or `tree`). A link to a missing file fails the run: `docs/guide.md: link to missing file: no-such.md (from docs/)`.
- **Raw HTML**: the repo's own docs are trusted, so libs/markdown's `raw_html` passes CommonMark's HTML blocks and inline raw HTML through (the hero, the README's logo, language.md's `<a id="init"></a>`), their `src` and `href` resolved. An HTML comment ends at its `-->` and passes through.
- **Layout**: site/template.html is Python `string.Template` (`$title`); each `$name` is read as libs/template's raw `{{{name}}}`, which inserts values the way `substitute` does.
- **Check**: every `href` and `src` in the seven pages, the layout's included, is checked against the output: the pages, style.css and assets/. Lines are build.py's: `guide.html: #no-such-anchor (no #no-such-anchor)`, `guide.html: gone.html (no file)`. The check runs on the pages in memory, before any write, so a failed run leaves `out` as it was.

## Authority

```
$ kio check sitegen.kio --grants sitegen.grants
main : repo exists list read, out create_dir write
kind : repo exists list
text : repo read
```

The repo is read-only: `read` for the sources, `exists` and `list` to tell a linked file from a directory. `out` is the only thing written. test.sh checks the line, and checks that a `:ro` grant of `out` is refused.

## Run

```
mkdir -p out && kio run sitegen.kio --grants sitegen.grants      # 7
```

[sitegen.grants](sitegen.grants): `--dir repo=testdata/repo:ro --dir out=out`. Use `--dir repo=path/to/kiolang:ro` for the live repo.

testdata/repo is a copy of kiolang at 5859fad: the seven pages, site/template.html, site/style.css, docs/assets/kio-unicorn.svg and site/build.py. It also holds empty stand-ins for the 25 other repo paths the pages link to, so `resolve` finds them in both builds.

## Compared with build.py

test.sh builds testdata/repo with both programs. [compare.py](compare.py) then checks that both write the same files, and that each page has the same anchors, the same links and the same tables (as many, each with as many rows). On the copy and on kiolang itself, all seven pages match: 113 anchors, 304 distinct links, 35 tables of 307 rows, the same count of each per page.

The rendering differs where libs/markdown and build.py's Markdown subset differ. Neither is changed here:

| Where | build.py | sitegen (libs/markdown) |
|---|---|---|
| tables (35 in the seven pages, 307 rows; GFM's, as cmark-gfm renders them, since LIB81) | `<table>`, cells split at every unescaped `\|` | `<table>`, the same rows and cells, but: a row of more cells than the header loses the extra ones (primer.md in the copy: `` `move \|\| client` ``, an unescaped `\|\|` in a code span, which kiolang now escapes), emphasis in cells as below |
| language.md: the code blocks after `<!-- reserved-names -->` and `<!-- clause-reserved-names -->` | dropped: its comment runs to the next blank line | rendered (CommonMark: the comment ends at `-->`) |
| HTML comments (4 in the seven pages) | dropped | passed through |
| language.md: the paragraph opening `<a id="init"></a>` | passed through raw, its backticks literal | Markdown, with the anchor |
| a code span holding backticks (3 in guide.md) | mispaired: text and code swapped from there to the line's end | CommonMark's pairing |
| `*n*`, `_x_` (3 in language.md) | as written | `<em>` |
| `"` and `'` in text | as written | `&quot;`, `&#39;` (the same characters on screen) |
| fenced code | `</code></pre>` right after the last line | a line end before `</code></pre>` (CommonMark's layout) |
| block layout | blocks joined by one line end | libs/markdown's (`</li>\n</ul>`) |

## Tests

`kio test suite.kio`: 8 tests. They cover ids and `#` links on headings, a repeat in a list item, none in code (libs/markdown's tests cover the slugs); raw HTML blocks, comments, inline tags and an explicit anchor; `resolve` against build.py's cases (schemes, `#`, pages, `../`, the mascot, `blob` and `tree`, missing files, paths outside the repo); `rewrite` over Markdown and raw links, escaped once; the layout (`$name`, `${name}`, `$$`, a bare `$`); and the link check (a missing file, a missing anchor on the page and on another page, comments, quoting, an anchor on a file that is not a page).

`KIO=path/to/kio ./test.sh`: the check, the tests, the authority line and `out` refused on `:ro`. Then both builds of a copy, compare.py, the 35 tables in kio's pages, and a rerun into the same `out`. Then four planted breaks in guide.md, each of which fails with its line and writes nothing: a missing file, a missing anchor, a missing anchor on first-job.html, and two at once, both listed. 19 checks.

## Size and cost

Code lines (no blanks or comments): site.kio 234 (374 before LIB82), sitegen.kio 51, so **285** of app. tests.kio 96, test.sh 57 lines, compare.py 52.

Measured with kio 0.1.35 (Apple M3 Max) on testdata/repo (383 KB of Markdown), before LIB81's tables:

| | Fuel | Wall time |
|---|---|---|
| `kio run sitegen.kio` | 141.7 M (of `kio run`'s 10 G) | 0.10-0.11 s (the run itself 15 ms) |
| `python3 site/build.py --no-playground` | | 0.06 s |

Where the fuel goes: `markdown::to_html` 69.6 M (49%), the link check 21.8 M (15%), `markdown::headings` 16.1 M (11%; it parses the blocks a second time to find the headings), raw-HTML splitting 7.6 M, link rewriting 7.6 M, anchors 5.5 M. A first version cut `html.slice(0, j)` at every attribute to test what came before it, which was quadratic and cost 215.6 M. With tables (LIB81) the run is 156.2 M (+10%): `to_html` renders 35 tables of cells where it wrote paragraphs (+8% on its own), and the pages it hands to the link check are larger; wall time unchanged. With LIB82 it is 126.0 M (-19%): libs/markdown's heading ids and raw HTML replace `markdown::headings`' second parse, the raw-HTML splitting and the anchor patching; `to_html_with` 77.1 M, the `#` links (`anchor_links`) 7.8 M.
