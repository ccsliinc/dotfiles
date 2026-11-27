#!/bin/bash
# Function: carnivore-vault-usb-copy
# Purpose: Nightly verified copy of Carnivore's offload vault onto the Backup USB drive (issue #3398)
# Usage: carnivore-vault-usb-copy.sh
# Platform: macOS (run at 03:30 by ~/Library/LaunchAgents/com.jsugamele.carnivore-vault-usb-copy.plist, under nice)
# Dependencies: rsync, the Carnivore repo venv (verification reuses scripts/maintenance/offload_restore_check.py)
# Version: 1.0
#
# Joe, 2026-11-27: "yes nightly usb copy and lock it to 700".
# The vault is content-addressed and, for purged conversations, the only copy. So this is ADD-ONLY:
# rsync never gets --delete, a blob removed from the vault stays on the USB copy (no same-night loss;
# an owner-run cleanup of the USB copy is the only way anything leaves it). No file is ever removed here.
# After the copy, the check script re-reads every manifest, chunk hash and size FROM THE USB COPY.
# Time budget: a Carnivore command automation is killed at 300 s, so a nightly run must finish well under that. A full manifest verify of the
# whole vault over USB takes longer, so each night verifies (a) every file this run's rsync copied or changed, mapped to its conversations, and
# (b) a rotating slice: conversations whose index (sorted uuid order) mod 7 equals day-of-year mod 7, so all of them are re-read at least once a week.
# A time guard stops the verify at VERIFY_BUDGET_S; conversations not reached are written to a pending list and verified FIRST the next night.
# Outcome: status file says "OK|PARTIAL|SKIP|FAIL <timestamp> <detail>" in EVERY path (a "RUNNING" line is written at the start, so a hard kill
# leaves a trace); the same line goes to stdout; FAIL also raises a macOS notification.
# Exit: 0 ok or skipped (drive absent), 1 failure, 3 PARTIAL (copy fine, verify cut short by the time guard).

set -uo pipefail

VAULT="$HOME/Library/Application Support/Carnivore/vault"
USB_ROOT="/Volumes/Backup"
# Filing rule (README-FILING.md): agent copies go in manual-backups/<kind>/. One rolling mirror, so no date suffix.
DEST_PARENT="$USB_ROOT/manual-backups/carnivore-vault"
DEST="$DEST_PARENT/vault"
REPO="$HOME/Development/Org/Tooling/CloudeCode"
CHECK="$REPO/scripts/maintenance/offload_restore_check.py"
PY="$REPO/venv/bin/python3"
LOG="$HOME/Library/Logs/carnivore-vault-usb-copy.log"
STATUS="$HOME/Library/Logs/carnivore-vault-usb-copy.status"
SCRATCH="$HOME/Library/Caches/carnivore-vault-usb-copy"
LOCK="$HOME/Library/Caches/carnivore-vault-usb-copy.lock"
CHANGED="$SCRATCH/changed-paths.txt"   # vault-relative paths rsync wrote this run
PENDING="$SCRATCH/pending-uuids.txt"   # conversations a time-guarded run did not reach
STARTED=$SECONDS
VERIFY_BUDGET_S=230                    # stop starting conversations when the whole run is this old (hard cap is 300 s)
SLICE_MOD=7
EXIT_PARTIAL=3

mkdir -p "$HOME/Library/Logs" "$SCRATCH"

# log <message>: timestamped line to the log. Never logs conversation content, only paths and counts.
log() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$*" >> "$LOG"; }

# finish <OK|PARTIAL|SKIP|FAIL> <detail> <exit code>: write the one-line status, print it, alert on FAIL, release the lock, exit.
finish() {
  local state="$1" detail="$2" code="$3" line
  line="$state $(date '+%Y-%m-%dT%H:%M:%S') $detail elapsed=$((SECONDS - STARTED))s"
  printf '%s\n' "$line" > "$STATUS"
  printf '%s\n' "$line"
  log "$state: $detail"
  if [ "$state" = "FAIL" ]; then
    osascript -e "display notification \"$detail\" with title \"Carnivore vault USB copy FAILED\"" >/dev/null 2>&1 \
      || log "could not raise the notification"
  fi
  command rmdir "$LOCK" 2>/dev/null
  exit "$code"
}

# A run killed at the automation's 300 s cap never releases its lock; no run lasts 30 minutes, so an older lock is stale and is broken.
if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +30 2>/dev/null)" ]; then
  log "breaking stale lock $LOCK (older than 30 minutes)"; command rmdir "$LOCK" 2>/dev/null
fi

# command mkdir is an atomic lock (bare mkdir is aliased -pv in agent shells and never blocks)
if ! command mkdir "$LOCK" 2>/dev/null; then
  log "another run holds $LOCK, exiting"; exit 0
fi

# A kill (the automation's cap sends a signal) still leaves a FAIL status; a SIGKILL cannot be caught, so the RUNNING line covers that.
trap 'finish FAIL "killed by a signal (timeout?) after $((SECONDS - STARTED))s" 1' TERM INT HUP
printf 'RUNNING %s started\n' "$(date '+%Y-%m-%dT%H:%M:%S')" > "$STATUS"

# Never create /Volumes/Backup: skip unless it is a real mount point with the drive's own filing folder.
if ! mount | grep -q " on $USB_ROOT ("; then finish SKIP "$USB_ROOT not mounted" 0; fi
[ -d "$USB_ROOT/manual-backups" ] || finish FAIL "$USB_ROOT/manual-backups missing, refusing to create folders at the drive top" 1
[ -f "$VAULT/vault-offload.json" ] || finish FAIL "vault ledger missing at $VAULT" 1

log "start: $VAULT -> $DEST"
umask 077
command mkdir -p "$DEST" || finish FAIL "cannot create $DEST (permission or TCC?)" 1
chmod 700 "$DEST_PARENT" "$DEST"

# -a keeps times; --exclude .staging (the vault's in-flight scratch). No --delete of any kind.
# --out-format lists every path written (">f" = a file copied or changed); only paths reach CHANGED, never content.
SIZE_BEFORE=$(du -sk "$DEST" 2>/dev/null | awk '{print $1}')
if ! /usr/bin/rsync -a --exclude '.staging/' --out-format='%i %n' "$VAULT/" "$DEST/" > "$SCRATCH/rsync-out.txt" 2>>"$LOG"; then
  finish FAIL "rsync failed, see $LOG" 1
fi
grep '^>f' "$SCRATCH/rsync-out.txt" | sed 's/^[^ ]* //' > "$CHANGED"
N_CHANGED=$(wc -l < "$CHANGED" | tr -d ' ')
# Lock the copy: 700 on every directory, 600 on every file (the vault itself is 700 at its top).
find "$DEST" -type d -exec chmod 700 {} + 2>>"$LOG"
find "$DEST" -type f -exec chmod 600 {} + 2>>"$LOG"
log "copy done, $(du -sk "$DEST" | awk '{print $1}') KB (was ${SIZE_BEFORE:-0} KB), $N_CHANGED file(s) written"

# Verify from the manifests, read from the USB copy: changed files + carried-over leftovers + today's mod-7 slice. --sample 0 restores nothing.
SLICE_REM=$((10#$(date +%j) % SLICE_MOD))
DEADLINE=$((VERIFY_BUDGET_S - (SECONDS - STARTED)))
RESULT=$("$PY" -I "$CHECK" --vault "$DEST" --scratch "$SCRATCH" --sample 0 --changed-paths "$CHANGED" \
  --slice "$SLICE_MOD" "$SLICE_REM" --include-uuids "$PENDING" --left-out "$PENDING.new" --deadline "$DEADLINE" 2>>"$LOG")
RC=$?
[ -f "$PENDING.new" ] && command mv -f "$PENDING.new" "$PENDING"
log "verify rc=$RC: $RESULT"
# jget <key>: one integer from the checker's one-line JSON summary.
jget() { printf '%s' "$RESULT" | sed -nE "s/.*\"$1\": ([0-9]+).*/\1/p"; }
COUNTS="changed_files=$N_CHANGED slice=$SLICE_REM/$SLICE_MOD selected=$(jget selected) verified=$(jget rows) ok=$(jget ok) files=$(jget files) left_out=$(jget left_out)"
case "$RC" in
  0) finish OK "$COUNTS target=$DEST" 0 ;;
  "$EXIT_PARTIAL") finish PARTIAL "time guard hit, $(jget left_out) conversation(s) left for the next run (listed in $PENDING); $COUNTS" "$EXIT_PARTIAL" ;;
  *) finish FAIL "verify failed rc=$RC: ${RESULT:-no output} (see $SCRATCH/check-results.json)" 1 ;;
esac
