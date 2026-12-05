#!/usr/bin/env bash
# Backup/restore acceptance test.
#
#   1. install all stacks (including profiling) on a clean Docker host
#   2. write known data into every backend and check it is readable
#   3. make backup
#   4. make uninstall (volumes deleted), reinstall on fresh volumes
#   5. control: the known data must be gone
#   6. make restore-all
#   7. the known data must be back, and the stack must work end to end
#
# Usage: testing/acceptance/backup-roundtrip.sh     (or: make test-backup)
# Env:   KEEP=1 leaves the stack running afterwards; OIB_TEST_FORCE=1 runs even
#        if OIB data already exists (and deletes it); OIB_TEST_ARTIFACTS=DIR
#        keeps the test's work files (logs, load records, Loki archive) in DIR
#        when the test fails.

DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=testing/acceptance/lib.sh
. "$DIR/lib.sh"
# shellcheck source=testing/acceptance/data.sh
. "$DIR/data.sh"

need docker curl jq make
cd "$ROOT" || exit 1
guard_clean_host

WORK=$(mktemp -d "${TMPDIR:-/tmp}/oib-backup-test.XXXXXX")
STATE="$WORK/state"
STAMP="acceptance_$(date +%Y%m%d_%H%M%S)"

cleanup() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ -n "${OIB_TEST_ARTIFACTS:-}" ]; then
    # Everything but the other components' archives, which are large and unrelated.
    mkdir -p "$OIB_TEST_ARTIFACTS" && tar -C "$WORK" --exclude='./backups/[!l]*' -cf - . | tar -C "$OIB_TEST_ARTIFACTS" -xf - \
      && warn "work files kept in $OIB_TEST_ARTIFACTS"
  fi
  if [ "${KEEP:-0}" = 1 ]; then
    warn "KEEP=1: stack left running; backups in $WORK"
  else
    phase "Cleanup"
    teardown_all
    rm -rf "$WORK"
  fi
  cleanup_env
  exit $rc
}
trap cleanup EXIT
ensure_env

phase "Install"
make --no-print-directory install >"$WORK/install.log" 2>&1 || { tail -30 "$WORK/install.log"; die "make install failed"; }
make --no-print-directory install-profiling >>"$WORK/install.log" 2>&1 || { tail -30 "$WORK/install.log"; die "make install-profiling failed"; }
wait_ready with-profiling

phase "Seed"
seed_run "$STATE" with-profiling

phase "Failed and interrupted backups leave the stack running"
backup_failure_checks

phase "Backup (while data is being written)"
write_load_start "$WORK/load"
sleep 5
# Docker's own pause events say when each component was frozen: the cutoff for
# which writes its archive must hold.
pause_events_start "$WORK/pause-events"
make --no-print-directory backup BACKUP_DIR="$WORK/backups" TIMESTAMP="$STAMP" 2>&1
write_load_stop
pause_events_stop
log "load written during the backup: $(grep -c ' log ' "$WORK/load") log lines, $(grep -c ' trace ' "$WORK/load") traces"
for c in prometheus loki tempo grafana pyroscope; do
  [ -s "$WORK/backups/${c}_$STAMP.tar.gz" ] || die "backup file missing: ${c}_$STAMP.tar.gz"
  [ -O "$WORK/backups/${c}_$STAMP.tar.gz" ] || die "backup file not owned by the invoking user: ${c}_$STAMP.tar.gz"
done
wait_ready with-profiling   # every component was paused during its backup
# Control: every acknowledged load line is in the live Loki before the wipe. If
# this fails, a missing line later is not the backup's fault.
check loki-load-live-before-wipe 60 load_logs_present "$WORK/load" "$(date +%s%3N)"
load_report
docker logs oib-loki >"$WORK/loki-before-wipe.log" 2>&1

phase "Wipe and reinstall"
teardown_all
if docker volume ls --format '{{.Name}}' | grep -qE '^oib-'; then die "volumes still present after uninstall"; fi
make --no-print-directory install >>"$WORK/install.log" 2>&1 || die "reinstall failed"
make --no-print-directory install-profiling >>"$WORK/install.log" 2>&1 || die "reinstall of profiling failed"
wait_ready with-profiling

phase "Control: fresh volumes do not have the data"
verify_absent "$STATE"

phase "Restore"
RESTORE_SINCE=$(date +%s)
make --no-print-directory restore-all STAMP="$STAMP" BACKUP_DIR="$WORK/backups" YES=1
wait_ready with-profiling
check restore-clean-recovery 1 no_recovery_errors "$RESTORE_SINCE"
[ -s "$WORK/recovery-errors.txt" ] && cat "$WORK/recovery-errors.txt"
if [ -s "$WORK/recovery-notes.txt" ]; then log "self-healing recovery messages (not failures):"; cat "$WORK/recovery-notes.txt"; fi
# Writes acknowledged before a component was frozen must be in its archive.
# Loki acknowledges a push once it is in its WAL; spans travel through Alloy's
# batch processor first, so traces get a 10 s allowance. A write in flight
# during the freeze is acknowledged after it and rightly not in the archive.
# (The cutoff used to be when a pipe reader saw make print "Backing up loki...";
# that reader lagged, so it sometimes fell after the freeze and counted those
# in-flight writes as lost.)
LOKI_PAUSED=$(paused_at loki "$WORK/pause-events") || die "no pause event recorded for oib-loki"
TEMPO_PAUSED=$(paused_at tempo "$WORK/pause-events") || die "no pause event recorded for oib-tempo"
check loki-load-before-backup   60 load_logs_present   "$WORK/load" "$LOKI_PAUSED"
check tempo-load-before-backup  60 load_traces_present "$WORK/load" "$(( TEMPO_PAUSED - 10000 ))"
if [ -s "$WORK/load-missing.logs" ]; then
  load_report
  loki_loss_diagnose "$WORK/backups/loki_$STAMP.tar.gz" "$WORK/load" "$WORK/pause-events"
  sed 's/^/    /' "$WORK/loki-diagnosis.txt"
  docker logs --since "$RESTORE_SINCE" oib-loki >"$WORK/loki-after-restore.log" 2>&1
  log "Loki's WAL replay after the restore:"
  grep -iE 'wal|replay|recover|checkpoint' "$WORK/loki-after-restore.log" | cut -c1-240 | tail -15 | sed 's/^/    /'
else
  load_report
fi

phase "Verify restored data"
verify_persisted "$STATE"

phase "Verify the stack works"
verify_functional with-profiling

summary
