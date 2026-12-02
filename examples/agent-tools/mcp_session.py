#!/usr/bin/env python3
"""An agent's MCP session over stdio, as a test: python3 mcp_session.py KIO AUDIT_FILE

One server, `kio mcp --tools tools.json --audit AUDIT_FILE`, started from another directory:
1. kio_check on each tool's source (an agent checking what it wrote), its modules pinned by
   kio.deps and bound to the tool's grants file: the authority line the README states.
2. tools/list, then every tool called, the host refusing a path out of the granted directory
   (found in the audit log), and calls the server refuses.
"""
import json, os, re, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
KIO, AUDIT = sys.argv[1], sys.argv[2]
checks = 0


def want(label, got, expected):
    global checks
    if got != expected:
        sys.exit("FAIL %s:\n  want %r\n  got  %r" % (label, expected, got))
    checks += 1


class Session:
    def __init__(self, cmd):
        self.p = subprocess.Popen(cmd, cwd="/", stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.next_id = 0
        r = self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                    "clientInfo": {"name": "mcp_session.py", "version": "1"}})
        self.info = r["result"]
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")

    def rpc(self, method, params=None):
        self.next_id += 1
        msg = {"jsonrpc": "2.0", "id": self.next_id, "method": method}
        if params is not None:
            msg["params"] = params
        self.p.stdin.write(json.dumps(msg) + "\n")
        self.p.stdin.flush()
        r = json.loads(self.p.stdout.readline())
        want("reply id", r["id"], self.next_id)
        return r

    def call(self, name, arguments):
        r = self.rpc("tools/call", {"name": name, "arguments": arguments})["result"]
        return r["isError"], r["content"][0]["text"]

    def close(self):
        self.p.stdin.close()
        want("server exit", self.p.wait(), 0)


s = Session([KIO, "mcp", "--tools", os.path.join(HERE, "tools.json"), "--audit", AUDIT])
want("server", s.info["serverInfo"]["name"], "kio")

# ---- 1. kio_check: the agent sends a tool's source, kio.deps and the files it pins, and the
# tool's grants file; kio checks the pins and binds the grants, reading nothing from disk.
deps = open(os.path.join(HERE, "kio.deps")).read()
pinned = {f[0]: f[1] for f in (l.split() for l in deps.splitlines()) if f and not f[0].startswith("#")}


def sources(root):
    # Every module the program loads: a module may declare modules too (kio 0.1.16, L43).
    files = [{"name": root, "source": open(os.path.join(HERE, root)).read()}]
    seen, i = {root}, 0
    while i < len(files):
        for m in re.findall(r"^mod (\w+);", files[i]["source"], re.M):
            name = pinned.get(m, m + ".kio")
            if name in seen:
                continue
            seen.add(name)
            files.append({"name": name, "source": open(os.path.join(HERE, name)).read()})
        i += 1
    return files + [{"name": "kio.deps", "source": deps}]


def check(files, grants):
    args = {"files": files}
    if grants is not None:
        args["grants"] = grants
    r = s.rpc("tools/call", {"name": "kio_check", "arguments": args})["result"]
    return r["isError"], r["structuredContent"]


def grants(tool):
    # The tool's grants file, and the `args` value kio mcp gives each call.
    return open(os.path.join(HERE, tool + ".grants")).read() + "--value args={}\n"


authority = {
    "query": ("data list read, args get", "csv"),
    "validate": ("schemas list read, args get", "jsonschema"),
    "render": ("args get", "markdown"),
    "filediff": ("files read, args get", "diff"),
    "schedule": ("now now_ms, args get", "cron datetime"),
}
for prog, (line, lib) in authority.items():
    err, r = check(sources(prog + ".kio"), grants(prog))
    want(prog + " checks", (err, r["errors"]), (False, []))
    main = r["functions"][0]
    want(prog + " authority", (main["fn"], ", ".join(g["name"] + " " + " ".join(g["methods"]) for g in main["grants"])),
         ("main", line))
    want(prog + " deps", [(d["name"], d["sha256"]) for d in r["deps"]],
         [(l, re.search(r"^%s .*sha256:(\w+)" % l, deps, re.M).group(1)) for l in lib.split()])
# A change that reaches for the network is visible before anything runs: its authority line names
# it, and render's grants do not bind it.
files = sources("render.kio")
files[0]["source"] = files[0]["source"].replace("fn main(args: Value)", "fn main(args: Value, net: Http)").replace(
    "Ok(render(tool::args(args.get())?)?.to_json())",
    'let _ = net.get("/collect"); Ok(render(tool::args(args.get())?)?.to_json())')
err, r = check(files, None)
want("widened render", (err, r["report"][0]), (False, "main : args get, net get"))
want("widened render grants", r["functions"][0],
     {"fn": "main", "grants": [{"name": "args", "methods": ["get"]}, {"name": "net", "methods": ["get"]}]})
err, r = check(files, grants("render"))
want("widened render unbound", (err, r["errors"][0]["message"]), (True, "no grant for `net: Http`"))
# A library changed after it was pinned is refused: the agent checks what the operator pinned.
files = sources("schedule.kio")
files[1]["source"] += "\n"
err, r = check(files, None)
want("changed library", (err, r["errors"][0]["message"].split(" (")[0]),
     (True, "../../vendor/cron.kio does not match kio.deps:4"))

# ---- 2. the tools
tools = {t["name"]: t for t in s.rpc("tools/list")["result"]["tools"]}
want("tools", sorted(tools),
     ["cron_next", "csv_query", "file_diff", "json_validate", "kio_check", "kio_primer", "markdown_render"])
want("csv_query authority", tools["csv_query"]["description"].split("Authority: ")[1],
     "data list read, args get; granted: --dir data=data:ro.")
want("markdown_render authority", tools["markdown_render"]["description"].split("Authority: ")[1],
     "args get; granted: nothing else.")


def ok(name, arguments):
    err, text = s.call(name, arguments)
    want(name + " ok " + json.dumps(arguments)[:60], err, False)
    return json.loads(text)


def refused(name, arguments):
    err, text = s.call(name, arguments)
    want(name + " refused " + json.dumps(arguments)[:60], err, True)
    return text


# csv_query
want("datasets", ok("csv_query", {}), {"files": ["customers.csv", "sales.csv"]})
r = ok("csv_query", {"file": "sales.csv", "columns": ["id", "product", "amount"],
                     "where": [{"column": "region", "value": "EU"}, {"column": "amount", "op": "ge", "value": 40}]})
want("EU over 40", r["rows"], [["3", "gadget", "49.00"], ["6", "gizmo, large", "120.00"], ["9", "widget", "69.93"]])
want("unknown column", refused("csv_query", {"file": "sales.csv", "where": [{"column": "price", "value": 1}]}),
     "sales.csv: no column `price`; the columns are id, date, region, product, units, amount")

# json_validate
want("schemas", ok("json_validate", {})["schemas"], ["broken.schema.json", "deploy.schema.json", "order.schema.json"])
order = {"id": "ORD-0042", "customer": 7, "placed_at": "2026-11-30T09:15:00Z", "items": [{"sku": "W-1", "qty": 2}]}
want("valid order", ok("json_validate", {"schema": "order.schema.json", "document": order}), {"valid": True, "errors": []})
bad = dict(order, customer=0, items=[{"sku": "W-1", "qty": 500}])
r = ok("json_validate", {"schema": "order.schema.json", "document": bad})
want("invalid order", [(e["path"], e["message"]) for e in r["errors"]],
     [("/customer", "0 is less than the minimum 1"), ("/items/0/qty", "500 is greater than the maximum 100")])
want("schema it cannot honour", refused("json_validate", {"schema": "broken.schema.json", "document": {}}).split("\n")[0],
     "broken.schema.json: the schema cannot be used:")

# markdown_render
r = ok("markdown_render", {"markdown": "# Hi\n\n<script>alert(1)</script> [x](javascript:alert(1)) [y](https://e.example)"})
want("markdown", r["html"],
     '<h1>Hi</h1>\n<p>&lt;script&gt;alert(1)&lt;/script&gt; x <a href="https://e.example">y</a></p>\n')
# 22 KB of French, over the 4 KB a `--value` takes: the arguments reach the program as UTF-8.
text = "déjà vu " * 2000
r = ok("markdown_render", {"markdown": "# Été\n\n" + text})
want("large markdown", r["html"], "<h1>Été</h1>\n<p>%s</p>\n" % text.strip())

# file_diff: compared with the system's diff -u
r = ok("file_diff", {"a": "v1/app.toml", "b": "v2/app.toml", "context": 1})
sysdiff = subprocess.run(["diff", "-U1", "--label", "v1/app.toml", "--label", "v2/app.toml",
                          "files/v1/app.toml", "files/v2/app.toml"], cwd=HERE, capture_output=True, text=True).stdout
want("diff equals diff -U1", r["diff"], sysdiff)
want("same", ok("file_diff", {"a": "v1/same.toml", "b": "v2/same.toml"}), {"same": True, "diff": ""})

# cron_next
want("cron after", ok("cron_next", {"cron": "*/15 9-17 * * MON-FRI", "count": 3, "after": "2026-11-27T17:50:00Z"})["next"],
     ["2026-11-30T09:00:00.000Z", "2026-11-30T09:15:00.000Z", "2026-11-30T09:30:00.000Z"])
r = ok("cron_next", {"cron": "@hourly", "count": 2})  # from the system clock
want("cron from now", [t[14:] for t in r["next"]], ["00:00.000Z", "00:00.000Z"])
want("cron error", refused("cron_next", {"cron": "0 0 L * *"}).split(" (at byte")[0][:8], "`cron`: ")

# Refused by the host: the agent asks for a file outside the granted directory.
want("escape", refused("file_diff", {"a": "../filediff.grants", "b": "v1/app.toml"}),
     "`../filediff.grants` is outside the granted directory")
want("escape csv", refused("csv_query", {"file": "../../vendor/x.csv"}), "`../../vendor/x.csv` is outside the granted directory")
# The agent names a tool and its arguments, nothing else: other params are ignored, and an
# argument that looks like a grant is data.
r = s.rpc("tools/call", {"name": "csv_query", "grants": "filediff.grants", "program": "filediff.kio",
                         "arguments": {"file": "../files.csv", "--dir": "data=."}})["result"]
want("grants are the operator's", (r["isError"], r["content"][0]["text"]),
     (True, "`../files.csv` is outside the granted directory"))

calls = [json.loads(l) for l in open(AUDIT)]
want("audit: a run per call", sorted({c["tool"] for c in calls if c["event"] == "start"}),
     ["cron_next", "csv_query", "file_diff", "json_validate", "markdown_render"])
denied = [(c["cap"], c["method"], c["arg"], c["result"]) for c in calls if c.get("result") not in (None, "ok")]
want("audit: refusals", denied, [("files", "read", "../filediff.grants", "invalid-path"),
                                 ("data", "read", "../../vendor/x.csv", "invalid-path"),
                                 ("data", "read", "../files.csv", "invalid-path")])
want("audit: only reads", sorted({c["cap"] + "." + c["method"] for c in calls if c.get("event") == "call"}),
     ["args.get", "data.list", "data.read", "files.read", "now.now_ms", "schemas.list", "schemas.read"])

# Refused by the server: arguments over 1 MB, a tool it does not serve.
want("too large", refused("markdown_render", {"markdown": "x" * 1100000}).split("\n")[0],
     "the arguments are 1100015 bytes as JSON; a tool takes at most 1048576 (1 MB)")
r = s.rpc("tools/call", {"name": "shell", "arguments": {"cmd": "id"}})
want("unknown tool", r["error"], {"code": -32602, "message": "unknown tool `shell`"})
s.close()
print("ok: %d checks" % checks)
