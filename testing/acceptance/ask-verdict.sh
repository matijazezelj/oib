#!/usr/bin/env bash
# Reads the verdict line that ask-hib.sh asks for, so a check never has to guess
# from the wording. Run directly, it tests itself (no Docker, no hib, no model).

# shellcheck disable=SC2034 # used by ask-hib.sh, which loads this file
VERDICT_REQUEST='End with one more line, exactly in this form: CAUSE=<name of the container at fault right now, or none>'

# verdict < answer: the container name, "none", or "missing" when there isn't exactly one verdict
verdict() {
  local v
  v=$(tr -d '`*' | sed -nE 's/^[[:space:]>|]*CAUSE=[[:space:]]*<?([A-Za-z0-9_.-]+)>?[[:space:]]*\.?[[:space:]]*$/\1/p')
  case $v in
    ''|*$'\n'*) echo missing ;;
    [Nn][Oo][Nn][Ee]) echo none ;;
    *) echo "$v" ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  fail=0
  is() { # is NAME WANT ANSWER
    local got; got=$(printf '%b' "$3" | verdict)
    if [ "$got" = "$2" ]; then echo "  PASS  $1"; else echo "  FAIL  $1: expected $2, got $got"; fail=1; fi
  }
  is "healthy, though it says it searched Redis for errors" none \
    'I searched the app, Redis and Postgres logs for errors and timeouts and found three startup warnings.\nCAUSE=none'
  is "outage"                      oib-demo-redis 'Redis was shut down at 15:42:20.\n\nCAUSE=oib-demo-redis\n'
  is "Markdown around it"          oib-demo-redis '> **`CAUSE=oib-demo-redis`**'
  is "a wrong culprit is reported" oib-demo-postgres 'Redis looks slow.\nCAUSE=oib-demo-postgres'
  is "no verdict is not a pass"    missing 'Nothing looks wrong.'
  is "two verdicts are not a pass" missing 'CAUSE=none\nCAUSE=oib-demo-redis'
  is "a verdict inside a sentence" missing 'I would say CAUSE=none here.'
  exit "$fail"
fi
