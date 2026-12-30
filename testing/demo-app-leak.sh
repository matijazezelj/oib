#!/usr/bin/env bash
# The demo app opens a database connection per request, so nothing may stay in
# memory after one. No database is needed: the tracing library does its work
# before the connection is refused. Needs Docker. Run: make test-demo-app
set -euo pipefail
cd "$(dirname "$0")/.."

image="oib-demo-app-leak-test:$$"
trap 'docker rmi -f "$image" >/dev/null 2>&1 || true' EXIT
docker build -q -t "$image" examples/demo-app >/dev/null

docker run --rm -i -e PYROSCOPE_ENABLED=false "$image" python - <<'PY'
import gc
import app  # sets up tracing, does not start the server


def objects_after(connects):
    for _ in range(connects):
        try:
            app.psycopg2.connect(host="127.0.0.1", port=1)
        except app.psycopg2.OperationalError:
            pass
    gc.collect()
    return len(gc.get_objects())


objects_after(20)  # caches fill once
before = objects_after(0)
grown = objects_after(500) - before
print(f"objects left after 500 connections: {grown}")
if grown > 100:
    raise SystemExit("FAIL: the demo app keeps objects for every database connection")
PY
