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
# Outcome: status file says "OK|SKIP|FAIL <timestamp> <detail>"; FAIL also raises a macOS notification.
# Exit: 0 ok or skipped (drive absent), 1 failure.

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

mkdir -p "$HOME/Library/Logs" "$SCRATCH"

# log <message>: timestamped line to the log. Never logs conversation content, only paths and counts.
log() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$*" >> "$LOG"; }

# finish <OK|SKIP|FAIL> <detail> <exit code>: write the one-line status, alert on FAIL, release the lock, exit.
finish() {
  local state="$1" detail="$2" code="$3"
  printf '%s %s %s\n' "$state" "$(date '+%Y-%m-%dT%H:%M:%S')" "$detail" > "$STATUS"
  log "$state: $detail"
  if [ "$state" = "FAIL" ]; then
    osascript -e "display notification \"$detail\" with title \"Carnivore vault USB copy FAILED\"" >/dev/null 2>&1 \
      || log "could not raise the notification"
  fi
  command rmdir "$LOCK" 2>/dev/null
  exit "$code"
}

# command mkdir is an atomic lock (bare mkdir is aliased -pv in agent shells and never blocks)
if ! command mkdir "$LOCK" 2>/dev/null; then
  log "another run holds $LOCK, exiting"; exit 0
fi

# Never create /Volumes/Backup: skip unless it is a real mount point with the drive's own filing folder.
if ! mount | grep -q " on $USB_ROOT ("; then finish SKIP "$USB_ROOT not mounted" 0; fi
[ -d "$USB_ROOT/manual-backups" ] || finish FAIL "$USB_ROOT/manual-backups missing, refusing to create folders at the drive top" 1
[ -f "$VAULT/vault-offload.json" ] || finish FAIL "vault ledger missing at $VAULT" 1

log "start: $VAULT -> $DEST"
umask 077
command mkdir -p "$DEST" || finish FAIL "cannot create $DEST (permission or TCC?)" 1
chmod 700 "$DEST_PARENT" "$DEST"

# -a keeps times; --exclude .staging (the vault's in-flight scratch). No --delete of any kind.
SIZE_BEFORE=$(du -sk "$DEST" 2>/dev/null | awk '{print $1}')
if ! /usr/bin/rsync -a --exclude '.staging/' "$VAULT/" "$DEST/" >> "$LOG" 2>&1; then
  finish FAIL "rsync failed, see $LOG" 1
fi
# Lock the copy: 700 on every directory, 600 on every file (the vault itself is 700 at its top).
find "$DEST" -type d -exec chmod 700 {} + 2>>"$LOG"
find "$DEST" -type f -exec chmod 600 {} + 2>>"$LOG"
log "copy done, $(du -sk "$DEST" | awk '{print $1}') KB (was ${SIZE_BEFORE:-0} KB)"

# Verify from the manifests: hashes and sizes of every chunk and file, read from the USB copy. --sample 0 restores nothing.
if ! RESULT=$("$PY" -I "$CHECK" --vault "$DEST" --scratch "$SCRATCH" --sample 0 2>>"$LOG"); then
  finish FAIL "verify failed: ${RESULT:-no output} (see $SCRATCH/check-results.json)" 1
fi
log "verify: $RESULT"
finish OK "$(printf '%s' "$RESULT" | sed -E 's/.*"rows": ([0-9]+), "ok": ([0-9]+), "files": ([0-9]+).*/rows=\1 ok=\2 files=\3/') target=$DEST" 0
