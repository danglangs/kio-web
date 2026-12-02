# agent-tools

Five tools an AI agent calls over MCP, built from kiolang's libraries (LIB37), written from kio's public docs and libs/ only. Each tool is one kio program with its own grants file: it can reach what its grants name and nothing else, and its authority is stated to the agent in the tool's description.

```
agent ──MCP (stdio JSON-RPC)──> serve.py ──kio run <tool>.kio --grants <tool>.grants --value args=<json> --json──> result
   └──────────MCP──────────> kio mcp (kio_primer, kio_check: the agent checks code it writes)
```

`kio mcp` has no tool that runs a program: grants are the operator's decision. So the operator runs [serve.py](serve.py) (118 lines of Python, no dependencies), which serves the tools listed in [tools.json](tools.json). At startup it binds each tool's grants with `kio check --grants` and refuses to start if one does not bind; each call is one `kio run`, the agent's arguments passed as one `--value` ([FRICTION.md](FRICTION.md) 1-2).

## Tools

| Tool | Program | Library | Authority (`kio check`) | Grants |
|---|---|---|---|---|
| `csv_query` | [query.kio](query.kio) | csv | `data list read, args get` | `--dir data=data:ro` |
| `json_validate` | [validate.kio](validate.kio) | jsonschema | `schemas list read, args get` | `--dir schemas=schemas:ro` |
| `markdown_render` | [render.kio](render.kio) | markdown | `args get` | none |
| `file_diff` | [filediff.kio](filediff.kio) | diff | `files read, args get` | `--dir files=files:ro` |
| `cron_next` | [schedule.kio](schedule.kio) | cron | `now now_ms, args get` | `--clock now` |

Every tool also takes `args: Value`, its arguments as one JSON object, and reads it once. No tool can write, reach the network, or read outside its one directory: none of them takes a writable `Dir` or an `Http`, and the host refuses `..`, absolute paths and symlinks out of a granted directory.

- **csv_query** `{"file": "sales.csv", "where": [{"column": "region", "op": "eq", "value": "EU"}], "columns": ["id", "amount"], "limit": 100}`: the matching rows (all filters must hold), `matched` and `truncated`. Ops `eq`, `ne`, `contains`, and `lt`, `le`, `gt`, `ge` on numbers; `eq`/`ne` compare numbers when `value` is one (`12` matches `12.0`). Without `file`, the `.csv` files in `data/`.
- **json_validate** `{"schema": "order.schema.json", "document": {..}}`: `valid` and every error as `{path, message, schema_path}`, a missing property at its own path (`/replicas`). The schemas are the operator's, in `schemas/`; one the library cannot honour (`format: email`, `$ref`, a typo) is an error, never a pass. Without `schema`, the schemas.
- **markdown_render** `{"markdown": ".."}`: `html`, every text and attribute escaped, raw HTML shown as text, links only for `http`, `https` and `mailto`.
- **file_diff** `{"a": "v1/app.toml", "b": "v2/app.toml", "context": 3, "max_edits": 1000}`: `diff` as `diff -u` writes it (the paths as labels) and `same`; past `max_edits` changed lines, an error instead of the fuel.
- **cron_next** `{"cron": "*/15 9-17 * * MON-FRI", "count": 5, "after": "2026-12-01T08:00:00Z"}`: `next`, the fire times in UTC; from the clock without `after`.

A wrong call is an error that names the argument and the fix (`sales.csv: no column `price`; the columns are id, date, region, product, units, amount`, ``unknown op `like`; use eq, ne, contains, lt, le, gt or ge``, a cron error at its byte with libs/cron's hint), returned as an MCP tool error (`isError: true`) so the agent can correct the call.

## Use it

```json
{ "mcpServers": { "kio-tools": { "command": "python3", "args": ["/path/to/kio-web/examples/agent-tools/serve.py", "--audit", "/var/log/kio-tools.jsonl"], "env": { "KIO": "kio" } } } }
```

Each tool runs alone too: `kio run query.kio --grants query.grants --value args='{"file": "sales.csv"}'`. To serve your own data, change the paths in the grants files; to add a tool, a program, a grants file and an entry in tools.json.

## What the operator sees

- **Before:** `tools/list` shows each tool's authority line and grants (`Authority: data list read, args get; granted: --dir data=data:ro.`), computed by `kio check` at startup, not written by hand.
- **During:** with `--audit`, every call each tool makes on a grant is a line in the audit log; a refused one says so (`{"cap":"files","method":"read","arg":"../filediff.grants","result":"invalid-path"}`).
- **Limits:** each call runs under `--timeout 5 --memory 64` (the grants files) and kio's default fuel; arguments over 4 KB are refused by serve.py before kio (kio's `--value` limit).

## Tests

`./test.sh` (KIO=path/to/kio), 13 checks and an 80-check MCP session:

- each tool checks against its grants with the authority above; a grant it does not take is refused (`render` handed `--dir data`, exit 1);
- `kio test <tool>.kio --grants tests.grants` for every tool and for tool.kio: 25 tests (tool.kio's 2 also run under each tool), one a property (no tag reaches markdown_render's output that the renderer did not write, over 100 generated texts);
- [mcp_session.py](mcp_session.py), a Python MCP client over stdio: through `kio mcp`, `kio_check` on each tool's source gives the authority above, and a version of render.kio that also takes an `Http` shows `net get`; through serve.py, `tools/list`, every tool called with its result checked (file_diff's output against the system's `diff -U1`), the host refusing a path out of a granted directory (`../filediff.grants`, `../../vendor/x.csv`) and the audit log recording exactly those two refusals and only reads, a schema the library cannot honour, arguments over 4 KB, and an unknown tool (`shell`) as a JSON-RPC error.

## Size and cost

| | Lines |
|---|---|
| Tools: query 107, validate 34, render 20, filediff 33, schedule 31, shared tool.kio 55 | 280 kio |
| Their tests | 206 kio |
| Libraries used (csv 263, jsonschema 995, markdown 953, diff 330, cron 434) | 2,975 kio |
| serve.py, mcp_session.py, tools.json | 118, 168, 75 |

About 1:10 tool code to library code. A call costs 40-70 ms wall (a `kio run`: compile and start) and 0.13-1.3M fuel: cron_next 127K, file_diff 263K, csv_query on sales.csv 284K, json_validate of an order 466K, markdown_render of 1 KB 1.3M.

## Files

`data/` (two CSV datasets), `schemas/` (an order, a deploy config, and a schema the library refuses), `files/v1`, `files/v2` (versions to compare), `*.grants` (one per tool, and tests.grants), `kio.deps` (the five vendored libraries, pinned).
