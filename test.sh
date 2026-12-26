#!/bin/sh
# Run the kio-web tests and the examples. Needs `kio` on PATH, or KIO=path/to/kio.
set -e
KIO=${KIO:-kio}
cd "$(dirname "$0")"
# Every kio.deps pin matches the file it names (vendor/README.md).
"$KIO" deps repin . --check
server=
trap 'if [ -n "$server" ]; then kill $server 2>/dev/null; wait $server 2>/dev/null || true; fi' EXIT
for t in web api; do
    out=$("$KIO" run tests/${t}_test.kio | tail -1)
    [ "$out" = "0" ] || { echo "$t tests failed: check $out"; exit 1; }
    "$KIO" test tests/${t}_test.kio >/dev/null || { "$KIO" test tests/${t}_test.kio; exit 1; }
done
# http.kio against a local JSON server.
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 tests/http_server.py "$port" &
server=$!
for i in $(seq 50); do
    curl -s -o /dev/null "http://127.0.0.1:$port/json" && break
    sleep 0.1
done
out=$("$KIO" run tests/http_test.kio --http api=http://127.0.0.1:$port --http-methods api=POST,PUT,DELETE | tail -1)
[ "$out" = "0" ] || { echo "http tests failed: check $out"; exit 1; }
"$KIO" check examples/hello/app.kio
KIO="$KIO" examples/notes/test.sh
KIO="$KIO" examples/kvnotes/test.sh
KIO="$KIO" examples/sqlnotes/test.sh
KIO="$KIO" examples/ws/test.sh
KIO="$KIO" examples/links/test.sh
KIO="$KIO" examples/payhook/test.sh
KIO="$KIO" examples/flow/test.sh
KIO="$KIO" examples/monitor/test.sh
KIO="$KIO" examples/etl/test.sh
KIO="$KIO" examples/agent-tools/test.sh
KIO="$KIO" examples/shortlinks/test.sh
KIO="$KIO" examples/filedrop/test.sh
KIO="$KIO" examples/board/test.sh
KIO="$KIO" examples/search/test.sh
KIO="$KIO" examples/sitegen/test.sh
KIO="$KIO" examples/logstats/test.sh
KIO="$KIO" examples/unzip/test.sh
KIO="$KIO" examples/search/load.sh 4 10 >/dev/null 2>&1 || { KIO="$KIO" examples/search/load.sh 4 10 | tail -3; exit 1; }
KIO="$KIO" examples/board/load.sh 8 3 4 >/dev/null 2>&1 || { KIO="$KIO" examples/board/load.sh 8 3 4 | tail -5; exit 1; }
KIO="$KIO" python3 examples/board/failures.py >/dev/null 2>&1 || { KIO="$KIO" python3 examples/board/failures.py 2>&1 | grep -v capability | tail -5; exit 1; }
echo ok
