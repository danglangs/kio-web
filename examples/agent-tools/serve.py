#!/usr/bin/env python3
"""An MCP server (stdio, JSON-RPC 2.0) serving the kio tools listed in tools.json.

`kio mcp` serves only kio_primer and kio_check: it has no tool that runs a program, since grants
are the operator's decision (kiolang README). This is that operator's side: each tool is one kio
program run with its own grants file, the agent's arguments passed as `--value args=<json>`.

    python3 serve.py [--kio PATH] [--audit FILE]

At startup every tool's grants are bound with `kio check --grants`; a tool that does not bind
stops the server, and each tool's authority line and grants are appended to its description,
so the agent (and whoever reads the session) sees what each tool can reach.
"""
import json, os, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
VALUE_MAX = 4096  # kio's `--value` limit, in bytes


def kio_json(cmd):
    p = subprocess.run(cmd, cwd=HERE, capture_output=True, text=True)
    try:
        return json.loads(p.stdout)
    except ValueError:  # kio itself failed (not a refusal or an Err, which --json reports)
        msg = (p.stderr.strip() or "exit %d" % p.returncode).splitlines()[-1]
        return {"ok": False, "errors": [{"kind": "kio", "message": msg}]}


class Server:
    def __init__(self, kio, audit):
        self.kio, self.audit = kio, audit
        self.tools = {}
        for t in json.load(open(os.path.join(HERE, "tools.json"))):
            r = kio_json([kio, "check", t["program"], "--grants", t["grants"], "--value", "args={}", "--json"])
            if not r["ok"]:
                sys.exit("serve.py: %s does not bind: %s" % (t["name"], r["errors"][0]["message"]))
            t["authority"] = r["report"][0].split(":", 1)[1].strip()
            lines = [l.strip() for l in open(os.path.join(HERE, t["grants"]))]
            t["granted"] = [l for l in lines if l.startswith(("--dir ", "--clock ", "--http"))]
            self.tools[t["name"]] = t

    def call(self, name, arguments):
        t = self.tools[name]
        args = json.dumps(arguments, separators=(",", ":"))  # ASCII: no control characters
        if len(args) > VALUE_MAX:
            return error("arguments are %d bytes; a tool takes at most %d" % (len(args), VALUE_MAX))
        cmd = [self.kio, "run", t["program"], "--grants", t["grants"], "--value", "args=" + args, "--json"]
        if self.audit:
            cmd += ["--audit", self.audit]
        r = kio_json(cmd)
        if not r["ok"]:
            e = r["errors"][0]
            return error(e["message"] if e["kind"] == "err" else "%s: %s" % (e["kind"], e["message"]))
        res = {"content": [{"type": "text", "text": r["value"]}], "isError": False}
        try:
            res["structuredContent"] = json.loads(r["value"])
        except ValueError:
            pass
        return res

    def handle(self, msg):
        method, params = msg.get("method"), msg.get("params") or {}
        if method == "initialize":
            return {"protocolVersion": params.get("protocolVersion", "2025-06-18"),
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "kio-agent-tools", "version": "0.1"}}
        if method == "ping":
            return {}
        if method == "tools/list":
            return {"tools": [{"name": t["name"],
                               "description": "%s Authority: %s; granted: %s." % (
                                   t["description"], t["authority"], ", ".join(t["granted"]) or "nothing else"),
                               "inputSchema": t["inputSchema"]} for t in self.tools.values()]}
        if method == "tools/call":
            name = params.get("name")
            if name not in self.tools:
                raise RpcError(-32602, "unknown tool `%s`" % name)
            arguments = params.get("arguments") or {}
            if not isinstance(arguments, dict):
                raise RpcError(-32602, "arguments must be an object")
            return self.call(name, arguments)
        raise RpcError(-32601, "method not found: %s" % method)


class RpcError(Exception):
    def __init__(self, code, message):
        self.code, self.message = code, message


def error(text):
    return {"content": [{"type": "text", "text": text}], "isError": True}


def main():
    argv = sys.argv[1:]
    kio = argv[argv.index("--kio") + 1] if "--kio" in argv else os.environ.get("KIO", "kio")
    audit = os.path.abspath(argv[argv.index("--audit") + 1]) if "--audit" in argv else None
    server = Server(kio, audit)
    for line in sys.stdin:
        if not line.strip():
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            reply = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "parse error"}}
        else:
            if "id" not in msg:
                continue  # a notification
            try:
                reply = {"jsonrpc": "2.0", "id": msg["id"], "result": server.handle(msg)}
            except RpcError as e:
                reply = {"jsonrpc": "2.0", "id": msg["id"], "error": {"code": e.code, "message": e.message}}
        sys.stdout.write(json.dumps(reply) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
