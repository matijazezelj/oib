#!/usr/bin/env bash
# Write known data into every OIB backend and read it back.
# Sourced by the test scripts after lib.sh; needs load_endpoints to have run.
# shellcheck disable=SC2154  # endpoint variables come from lib.sh
#
# A "run" is identified by RUN (8 hex chars). Seeding a run writes:
#   Loki       a log line  {job="oib-acceptance", run="$RUN"}  "oib-acceptance-marker $RUN"
#   Tempo      one span with a fixed trace ID, service.name=oib-acceptance-$RUN (via Alloy OTLP)
#   Pyroscope  a CPU profile for application oib-acceptance-$RUN
#   Grafana    a dashboard with uid oib-acc-$RUN
#   Prometheus nothing is written; SEED_TIME is recorded and the TSDB must
#              still hold samples of up{job="prometheus"} at that instant.

hex() { od -An -tx1 -N"$(( $1 / 2 ))" /dev/urandom | tr -d ' \n'; }  # hex N -> N hex chars

# ---------- writers ----------

seed_loki() { # RUN
  local ns; ns="$(date +%s)000000000"
  curl -fsS -o /dev/null -X POST "$LOKI/loki/api/v1/push" -H 'Content-Type: application/json' \
    -d "{\"streams\":[{\"stream\":{\"job\":\"oib-acceptance\",\"run\":\"$1\"},\"values\":[[\"$ns\",\"oib-acceptance-marker $1\"]]}]}"
}

# POST to the host OTLP port, with the bearer token when OTEL_AUTH_TOKEN is set
# in .env. Never prints the token.
otlp_post() { # URL CURL_ARGS...
  local url=$1 token; shift
  token=$(sed -n 's/^OTEL_AUTH_TOKEN=//p' "${ROOT:-.}/.env" 2>/dev/null | tail -1)
  if [ -n "$token" ]; then
    curl -fsS -o /dev/null -X POST -H "Authorization: Bearer $token" "$url" "$@"
  else
    curl -fsS -o /dev/null -X POST "$url" "$@"
  fi
}

seed_trace() { # RUN TRACE_ID
  local now span; now=$(date +%s); span=$(hex 16)
  otlp_post "$OTLP/v1/traces" -H 'Content-Type: application/json' -d "{
    \"resourceSpans\": [{
      \"resource\": {\"attributes\": [{\"key\": \"service.name\", \"value\": {\"stringValue\": \"oib-acceptance-$1\"}}]},
      \"scopeSpans\": [{\"spans\": [{
        \"traceId\": \"$2\", \"spanId\": \"$span\", \"name\": \"acceptance-span\", \"kind\": 2,
        \"startTimeUnixNano\": \"$((now - 1))000000000\", \"endTimeUnixNano\": \"${now}000000000\"
      }]}]
    }]
  }"
}

seed_profile() { # RUN
  local now; now=$(date +%s)
  curl -fsS -o /dev/null -X POST \
    "$PYRO/ingest?name=oib-acceptance-$1.cpu&from=$((now - 10))&until=$now&format=folded&sampleRate=100&spyName=gospy" \
    --data-binary $'main;acceptance;work 100\nmain;acceptance;idle 50'
}

seed_grafana() { # RUN
  curl -fsS -o /dev/null -u "$GRAFANA_AUTH" -X POST "$GRAFANA/api/dashboards/db" -H 'Content-Type: application/json' \
    -d "{\"dashboard\":{\"uid\":\"oib-acc-$1\",\"title\":\"oib-acceptance $1\",\"panels\":[],\"schemaVersion\":39},\"overwrite\":true}"
}


# ---------- readers (succeed only when the data is there) ----------

# OTLP metric and log, sent to the telemetry Alloy like an instrumented app would.
seed_otlp_metric() { # RUN
  otlp_post "$OTLP/v1/metrics" -H 'Content-Type: application/json' -d "{
    \"resourceMetrics\": [{
      \"resource\": {\"attributes\": [{\"key\": \"service.name\", \"value\": {\"stringValue\": \"oib-acceptance-$1\"}}]},
      \"scopeMetrics\": [{\"metrics\": [{\"name\": \"oib_acceptance_otlp\", \"gauge\": {\"dataPoints\": [
        {\"asDouble\": 42, \"timeUnixNano\": \"$(date +%s%N)\"}
      ]}}]}]
    }]
  }"
}
seed_otlp_log() { # RUN TRACE_ID
  otlp_post "$OTLP/v1/logs" -H 'Content-Type: application/json' -d "{
    \"resourceLogs\": [{
      \"resource\": {\"attributes\": [{\"key\": \"service.name\", \"value\": {\"stringValue\": \"oib-acceptance-$1\"}}]},
      \"scopeLogs\": [{\"logRecords\": [{
        \"timeUnixNano\": \"$(date +%s%N)\", \"severityText\": \"INFO\",
        \"body\": {\"stringValue\": \"oib-otlp-marker $1\"}, \"traceId\": \"$2\", \"spanId\": \"$(hex 16)\"
      }]}]
    }]
  }"
}
has_otlp_metric() { # RUN
  curl -fsS -G "$PROM/api/v1/query" --data-urlencode "query=oib_acceptance_otlp{job=\"oib-acceptance-$1\"}" \
    | jq -e '.data.result[0].value[1] == "42"' >/dev/null
}
has_otlp_log() { # RUN
  curl -fsS -G "$LOKI/loki/api/v1/query_range" --data-urlencode "query={service_name=\"oib-acceptance-$1\"}" \
    --data-urlencode "start=$(( $(date +%s) - 3600 ))000000000" --data-urlencode 'limit=10' \
    | jq -e --arg m "oib-otlp-marker $1" '[.data.result[].values[][1]] | index($m) != null' >/dev/null
}

# Grafana's provisioned trace-to-logs query, for TRACE_ID, finds the OTLP log
# that carries it (as trace_id metadata, not in the line).
has_trace_logs() { # RUN TRACE_ID
  local q
  q=$(curl -fsS -u "$GRAFANA_AUTH" "$GRAFANA/api/datasources/uid/tempo" | jq -er '.jsonData.tracesToLogsV2.query') || return 1
  # shellcheck disable=SC2016  # Grafana's literal placeholder, not a shell expansion
  # shellcheck disable=SC2016  # Grafana's literal placeholder, not a shell expansion
  q=${q//'${__trace.traceId}'/$2}
  curl -fsS -G "$LOKI/loki/api/v1/query_range" --data-urlencode "query=$q" \
    --data-urlencode "start=$(( $(date +%s) - 3600 ))000000000" --data-urlencode 'limit=10' \
    | jq -e --arg m "oib-otlp-marker $1" '[.data.result[].values[][1]] | index($m) != null' >/dev/null
}

has_log() { # RUN
  local start=$(( $(date +%s) - 86400 ))
  curl -fsS -G "$LOKI/loki/api/v1/query_range" --data-urlencode "query={job=\"oib-acceptance\",run=\"$1\"}" \
    --data-urlencode "start=${start}000000000" --data-urlencode 'limit=10' \
    | jq -e --arg m "oib-acceptance-marker $1" '[.data.result[].values[][1]] | index($m) != null' >/dev/null
}

has_trace_by_id() { # RUN TRACE_ID
  curl -fsS "$TEMPO/api/v2/traces/$2" \
    | jq -e --arg s "oib-acceptance-$1" '[.. | objects | select(.key? == "service.name") | .value.stringValue] | index($s) != null' >/dev/null
}

has_trace_in_search() { # RUN
  local now; now=$(date +%s)
  curl -fsS -G "$TEMPO/api/search" --data-urlencode "q={resource.service.name=\"oib-acceptance-$1\"}" \
    --data-urlencode "start=$((now - 86400))" --data-urlencode "end=$now" \
    | jq -e '(.traces | length) > 0' >/dev/null
}

has_profile() { # RUN
  local now; now=$(date +%s)
  curl -fsS -X POST "$PYRO/querier.v1.QuerierService/LabelValues" -H 'Content-Type: application/json' \
    -d "{\"name\":\"service_name\",\"start\":$(( (now - 86400) * 1000 )),\"end\":$(( now * 1000 ))}" \
    | jq -e --arg s "oib-acceptance-$1" '(.names // []) | index($s) != null' >/dev/null
}

has_dashboard() { # RUN
  curl -fsS -u "$GRAFANA_AUTH" "$GRAFANA/api/dashboards/uid/oib-acc-$1" >/dev/null
}

has_prom_history_now() { has_prom_history "$(date +%s)"; }

has_prom_history() { # SEED_TIME
  curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=count_over_time(up{job="prometheus"}[2m])' \
    --data-urlencode "time=$1" | jq -e '(.data.result[0].value[1] // "0" | tonumber) > 0' >/dev/null
}

# ---------- functional checks for the running stack ----------

datasources_healthy() { # [with-profiling]
  local uids="prometheus loki tempo" uid
  [ "${1:-}" = with-profiling ] && uids="$uids pyroscope"
  for uid in $uids; do
    curl -fsS -u "$GRAFANA_AUTH" "$GRAFANA/api/datasources/uid/$uid/health" | jq -e '.status == "OK"' >/dev/null || return 1
  done
}

dashboards_provisioned() {
  local expected; expected=$(find "$ROOT/grafana/provisioning/dashboards/json" -name '*.json' | wc -l)
  curl -fsS -u "$GRAFANA_AUTH" "$GRAFANA/api/search?type=dash-db&limit=500" \
    | jq -e --argjson n "$expected" '[.[] | select(.title | test("^OIB"))] | length >= $n' >/dev/null
}

prom_rules_loaded() {
  curl -fsS "$PROM/api/v1/rules" \
    | jq -e '[.data.groups[].rules[]] | (length > 0) and all(.health != "err")' >/dev/null
}

prom_targets_up() {
  curl -fsS "$PROM/api/v1/targets?state=active" \
    | jq -e '(.data.activeTargets | length) > 0 and all(.data.activeTargets[]; .health == "up")' >/dev/null
}

host_metrics_flowing() {
  curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=(time() - max(timestamp(node_cpu_seconds_total))) < 120' \
    | jq -e '(.data.result | length) > 0' >/dev/null
}

container_logs_flowing() { # logs Alloy collected from the Docker socket in the last 3 minutes
  local start=$(( $(date +%s) - 180 ))
  curl -fsS -G "$LOKI/loki/api/v1/query_range" --data-urlencode 'query={container_name=~"oib-.+"}' \
    --data-urlencode "start=${start}000000000" --data-urlencode 'limit=1' \
    | jq -e '(.data.result | length) > 0' >/dev/null
}

# Every running OIB container belongs to a service of the current compose files
# and runs the image those files specify (no orphans, nothing left on an old image).
containers_current() {
  local d want have line
  for d in grafana logging metrics telemetry profiling; do
    want=$(cd "$ROOT/$d" && docker compose --env-file "$ENV_FILE" --profile '*' config --format json \
           | jq -r '.services | to_entries[] | "\(.key)=\(.value.image)"') || return 1
    have=$(docker ps --filter "label=com.docker.compose.project=oib-$d" \
           --format '{{.Label "com.docker.compose.service"}}={{.Image}}')
    for line in $have; do
      printf '%s\n' "$want" | grep -qxF "$line" || { echo "stale or orphaned container: oib-$d $line" >&2; return 1; }
    done
  done
}

# ---------- backup robustness ----------

is_unpaused() { [ "$(docker inspect -f '{{.State.Paused}}' "oib-$1")" = false ]; }
is_paused()   { [ "$(docker inspect -f '{{.State.Paused}}' "oib-$1")" = true ]; }
no_helper_containers() { [ -z "$(docker ps -aq --filter name=^oib-backup- --filter name=^oib-restore-)" ]; }
no_files_in() { [ -z "$(ls -A "$1" 2>/dev/null)" ]; }

# Background writer: keeps pushing log lines and spans while a backup runs, so
# the archives are taken from volumes that are being written to. Every write
# that the backend acknowledged is recorded as "<unix-ms> <kind> <id>" in FILE.
write_load_start() { # FILE
  local file=$1
  : >"$file"
  # Each line records when the write was acknowledged (after the request
  # returned), not when it was sent: a push in flight when a component is frozen
  # is acknowledged only after it is unpaused, and is rightly not in the archive.
  ( n=0
    while :; do
      n=$((n + 1))
      seed_loki_line "load-$LOAD_RUN" "load $n $LOAD_RUN" && echo "$(date +%s%3N) log $n" >>"$file"
      t=$(hex 32)
      seed_trace "load-$LOAD_RUN" "$t" && echo "$(date +%s%3N) trace $t" >>"$file"
      sleep 0.2
    done ) >/dev/null 2>&1 &
  LOAD_PID=$!
}
write_load_stop() { kill "$LOAD_PID" 2>/dev/null; wait "$LOAD_PID" 2>/dev/null || true; }
LOAD_RUN=$(hex 8)

seed_loki_line() { # RUN TEXT: one acknowledged log line
  local ns; ns="$(date +%s%N)"
  curl -fsS -o /dev/null -X POST "$LOKI/loki/api/v1/push" -H 'Content-Type: application/json' \
    -d "{\"streams\":[{\"stream\":{\"job\":\"oib-acceptance\",\"run\":\"$1\"},\"values\":[[\"$ns\",\"$2\"]]}]}"
}

# All load log lines acknowledged before CUTOFF_MS must be in Loki.
load_logs_present() { # LOADFILE CUTOFF_MS
  local want have missing
  # Each attempt replaces the report, so a retried check reports once.
  : >"$WORK/load-report.logs"; : >"$WORK/load-missing.logs"
  want=$(awk -v c="$2" '$1 < c && $2 == "log" { print "load " $3 }' "$1" | sort)
  [ -n "$want" ] || return 0
  have=$(curl -fsS -G "$LOKI/loki/api/v1/query_range" --data-urlencode "query={job=\"oib-acceptance\",run=\"load-$LOAD_RUN\"}" \
           --data-urlencode "start=$(( $(date +%s) - 3600 ))000000000" --data-urlencode 'limit=5000' \
         | jq -r '.data.result[].values[][1]' | awk '{ print $1, $2 }' | sort -u)
  missing=$(comm -23 <(printf '%s\n' "$want") <(printf '%s\n' "$have"))
  if [ -n "$missing" ]; then
    printf '%s\n' "$missing" | awk '{ print $2 }' >"$WORK/load-missing.logs"
    {
      echo "$(printf '%s\n' "$missing" | wc -l) of $(printf '%s\n' "$want" | wc -l) load log lines missing:"
      printf '%s\n' "$missing" | while read -r _ n; do
        awk -v n="$n" -v c="$2" '$2 == "log" && $3 == n { printf "  load %s: acknowledged %d ms before the cutoff\n", n, c - $1 }' "$1"
      done
    } >"$WORK/load-report.logs"
    return 1
  fi
}

# Print what the last load_*_present calls found missing, then clear it.
load_report() {
  local f
  for f in "$WORK/load-report.logs" "$WORK/load-report.traces"; do
    [ -s "$f" ] && sed 's/^/    /' "$f"
    rm -f "$f"
  done
  return 0
}

# Background recorder of docker pause/unpause events ("<unix-ns> <action> <name>"),
# so a loss can be placed against the moment the container was really frozen.
pause_events_start() { # FILE
  # --since replays events from now, so none is missed while docker events starts.
  docker inspect -f '{{.State.StartedAt}}' oib-loki >"$1.loki-started" 2>/dev/null
  docker events --since "$(date +%s.%N)" --filter type=container --filter event=pause --filter event=unpause \
    --format '{{.TimeNano}} {{.Action}} {{.Actor.Attributes.name}}' >"$1" 2>/dev/null &
  EVENTS_PID=$!
}
# paused_at COMPONENT EVENTS: unix ms when oib-COMPONENT was first paused
paused_at() { # COMPONENT EVENTS
  local t
  t=$(awk -v c="oib-$1" '$2 == "pause" && $3 == c { print int($1 / 1000000); exit }' "$2")
  [ -n "$t" ] && echo "$t"
}
pause_events_stop() { sleep 1; kill "$EVENTS_PID" 2>/dev/null; wait "$EVENTS_PID" 2>/dev/null || true; }

# After loki-load-before-backup failed: where were the missing lines lost?
# For each line load_logs_present found missing, print when it was acknowledged
# relative to Loki's pause, and whether its text is in the archive's WAL. In the
# WAL: the backup kept it and the restore (WAL replay) dropped it. Not in the
# WAL: it never reached the archived files. Written to $WORK/loki-diagnosis.txt.
# Runs under set -euo pipefail, so a search that finds nothing must not fail.
loki_loss_diagnose() { # ARCHIVE LOADFILE EVENTS
  local archive=$1 load=$2 events=$3 dir="$WORK/loki-archive" pause unpause n ack hits last
  [ -s "$WORK/load-missing.logs" ] || return 0
  pause=$(awk '$2 == "pause" && $3 == "oib-loki" { print int($1 / 1000000); exit }' "$events")
  unpause=$(awk '$2 == "unpause" && $3 == "oib-loki" { print int($1 / 1000000); exit }' "$events")
  rm -rf "$dir"; mkdir -p "$dir"
  tar -xzf "$archive" -C "$dir" 2>/dev/null || true
  {
    if [ -n "$pause" ]; then
      echo "oib-loki paused at $pause, unpaused after $(( ${unpause:-$pause} - pause )) ms," \
        "up for $(( pause / 1000 - $(date -d "$(cat "$events.loki-started" 2>/dev/null)" +%s 2>/dev/null || echo $(( pause / 1000 ))) )) s"
    else
      echo "no pause event recorded for oib-loki"; pause=0
    fi
    echo "WAL files in the archive:"
    tar -tzvf "$archive" 2>/dev/null | awk '$NF ~ /(^|\/)wal\/.*[^\/]$/ { print "  " $3, $NF }'
    # The WAL stores line text uncompressed; chunks and checkpoints do not, so
    # only lines still in WAL segments can be found this way.
    while read -r n; do
      ack=$(awk -v n="$n" '$2 == "log" && $3 == n { print $1; exit }' "$load")
      hits=$(grep -rlaF "load $n $LOAD_RUN" "$dir" 2>/dev/null | sed "s|^$dir/||" | tr '\n' ' ' || true)
      echo "missing load $n: acknowledged $(( pause - ack )) ms before the pause; in archive: ${hits:-no}"
    done <"$WORK/load-missing.logs"
    # Control: the last line that was restored, which should be in the WAL too.
    last=$(awk -v p="$pause" '$2 == "log" && $1 < p { print $3 }' "$load" | grep -vxFf "$WORK/load-missing.logs" | tail -1 || true)
    if [ -n "$last" ]; then
      hits=$(grep -rlaF "load $last $LOAD_RUN" "$dir" 2>/dev/null | sed "s|^$dir/||" | tr '\n' ' ' || true)
      echo "control, restored line load $last: in archive: ${hits:-no}"
    fi
    echo "acknowledged after the pause started (rightly not in the archive): $(awk -v p="$pause" -v u="${unpause:-$pause}" '$2 == "log" && $1 >= p && $1 <= u' "$load" | wc -l) lines"
  } >"$WORK/loki-diagnosis.txt"
}

# All load traces sent before CUTOFF_MS must open by ID.
load_traces_present() { # LOADFILE CUTOFF_MS
  local t missing=0 total=0
  while read -r t; do
    total=$((total + 1))
    curl -fsS -o /dev/null "$TEMPO/api/v2/traces/$t" || missing=$((missing + 1))
  done < <(awk -v c="$2" '$1 < c && $2 == "trace" { print $3 }' "$1")
  : >"$WORK/load-report.traces"
  [ "$missing" -eq 0 ] || { echo "$missing of $total load traces missing" >"$WORK/load-report.traces"; return 1; }
}

# A backup that fails or is interrupted must unpause the container and leave no
# archive behind; a container left paused by kill -9 is unpaused by the next backup.
backup_failure_checks() {
  local d="$WORK/failed-backups" pid rc
  mkdir -p "$d"
  set +e
  make --no-print-directory backup-loki BACKUP_DIR="$d" "BACKUP_IMAGE=--entrypoint false $BACKUP_TEST_IMAGE" >/dev/null 2>&1; rc=$?
  set -e
  check backup-failure-exits-nonzero 1 test "$rc" -ne 0
  check backup-failure-unpauses 10 is_unpaused loki
  check backup-failure-leaves-no-file 1 no_files_in "$d"
  # Job control gives each background job its own process group, so the whole
  # job (make, its shell, docker run) can be signalled the way Ctrl+C would.
  set -m
  make --no-print-directory backup-loki BACKUP_DIR="$d" "BACKUP_IMAGE=--entrypoint sleep $BACKUP_TEST_IMAGE 30" >/dev/null 2>&1 &
  pid=$!
  set +m
  retry 20 is_paused loki || true
  kill -INT -- "-$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  check interrupted-backup-unpauses 10 is_unpaused loki
  check interrupted-backup-leaves-no-file 1 no_files_in "$d"
  check interrupted-backup-leaves-no-helper 10 no_helper_containers
  set -m
  make --no-print-directory backup-loki BACKUP_DIR="$d" "BACKUP_IMAGE=--entrypoint sleep $BACKUP_TEST_IMAGE 30" >/dev/null 2>&1 &
  pid=$!
  set +m
  retry 20 is_paused loki || true
  kill -KILL -- "-$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  make --no-print-directory backup-loki BACKUP_DIR="$d" >/dev/null 2>&1 || true
  check killed-backup-healed-by-next-backup 10 is_unpaused loki
  check next-backup-removes-stale-helper 1 no_helper_containers
  rm -rf "$d"
}
BACKUP_TEST_IMAGE=alpine:3.20

# After a restore, no component may report repairing or discarding corrupt data.
# (Tempo's "failed to replay block. removing." is not listed: it is logged on every
# clean restart for the empty block Tempo creates while shutting down.)
RECOVERY_ERRORS='corrupt|repair|checksum|malformed|truncat|invalid magic|unexpected eof|error replaying'
# Messages that match RECOVERY_ERRORS but describe a component recovering by
# itself from derived data caught mid-write by the frozen copy. They are
# reported as notes, not failures; the data checks still decide whether
# anything was lost. Keep this list short and explain every entry.
#   Pyroscope's bucket index is a cached listing of its blocks; when it is
#   corrupt Pyroscope reads the bucket directly and its compactor rewrites the
#   index (seen in CI, 2026-11-17; all profiles restored).
RECOVERY_SELF_HEALING='corrupted bucket index found, falling back to fetching directly from bucket'
# Matching lines are written to $WORK/recovery-errors.txt (check() hides output);
# self-healing ones go to $WORK/recovery-notes.txt.
no_recovery_errors() { # SINCE (unix seconds)
  local c lines out notes bad=0 report="$WORK/recovery-errors.txt" notefile="$WORK/recovery-notes.txt"
  : >"$report"; : >"$notefile"
  for c in prometheus loki tempo grafana pyroscope; do
    lines=$(docker logs --since "$1" "oib-$c" 2>&1 | grep -iE "$RECOVERY_ERRORS" || true)
    out=$(printf '%s\n' "$lines" | grep -vF "$RECOVERY_SELF_HEALING" | grep -v '^$' | head -5 || true)
    notes=$(printf '%s\n' "$lines" | grep -F "$RECOVERY_SELF_HEALING" | head -2 || true)
    if [ -n "$out" ]; then printf '    oib-%s:\n%s\n' "$c" "$(printf '%s\n' "$out" | cut -c1-300 | sed 's/^/      /')" >>"$report"; bad=1; fi
    if [ -n "$notes" ]; then printf '    oib-%s (recovered by itself):\n%s\n' "$c" "$(printf '%s\n' "$notes" | cut -c1-300 | sed 's/^/      /')" >>"$notefile"; fi
  done
  return $bad
}

# ---------- run-level helpers ----------

# seed_run STATE_FILE [with-profiling]: write a new run and wait until it is readable
seed_run() {
  local state=$1 prof=${2:-} run trace
  run=$(hex 8); trace=$(hex 32)
  log "seeding run $run (trace $trace)"
  local tp; tp=$(date +%s)
  retry 60 has_prom_history_now || die "Prometheus has no samples of up{job=\"prometheus\"} yet"
  log "Prometheus has history after $(( $(date +%s) - tp ))s"
  seed_loki "$run" || die "Loki push failed"
  seed_trace "$run" "$trace" || die "OTLP trace export failed"
  seed_grafana "$run" || die "Grafana dashboard create failed"
  [ "$prof" = with-profiling ] && { seed_profile "$run" || die "Pyroscope ingest failed"; }
  local t0; t0=$(date +%s)
  retry 60 has_log "$run" || die "seeded log line is not readable"
  retry 90 has_trace_by_id "$run" "$trace" || die "seeded trace is not readable"
  retry 30 has_dashboard "$run" || die "seeded dashboard is not readable"
  if [ "$prof" = with-profiling ]; then
    # On a brand-new Pyroscope the first profile takes about a minute to become
    # queryable (more on slow CI runners); later ones take about a second.
    local tq; tq=$(date +%s)
    retry "${PROFILE_TIMEOUT:-240}" has_profile "$run" || die "seeded profile is not readable after ${PROFILE_TIMEOUT:-240}s"
    log "seeded profile readable after $(( $(date +%s) - tq ))s"
  fi
  log "all seeded data readable after $(( $(date +%s) - t0 ))s"
  sleep 2
  cat >"$state" <<EOF
RUN=$run
TRACE_ID=$trace
SEED_TIME=$(date +%s)
PROFILING=$prof
EOF
  log "seed verified readable; state in $state"
}

# verify_persisted STATE_FILE: the seeded run survived (backup/restore or upgrade)
verify_persisted() {
  # shellcheck disable=SC1090
  . "$1"
  local t=${VERIFY_TIMEOUT:-120}
  check loki-data         "$t" has_log "$RUN"
  check prometheus-history "$t" has_prom_history "$SEED_TIME"
  check tempo-by-id       "$t" has_trace_by_id "$RUN" "$TRACE_ID"
  local ts=$t
  if [ -n "${TEMPO_SEARCH_LAG:-}" ]; then   # wait until the seeded trace is old enough to be searched in blocks
    ts=$(( SEED_TIME + TEMPO_SEARCH_LAG - $(date +%s) )); [ "$ts" -lt "$t" ] && ts=$t
  fi
  if [ "$ts" -gt "$t" ] && [ "${OIB_TEST_FULL:-${CI:-}}" != 1 ] && [ "${OIB_TEST_FULL:-${CI:-}}" != true ]; then
    skip tempo-search "migrated traces become searchable once older than Tempo 3's query_backend_after; OIB_TEST_FULL=1 waits ${ts}s, CI always does"
  else
    [ "$ts" -gt "$t" ] && log "tempo-search may take up to ${ts}s (Tempo 3 searches blocks only for data older than query_backend_after)"
    check tempo-search      "$ts" has_trace_in_search "$RUN"
  fi
  check grafana-dashboard "$t" has_dashboard "$RUN"
  [ "$PROFILING" = with-profiling ] && check pyroscope-data "$t" has_profile "$RUN"
  return 0
}

# verify_absent STATE_FILE: control - on fresh volumes the seeded run must be missing
verify_absent() {
  # shellcheck disable=SC1090
  . "$1"
  check_absent loki-data         has_log "$RUN"
  check_absent prometheus-history has_prom_history "$SEED_TIME"
  check_absent tempo-by-id       has_trace_by_id "$RUN" "$TRACE_ID"
  check_absent grafana-dashboard has_dashboard "$RUN"
  [ "$PROFILING" = with-profiling ] && check_absent pyroscope-data has_profile "$RUN"
  return 0
}

# verify_functional [with-profiling]: the running stack works end to end
# The root .env's secrets reach only the containers that use them: the Grafana
# admin password only Grafana, the PostgreSQL password only PostgreSQL and the
# demo app. Other containers get named variables, not the whole file.
secrets_only_where_needed() {
  local c env gpw ppw bad=0
  gpw=$(env_get GRAFANA_ADMIN_PASSWORD '')
  ppw=$(env_get POSTGRES_PASSWORD oib_secret)
  for c in $(docker ps -a --format '{{.Names}}' | grep -E '^oib-'); do
    env=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c")
    if [ -n "$gpw" ] && [ "$c" != oib-grafana ] && printf '%s\n' "$env" | grep -qF -- "=$gpw"; then
      echo "$c has the Grafana admin password in its environment"; bad=1
    fi
    case $c in oib-postgres|oib-demo-postgres|oib-demo-app) ;; *)
      if printf '%s\n' "$env" | grep -qF -- "=$ppw"; then echo "$c has the PostgreSQL password in its environment"; bad=1; fi ;;
    esac
  done
  return $bad
}

verify_functional() {
  local prof=${1:-} t=${VERIFY_TIMEOUT:-120} run trace
  check datasources-healthy    "$t" datasources_healthy "$prof"
  check dashboards-provisioned "$t" dashboards_provisioned
  check prometheus-rules       "$t" prom_rules_loaded
  check prometheus-targets-up  "$t" prom_targets_up
  check host-metrics-flowing   "$t" host_metrics_flowing
  check container-logs-flowing "$t" container_logs_flowing
  check containers-current     30   containers_current
  check secrets-only-where-needed 1 secrets_only_where_needed
  run=$(hex 8); trace=$(hex 32)
  seed_loki "$run" || true
  seed_trace "$run" "$trace" || true
  check live-logs   "$t" has_log "$run"
  check live-traces "$t" has_trace_by_id "$run" "$trace"
  seed_otlp_metric "$run" || true
  seed_otlp_log "$run" "$trace" || true
  check live-otlp-metrics "$t" has_otlp_metric "$run"
  check live-otlp-logs    "$t" has_otlp_log "$run"
  check trace-to-logs     "$t" has_trace_logs "$run" "$trace"
  if [ "$prof" = with-profiling ]; then
    seed_profile "$run" || true
    check live-profiles "$t" has_profile "$run"
  fi
}
