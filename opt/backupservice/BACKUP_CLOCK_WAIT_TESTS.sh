#!/bin/bash
# nas-backup scheduled-run -- BUG-072 sibling clock-wait fixture suite.
#
# Drives the REAL script's scheduled entry point with every state, lock and
# publish path redirected to a scratch dir and a timedatectl shim that
# answers "no" a set number of times, then "yes". A fresh force flag makes
# the run owed, and the backup's own run lock is held by the harness, so a
# run that gets past the clock step stops at "another run already in
# progress" -- proof it passed the clock without ever reaching a capture.
# Every command a capture would run (findmnt, rsync, zfs, age, sgdisk,
# sanoid, zpool) is one shim that only records its call in $R/forbidden
# and fails, and the dataset and site paths are in $R, so even a copy
# whose lock logic is broken cannot touch vault, /recovery or
# /var/lib/nas-*. B7 proves the shim is reached once the guards are
# passed: the capture's first external call, the boot-disk lookup's
# findmnt, is a shim hit.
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
cat > "$R/bin/forbidden" <<'EOF'
#!/bin/sh
echo "$0 $*" >> "$FORBIDDEN_LOG"
exit 1
EOF
chmod +x "$R/bin/timedatectl" "$R/bin/forbidden"
mkdir -p "$R/site" "$R/ds"
# A valid site login from the start, so a copy whose lock logic is broken
# would walk into the capture and hit the shim -- which is what B6 counts.
echo testadmin > "$R/site/admin-user"
export NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file NAS_BACKUP_STATE_DIR=$R/state \
  NAS_MAINT_RUN_LOCK=$R/maint/.run.lock NAS_RECOVERY_DIR=$R/recovery \
  NAS_EVENTS_LOG=$R/conky/health-events.log NAS_BACKUP_LAST_FILE=$R/conky/backup-last \
  NAS_CLOCK_POLL=1 CLOCK_COUNT=$R/count \
  NAS_RSYNC=$R/bin/forbidden NAS_ZFS=$R/bin/forbidden NAS_AGE=$R/bin/forbidden \
  NAS_SGDISK=$R/bin/forbidden NAS_SANOID=$R/bin/forbidden NAS_ZPOOL=$R/bin/forbidden \
  NAS_FINDMNT=$R/bin/forbidden \
  NAS_BACKUP_DS=$R/ds NAS_SITE=$R/site FORBIDDEN_LOG=$R/forbidden.log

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
PAST='force request not run: another backup run is in progress'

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

# ---------- B5: a 0 poll falls back to 10 s, never loops on a 0 step ----------
# Wait 1 s with poll 0: the fallback poll sleeps once past the cap. Without
# the fallback the loop spins on `sleep 0` and timeout returns 124 (the
# shim's sync point is set far beyond what a spinning loop reaches in 30 s).
reset 99999999 1
# timeout wraps the script itself, so a spinning copy is the process it
# kills (KILL after 5 s more, in case the copy ignores TERM).
NAS_CLOCK_POLL=0 flock "$R/state/.run.lock" timeout -k 5 30 sh "$SCRIPT" scheduled-run > "$R/out" 2>&1
check B5 0 "$?" "wait 1 / poll 0 exits after one fallback poll"
check B5b 1 "$(has 'after 1s wait')" "cap decline"

# ---------- B6: nothing above reached a capture command ----------
check B6 0 "$(cat "$R/forbidden.log" 2>/dev/null | wc -l)" "no capture command was called"

# ---------- B7: control -- past every guard, the shim IS reached ----------
# Clock synced at once, no lock held, a fresh force flag and the same site
# login B1-B6 had: the run goes into the capture, whose first command is a
# shim.
reset 0 5
sh "$SCRIPT" scheduled-run > "$R/out" 2>&1
check B7 1 "$([ -s "$R/forbidden.log" ] && echo 1 || echo 0)" "capture commands go to the shim"
check B7b 0 "$(grep -vc "^$R/bin/forbidden " "$R/forbidden.log")" "and only to the shim"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
