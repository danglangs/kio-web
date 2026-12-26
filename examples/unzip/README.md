# unzip

A zip reader and DEFLATE decoder in kio (kiolang LIB84), with no library: the central directory and RFC 1951 (stored, fixed and dynamic Huffman blocks) are the app's own; CRC-32 is kio's `Bytes.crc32`. `unzip.kio` extracts the zip `name` from `archive` into `out`, or with `mode` `list` lists it.

```
archive (:ro) ──> end record, found from the end ──> central directory ──> every entry checked
                                                                            │ names, encryption,
                                                                            │ method, sizes
                                                                            ▼
out <── write (parent dirs first) <── CRC-32 and size checked <── inflate <── local header, data
```

| File | What it does |
|---|---|
| [unzip.kio](unzip.kio) | `fn main(archive: Dir, out: Dir, name: Value, mode: Value) -> Result<Str, Str>`: `N files, B bytes`, or the listing |
| [zip.kio](zip.kio) | the end record and central directory, the checks on each entry, an entry's bytes |
| [inflate.kio](inflate.kio) | Huffman tables, `inflate` |
| [mkzips.py](mkzips.py) | the test zips: good ones from Python's `zipfile`, malformed ones written byte by byte |
| [compare.py](compare.py) | `zipfile.extractall` beside unzip.kio's output, byte for byte |

## Rules

- **Archive**: the end of central directory record is searched from the end, and must be followed by exactly its comment. ZIP64 (a ZIP64 locator, or a field at its 16- or 32-bit maximum) and multi-disk archives are refused. The central directory is read in one `read_range`, so at most 10 MB (about 100,000 entries of short names).
- **Checked before anything is written**, for every entry: the name (below), the name appearing once (`a` and `a/` are the same name) and no file's name used as a directory (`a`, then `a/b`), not encrypted, method stored (0) or deflate (8), a declared size of at most 64 MB (`MAX_ENTRY`: a zip bomb is refused by what it declares), a stored entry's two sizes equal, a directory without data. A name that is not UTF-8 refuses the archive (no CP437).
- **Names**: refused when empty, absolute, starting with a drive letter (`C:`), holding a backslash, a `..` part, an empty or `.` part (`a//b`, `./a`), or a control character. The `Dir` grant confines writes anyway (`..` and absolute paths are `InvalidPath`); the check names the entry and refuses before the first write.
- **Each entry** is read whole (in 8 MB pieces), inflated, and its size and CRC-32 compared with the central directory's before it is written; output past the declared size stops the decoder at once. So a damaged entry (truncated, a wrong CRC, a bad Huffman table, a distance before the start, a bomb that lies about its size) writes nothing of itself; the entries before it stay written.
- **Huffman tables**: an over-subscribed table is refused, an incomplete one too unless it has a single code (a block with one distance); literal/length symbols 286-287 and distance symbols 30-31 are refused when met.
- **Writing**: `create_dir` for each parent, once (one that exists is fine); `write`, which replaces a file already there. Directory entries make directories.
- **Listing** checks nothing first: each entry with size, compressed size, method, and why extracting would refuse it, control characters shown as `?`.

## Authority

```
$ kio check unzip.kio --grants unzip.grants
main      : archive read_range stat, out create_dir write, name get, mode get
zip::data : dir read_range
zip::open : dir read_range stat
zip::read : dir read_range
```

The archive is only read (`stat` for its size, `read_range` for the rest); `out` is only written, never read or listed. test.sh checks the line, and checks that a `:ro` grant of `out` is refused.

## Run

```
mkdir -p out && kio run unzip.kio --grants unzip.grants      # 2 files, 132 bytes, from testdata/hello.zip
kio run unzip.kio --dir archive=dl:ro --dir out=x --value name=site.zip --value mode=list
kio run unzip.kio --dir archive=dl:ro --dir out=x --value name=big.zip --value mode=extract --fuel 20000000000 --io 200
```

Fuel is about 165 M a MB of output (130 M on text-heavy archives of 1 MB), so the default 10 G stops near 60 MB; at the 64 MB cap pass `--fuel 20000000000`. `--io` (100 MB by default) counts the compressed bytes read plus the bytes written. About 3 host calls an entry: past about 3,000 entries raise `--calls`. A 50 MB entry peaks at 186 MB of memory (its compressed bytes and its output, held whole), under the default 256 MB.

## Tests

`kio test suite.kio --grants tests.grants`: 10 tests. CRC-32 known vectors and pieces at every split (a property); Huffman tables from lengths, over-subscribed, incomplete, a lone code, codes longer than the 10-bit lookup; a stored, a fixed and a dynamic block from zlib, and a stored block followed by a fixed one; each decoder error (truncated, block type 3, stored length check, past the declared size, short of it, a distance before the start, an over-subscribed code length code); the name check, and a property that no accepted name is absolute or has a `..` part; little-endian fields; testdata/hello.zip's central directory, a wrong CRC, a repeated name and a file used as a directory; and a property that any bytes inflate or give a message, never a runtime error or output past the declared size.

`KIO=path/to/kio ./test.sh`: the check, the tests, the authority line and `out` refused on `:ro`. Then mkzips.py's zips: stored, deflate levels 1, 6 and 9 of one tree (text, random bytes, zeros, runs, empty files, empty directories, unicode names, a deep path), 1,000 entries in 37 directories and an empty archive, each extracted and compared with `zipfile.extractall` byte for byte, directories included; the listing; and 16 malformed zips, each refused with its message and leaving only the files before the refused entry: cut in half, a truncated deflate stream, a wrong CRC, an over-subscribed code length code, no end-of-block code, a distance before the start, a declared 100 MB bomb, a bomb declaring 1,000 bytes that inflates to 10 MB, five zip-slip names, encrypted, bzip2 and ZIP64. `KIO_FULL=1` adds a 50 MB entry and times Python's zipfile and unzip on it. The zips are generated, never committed, except testdata/hello.zip (test.sh checks that mkzips.py makes it byte for byte); `UNZIP_DATA=dir` keeps them between runs. 44 checks with `KIO_FULL=1`, 43 without.

## Size and cost

Code lines (no blanks or comments): inflate.kio 266, zip.kio 134, unzip.kio 45, so **445** of kio. tests.kio 120, test.sh 96 lines, mkzips.py 172, compare.py 23.

Measured with kio 0.1.36 (Apple M3 Max): kio's own run time from `--json` (startup, about 80 ms, not counted), Python 3.13's zipfile (`extractall`, zlib in C) and Info-ZIP unzip 6.00 (a process) best of 5, on the same zips:

| Zip | Out | Fuel | Fuel a MB | kio | MB/s | zipfile | MB/s | unzip | MB/s |
|---|---|---|---|---|---|---|---|---|---|
| big.zip: 1 entry, 24.8 MB of deflate | 50 MB | 8.13 G | 163 M | 350 ms | 143 | 53 ms | 940 | 245 ms | 204 |
| deflate6.zip: 11 entries | 1.06 MB | 139 M | 131 M | 10.1 ms | 105 | 1.9 ms | 560 | 8.8 ms | 120 |
| many.zip: 1,000 entries | 1.49 MB | 607 M | 407 M | 253 ms | 5.9 | 73 ms | 20 | 135 ms | 11 |

On kio main after P29 (cheaper checked `+`/`-`, checks dropped where a range bounds them) big.zip takes 6.10 G fuel, 122 M a MB; deflate6.zip 117 M, many.zip 497 M. After P30 (an index check dropped where a length guard bounds it: `crc32` opens with `if t.len() < 256 { return -1; }`) big.zip takes 5.77 G, 115 M a MB; deflate6.zip 110 M, many.zip 488 M. With `Bytes.le_int` (L63) reading zip's fields, many.zip takes 483 M, was 488 M (a field about 70 fuel, was 760 with `slice`, `reverse` and `be_int`); big.zip and deflate6.zip are unchanged within 0.1%. The tables start from `[0].repeat(n)` (`List.repeat`, L64) instead of doubling with `extend`: many.zip 437 M, was 483 M (-9.5%); big.zip 5.73 G, was 5.77 G; deflate6.zip 109.9 M, was 110.4 M; times within noise (big.zip best of 5 352 against 364 ms). A match is one `out.extend_back(back, len)` (L65), an in-place copy that repeats when it overlaps, instead of `slice` and `extend` above 8 bytes and a `push` loop below: big.zip 4.63 G, was 5.73 G (-19%), 345 to 320 ms; deflate6.zip 65.4 M, was 109.9 M (-41%), 9.4 to 8.2 ms; many.zip 428 M, was 437 M (-2%), times within noise. With `le_int` and short `extend_back` inline in compiled code (kiolang P32) the decoder loads its bit buffer with `src.le_int(pos, 4)`, one bounds check where four indexed loads had four: big.zip 4.19 G, was 4.63 G (-9.4%), 323 to 281 ms; deflate6.zip 61.6 M, was 65.4 M (-5.8%); many.zip 413 M, was 428 M (-3.4%). CRC-32 is the built-in `out.crc32(0)` (kiolang L66, slicing by 8 in the runtime, about 8.4 fuel a byte) instead of a table loop in kio (36 a byte): big.zip 2.81 G, was 4.19 G (-33%), 285 to 195 ms; deflate6.zip 32.3 M, was 61.6 M (-48%), 8.0 to 5.9 ms; many.zip 371 M, was 413 M (-10%), times within noise. Where the fuel goes (big.zip, `--fuel-profile`, before L66): `inflate` 61% (literals about 165 fuel each; before `extend_back`, a copied byte about 45), `crc32` 31% (36 fuel a byte), building tables 2%. On many.zip each entry costs about 600 K fuel of tables and headers, and its three host calls most of the time. The decoder reads 4 bytes at once into its bit buffer (a checked `+` costs about 22 fuel, a bit operation 1 or 2: 220 to 167 fuel a literal), copies a match with `extend_back`, and checks each entry with `Bytes.crc32`.
