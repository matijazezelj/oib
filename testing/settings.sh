#!/usr/bin/env bash
# Which value wins for a setting, and what happens when a port is taken.
# Runs on a copy of the checkout, so it never reads or writes your .env.
# Usage: testing/settings.sh   (or: make test-settings). Needs Docker and python3.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/oib-settings.XXXXXX")
LISTENER='' BOX=oibtest-ports-$$ fail=0
cleanup() {
  [ -z "$LISTENER" ] || kill "$LISTENER" 2>/dev/null || true
  docker rm -f "$BOX" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir "$WORK/oib"
tar -C "$ROOT" --exclude=./.git --exclude=./.env -cf - . | tar -C "$WORK/oib" -xf -
cd "$WORK/oib"
unset DEMO_BIND_ADDR DEMO_FLASK_PORT DEMO_EXPRESS_PORT

is() { if [ "$2" = "$3" ]; then echo "  PASS  $1"; else echo "  FAIL  $1: expected '$3', got '$2'"; fail=1; fi; }
has() { if [[ $2 == *"$3"* ]]; then echo "  PASS  $1"; else echo "  FAIL  $1: no '$3' in: $2"; fail=1; fi; }

# What Make uses, and the address Docker Compose publishes on when Make starts it.
cat >show.mk <<'EOF'
include Makefile
show:
	@echo "$(firstword $(EXAMPLE_URLS))"
	@cd examples/python-flask && $(DOCKER_COMPOSE) config --format json | \
		python3 -c 'import json,sys; p=[s for s in json.load(sys.stdin)["services"].values() if s.get("ports")][0]["ports"][0]; print("http://%s:%s" % (p["host_ip"], p["published"]))'
EOF
both() { # both NAME URL [make arguments]: Make and Compose agree on URL
  local name=$1 want=$2 out; shift 2
  out=$(make -s -f show.mk show "$@" 2>&1) || true
  is "$name" "$(echo $out)" "$want $want"
}

echo "── Which value wins ──"
echo "GRAFANA_ADMIN_PASSWORD=settings-test-only" >.env
both "default" http://127.0.0.1:3002
printf 'DEMO_BIND_ADDR=127.0.0.3\nDEMO_FLASK_PORT=4002\n' >>.env
both ".env over default" http://127.0.0.3:4002
DEMO_BIND_ADDR=127.0.0.2 both "shell over .env, the rest from .env" http://127.0.0.2:4002
DEMO_BIND_ADDR=127.0.0.2 both "argument over shell" http://127.0.0.4:4102 DEMO_BIND_ADDR=127.0.0.4 DEMO_FLASK_PORT=4102
DEMO_FLASK_PORT='1;false' both "a shell value that isn't a port is ignored" http://127.0.0.3:4002

echo "── Taken ports ──"
python3 - "$WORK/port" <<'EOF' &
import socket, sys, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen()
open(sys.argv[1], "w").write(str(s.getsockname()[1])); time.sleep(120)
EOF
LISTENER=$!
for _ in $(seq 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
port=$(cat "$WORK/port")
rc=0; out=$(scripts/check-ports.sh 127.0.0.1 "DEMO_FLASK_PORT=$port=example-flask-app" 2>&1) || rc=$?
is "stops for another program" "$rc" 1
has "names the setting" "$out" "DEMO_FLASK_PORT: 127.0.0.1:$port is taken by another program"
image=$(docker compose --env-file .env -f metrics/compose.yaml config --images | grep blackbox)
docker run -d --name "$BOX" -p 127.0.0.1::9115 "$image" >/dev/null
port=$(docker port "$BOX" 9115 | head -1); port=${port##*:}
rc=0; out=$(scripts/check-ports.sh 127.0.0.1 "DEMO_FLASK_PORT=$port=example-flask-app" 2>&1) || rc=$?
is "stops for another container" "$rc" 1
has "names the container" "$out" "taken by the container $BOX"
rc=0; scripts/check-ports.sh 127.0.0.1 "DEMO_FLASK_PORT=$port=$BOX" >/dev/null 2>&1 || rc=$?
is "its own container is fine" "$rc" 0
rc=0; scripts/check-ports.sh 0.0.0.0 "DEMO_FLASK_PORT=$port=example-flask-app" >/dev/null 2>&1 || rc=$?
is "all addresses clash with one" "$rc" 1
is "the other container still runs" "$(docker inspect -f '{{.State.Running}}' "$BOX")" true
rc=0; scripts/check-ports.sh 127.0.0.1 A=39998=a B=39998=b >/dev/null 2>&1 || rc=$?
is "one port given twice" "$rc" 1
[ "$fail" = 0 ] && echo "All passed" || { echo "Some checks failed"; exit 1; }
