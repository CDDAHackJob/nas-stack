#!/bin/bash
# nas-backup scheduled-run -- BUG-072 sibling clock-wait fixture suite.
#
# Drives the REAL script's scheduled entry point with every state, lock and
# publish path redirected to a scratch dir and a timedatectl shim that
# answers "no" a set number of times, then "yes". A fresh force flag makes
# the run owed, and the backup's own run lock is held by the harness, so a
# run that gets past the clock step stops at "another run already in
# progress; force request kept" -- proof it passed the clock without ever
# reaching a capture. Never touches vault, /recovery or /var/lib/nas-*.
# What this cannot prove: a real boot ahead of timesyncd.
#
# SCRIPT=<path> runs the suite against another copy (the pre-fix backup is
# the control: B2, B3 and B4 must FAIL against it).
set -u
# Repo-relative default: the tree mirrors the install paths, so this finds
# the checkout's script, or /usr/local/bin's once installed.
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-backup}
R=$(mktemp -d)
PASS=0; FAIL=0
trap 'rm -rf "$R"' EXIT
mkdir -p "$R/bin" "$R/state" "$R/maint" "$R/recovery" "$R/conky"

cat > "$R/bin/timedatectl" <<'EOF'
#!/bin/sh
n=$(cat "$CLOCK_COUNT" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$CLOCK_COUNT"
[ "$n" -gt "$SYNC_AFTER" ] && echo yes || echo no
EOF
chmod +x "$R/bin/timedatectl"
export NAS_TIMEDATECTL=$R/bin/timedatectl NAS_BACKUP_STATE_DIR=$R/state \
  NAS_MAINT_RUN_LOCK=$R/maint/.run.lock NAS_RECOVERY_DIR=$R/recovery \
  NAS_EVENTS_LOG=$R/conky/health-events.log NAS_BACKUP_LAST_FILE=$R/conky/backup-last \
  NAS_CLOCK_POLL=1 CLOCK_COUNT=$R/count

check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
reset() {  # reset <sync-after> <wait-s>
  rm -f "$R/count" "$R/out"; touch "$R/state/.force" "$R/state/.run.lock"
  export SYNC_AFTER=$1 NAS_CLOCK_WAIT=$2
}
# run_locked: scheduled-run with the backup run lock held by the harness
run_locked() {
  flock "$R/state/.run.lock" sh -c "sh '$SCRIPT' scheduled-run > '$R/out' 2>&1; echo \$? > '$R/rc'"
  cat "$R/rc"
}
has() { cat "$R/out" 2>/dev/null | grep -c -- "$1"; }
PAST='another run already in progress; force request kept'

# ---------- B1: clock already synced -> no wait ----------
reset 0 5
check B1 0 "$(run_locked)" "exits 0"
check B1b 1 "$(has "$PAST")" "got past the clock step"
check B1c 0 "$(has 'waiting for NTP sync')" "no wait"

# ---------- B2: sync on the 4th check -> waits, then proceeds ----------
reset 3 10
check B2 0 "$(run_locked)" "exits 0"
check B2b 1 "$(has 'waiting for NTP sync, up to 10s')" "wait start reported"
check B2c 1 "$(has 'clock NTP-synchronized after ~3s wait')" "wait outcome reported"
check B2d 1 "$(has "$PAST")" "got past the clock step after the wait"

# ---------- B3: never syncs -> cap decline, nothing consumed ----------
reset 999 3
check B3 0 "$(run_locked)" "exits 0"
check B3b 1 "$(has 'declined, clock not NTP-synchronized after 3s wait')" "cap decline reported"
check B3c 0 "$(has "$PAST")" "never reached the locks"
check B3d yes "$([ -f "$R/state/.force" ] && echo yes || echo no)" "force flag left in place"
check B3e 0 "$(ls "$R/state" | grep -cv '^\.\(force\|run\.lock\)$')" "no state file written"

# ---------- B4: both locks free while waiting ----------
reset 999 4
sh "$SCRIPT" scheduled-run > "$R/out" 2>&1 &
pid=$!
for _ in $(seq 1 30); do [ "$(has 'waiting for NTP sync')" = 1 ] && break; sleep 0.1; done
touch "$R/maint/.run.lock"
kill -0 "$pid" 2>/dev/null && alive=waiting || alive=gone
flock -n "$R/state/.run.lock" true && a=free || a=held
flock -n "$R/maint/.run.lock" true && b=free || b=held
check B4 waiting "$alive" "run is still waiting at the probe"
check B4b free "$a" "backup run lock free during the wait"
check B4c free "$b" "nas-maint run lock free during the wait"
wait "$pid"

# ---------- B5: bad overrides fall back, never loop on a 0 step ----------
reset 999 0
check B5 0 "$(NAS_CLOCK_POLL=0 timeout 20 bash -c "$(declare -f run_locked); SCRIPT='$SCRIPT' R='$R' run_locked")" "wait 0 / poll 0 exits promptly"
check B5b 1 "$(has 'after 0s wait')" "immediate cap decline"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
