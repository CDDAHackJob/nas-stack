#!/bin/bash
# nas-maint scheduled-run -- BUG-072 clock-wait fixture suite.
#
# Drives the REAL script's service entry point with every state path
# redirected to a scratch dir and shims for timedatectl (answers "no" a
# set number of times, then "yes"), systemd-notify (records watchdog
# pings), logger (journal lines go to a file, never the live journal) and
# zpool (prints nothing, so the run stops at the resilver gate's
# "status unavailable" decline, which beats -- proof the run got past the
# clock step without touching any pool). Never touches vault or
# /var/lib/nas-*. What this cannot prove: a real boot ahead of
# timesyncd; that arrives only at a real boot after a missed 03:00.
#
# SCRIPT=<path> runs the suite against another copy (the pre-fix backup is
# the control: C2 and C4 must FAIL against it).
set -u
# Repo-relative default: the tree mirrors the install paths, so this finds
# the checkout's script, or /usr/local/bin's once installed.
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-maint}
R=$(mktemp -d)
PASS=0; FAIL=0
trap 'rm -rf "$R"' EXIT

mkdir -p "$R/bin" "$R/maint" "$R/conky/heartbeats" "$R/run"
cat > "$R/bin/timedatectl" <<'EOF'
#!/bin/sh
# answers "no" until $SYNC_AFTER calls have been made, then "yes"
n=$(cat "$CLOCK_COUNT" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$CLOCK_COUNT"
[ "$n" -gt "$SYNC_AFTER" ] && echo yes || echo no
EOF
printf '#!/bin/sh\necho "$*" >> "$NOTIFY_LOG"\n' > "$R/bin/systemd-notify"
printf '#!/bin/sh\nfor a; do m=$a; done; echo "$m" >> "$JOURNAL_LOG"\n' > "$R/bin/logger"
printf '#!/bin/sh\nexit 1\n' > "$R/bin/zpool"
chmod +x "$R/bin/"*

export PATH="$R/bin:$PATH" \
  NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file NAS_SYSTEMD_NOTIFY=$R/bin/systemd-notify \
  NAS_ZPOOL=$R/bin/zpool NAS_MAINT_STATE_DIR=$R/maint NAS_STATE_DIR=$R/conky \
  NAS_RUN_DIR=$R/run NAS_CLOCK_POLL=1 \
  CLOCK_COUNT=$R/count NOTIFY_LOG=$R/notify JOURNAL_LOG=$R/journal

HB=$R/conky/heartbeats/maint
reset() {  # reset <sync-after> <wait-s>
  rm -f "$R/count" "$R/notify" "$R/journal" "$HB" "$R/maint/"*
  export SYNC_AFTER=$1 NAS_CLOCK_WAIT=$2
}
run() { sh "$SCRIPT" scheduled-run > "$R/out" 2>&1; echo $?; }
# cat | grep -c always prints exactly one count, file present or not
pings() { cat "$R/notify" 2>/dev/null | grep -c '^WATCHDOG=1$'; }
jgrep() { cat "$R/journal" 2>/dev/null | grep -c -- "$1"; }
hb() { [ -s "$HB" ] && echo beat || echo none; }
check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}

# ---------- C1: clock already synced -> no wait, normal path ----------
reset 0 5
check C1 0 "$(run)" "exits 0"
check C1b beat "$(hb)" "normal path reached, heartbeat written"
check C1c 0 "$(jgrep 'waiting for NTP sync')" "no wait journalled"
check C1d 0 "$(pings)" "no watchdog pings"

# ---------- C2: sync arrives on the 4th check -> waits, then runs ----------
reset 3 10
check C2 0 "$(run)" "exits 0"
check C2b beat "$(hb)" "heartbeat written after the wait"
check C2c 1 "$(jgrep 'waiting for NTP sync, up to 10s')" "wait start journalled"
check C2d 1 "$(jgrep 'clock NTP-synchronized after ~3s wait')" "wait outcome journalled"
check C2e 3 "$(pings)" "one watchdog ping per poll step"

# ---------- C3: never syncs -> declines at the cap, writes nothing ----------
reset 999 3
check C3 0 "$(run)" "exits 0"
check C3b none "$(hb)" "no heartbeat from an unsynced clock"
check C3c 1 "$(jgrep 'declined: clock not NTP-synchronized after 3s wait')" "cap decline journalled"
check C3d 3 "$(pings)" "pings until the cap"
check C3e 0 "$(ls "$R/maint" | grep -cv '^\.run\.lock$')" "no state file written"

# ---------- C4: the run lock is free while waiting ----------
reset 999 4
sh "$SCRIPT" scheduled-run > "$R/out" 2>&1 &
pid=$!
for _ in $(seq 1 30); do [ "$(jgrep 'waiting for NTP sync')" = 1 ] && break; sleep 0.1; done
touch "$R/maint/.run.lock"
flock -n "$R/maint/.run.lock" true && free=free || free=held
kill -0 "$pid" 2>/dev/null && alive=waiting || alive=gone
check C4 waiting "$alive" "run is still waiting at the probe"
check C4b free "$free" "concurrent try-lock succeeds during the wait"
wait "$pid"

# ---------- C5: synced but lock held elsewhere -> BUG-052 beat kept ----------
reset 0 5
touch "$R/maint/.run.lock"
flock "$R/maint/.run.lock" sh -c "sh '$SCRIPT' scheduled-run > '$R/out' 2>&1; echo \$? > '$R/rc'"
check C5 0 "$(cat "$R/rc")" "exits 0 on lock loss"
check C5b beat "$(hb)" "lock-loss decline still beats"

# ---------- C6: bad overrides fall back, never loop on a 0 step ----------
reset 999 0
export NAS_CLOCK_POLL=0
check C6 0 "$(timeout 20 sh "$SCRIPT" scheduled-run > "$R/out" 2>&1; echo $?)" "wait 0 / poll 0 exits promptly"
check C6b 1 "$(jgrep 'after 0s wait')" "immediate cap decline"
check C6c none "$(hb)" "no heartbeat"
export NAS_CLOCK_POLL=1

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
