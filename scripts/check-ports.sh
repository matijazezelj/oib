#!/usr/bin/env bash
# Stop before starting containers whose host port is already taken.
# Usage: check-ports.sh BIND_ADDR SETTING=PORT=CONTAINER...
# A port held by CONTAINER itself is fine. Nothing is ever stopped or changed.
set -euo pipefail

addr=$1; shift
probe=$addr
case $addr in 0.0.0.0|::) probe=127.0.0.1 ;; esac

holder() { # container that publishes port $1 on an address that clashes with $addr
  docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | tr -d ',' |
    awk -v p="$1" -v a="$addr" '{ for (i = 2; i <= NF; i++) if ($i ~ (":" p "->")) { h = $i; sub(":" p "->.*", "", h); gsub(/[][]/, "", h)
      if (h == a || h == "0.0.0.0" || h == "::" || a == "0.0.0.0" || a == "::") { print $1; exit } } }'
}
listening() { (exec 3<>"/dev/tcp/$probe/$1") 2>/dev/null; }

seen=" " bad=0
for item in "$@"; do
  IFS='=' read -r setting port container <<<"$item"
  if [[ $seen == *" $port "* ]]; then
    echo "✗ $setting: port $port is used twice" >&2; bad=1; continue
  fi
  seen+="$port "
  who=$(holder "$port" || true)
  if [ "$who" = "$container" ]; then continue; fi
  if [ -n "$who" ]; then
    echo "✗ $setting: $addr:$port is taken by the container $who" >&2; bad=1
  elif listening "$port"; then
    echo "✗ $setting: $addr:$port is taken by another program" >&2; bad=1
  fi
done
if [ "$bad" = 1 ]; then
  echo "Nothing was started. Choose free ports, for example: make <target> ${1%%=*}=13002" >&2
  exit 1
fi
