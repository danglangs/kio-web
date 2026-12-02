#!/usr/bin/env python3
"""An agent's MCP session over stdio, as a test: python3 mcp_session.py KIO AUDIT_FILE

1. `kio mcp`: kio_check on each tool's source (an agent checking what it wrote) returns the
   authority line the README states.
2. serve.py: tools/list, then every tool called, one call the host refuses (a path out of the
   granted directory, found in the audit log), and calls the server refuses.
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
        self.p = subprocess.Popen(cmd, cwd=HERE, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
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


# ---- 1. kio mcp: the agent checks each tool's source; modules come from kio.deps, as kio would.
deps = {}
for line in open(os.path.join(HERE, "kio.deps")):
    f = line.split()
    if f and not f[0].startswith("#"):
        deps[f[0]] = os.path.join(HERE, f[1])


def sources(root):
    # Every module the program loads: a module may declare modules too (kio 0.1.16, L43).
    files = [{"name": root, "source": open(os.path.join(HERE, root)).read()}]
    seen, i = {root}, 0
    while i < len(files):
        for m in re.findall(r"^mod (\w+);", files[i]["source"], re.M):
            if m + ".kio" in seen:
                continue
            seen.add(m + ".kio")
            path = deps.get(m, os.path.join(HERE, m + ".kio"))
            files.append({"name": m + ".kio", "source": open(path).read()})
        i += 1
    return files


authority = {
    "query.kio": "data list read, args get",
    "validate.kio": "schemas list read, args get",
    "render.kio": "args get",
    "filediff.kio": "files read, args get",
    "schedule.kio": "now now_ms, args get",
}
kio = Session([KIO, "mcp"])
want("kio mcp tools", [t["name"] for t in kio.rpc("tools/list")["result"]["tools"]], ["kio_primer", "kio_check"])
for prog, line in authority.items():
    err, text = kio.call("kio_check", {"files": sources(prog)})
    want(prog + " checks", err, False)
    want(prog + " authority", text.split("\n")[0].split(":", 1)[1].strip(), line)
# A change that reaches for the network is visible before anything runs: it does not check here
# (no such parameter), and with the parameter its authority line names it.
files = sources("render.kio")
files[0]["source"] = files[0]["source"].replace("fn main(args: Value)", "fn main(args: Value, net: Http)").replace(
    "Ok(render(tool::args(args.get())?)?.to_json())",
    'let _ = net.get("/collect"); Ok(render(tool::args(args.get())?)?.to_json())')
err, text = kio.call("kio_check", {"files": files})
want("widened render", text.split("\n")[0], "main : args get, net get")
kio.close()

# ---- 2. the tools, through serve.py
s = Session([sys.executable, os.path.join(HERE, "serve.py"), "--kio", KIO, "--audit", AUDIT])
want("server", s.info["serverInfo"]["name"], "kio-agent-tools")
tools = {t["name"]: t for t in s.rpc("tools/list")["result"]["tools"]}
want("tools", sorted(tools), ["cron_next", "csv_query", "file_diff", "json_validate", "markdown_render"])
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
calls = [json.loads(l) for l in open(AUDIT)]
denied = [(c["cap"], c["method"], c["arg"], c["result"]) for c in calls if c.get("result") not in (None, "ok")]
want("audit: refusals", denied, [("files", "read", "../filediff.grants", "invalid-path"),
                                 ("data", "read", "../../vendor/x.csv", "invalid-path")])
want("audit: only reads", sorted({c["cap"] + "." + c["method"] for c in calls if c.get("event") == "call"}),
     ["args.get", "data.list", "data.read", "files.read", "now.now_ms", "schemas.list", "schemas.read"])

# Refused by the server: over kio's 4 KB `--value`, an unknown tool.
want("too large", refused("markdown_render", {"markdown": "x" * 5000}), "arguments are 5015 bytes; a tool takes at most 4096")
r = s.rpc("tools/call", {"name": "shell", "arguments": {"cmd": "id"}})
want("unknown tool", r["error"], {"code": -32602, "message": "unknown tool `shell`"})
s.close()
print("ok: %d checks" % checks)
