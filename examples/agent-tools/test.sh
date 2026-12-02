#!/bin/bash
# agent-tools end to end: each tool checks against its grants with the authority the README states,
# its kio tests pass, a grant it does not take is refused; then an MCP session (mcp_session.py)
# through `kio mcp --tools tools.json` calls every tool and is refused where it should be. KIO=path/to/kio.
set -euo pipefail
status=1
KIO=${KIO:-kio}
cd "$(dirname "$0")"
store=$(mktemp -d)
trap 'rm -rf "$store"; exit $status' EXIT
n=0
want() { [ "$2" = "$3" ] || { echo "FAIL $1: want '$3', got '$2'"; exit 1; }; n=$((n + 1)); }

authority() {
    "$KIO" check "$1.kio" --grants "$1.grants" --value 'args={}' --json |
        python3 -c 'import json,sys; r=json.load(sys.stdin); print(r["report"][0].split(":", 1)[1].strip() if r["ok"] else "ERR " + r["errors"][0]["message"])'
}
want "query authority" "$(authority query)" "data list read, args get"
want "validate authority" "$(authority validate)" "schemas list read, args get"
want "render authority" "$(authority render)" "args get"
want "filediff authority" "$(authority filediff)" "files read, args get"
want "schedule authority" "$(authority schedule)" "now now_ms, args get"

for t in tool query validate render filediff schedule; do
    "$KIO" test $t.kio --grants tests.grants >/dev/null || { "$KIO" test $t.kio --grants tests.grants; exit 1; }
    n=$((n + 1))
done

# A grant a tool does not take is refused before it runs: render cannot be handed the datasets.
code=0; "$KIO" check render.kio --grants render.grants --value 'args={}' --dir data=data:ro >/dev/null 2>&1 || code=$?
want "extra grant refused" "$code" 1

out=$(python3 mcp_session.py "$KIO" "$store/audit.jsonl")
want "mcp session" "${out%%:*}" "ok"
echo "ok: $n checks; mcp session $out"
status=0
