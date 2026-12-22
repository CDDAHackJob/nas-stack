#!/bin/bash
# BUG-074 writer-lock fixture suite: append_health_line in all five
# health-events writers.
#
# L1-L2 are static: the five copies of append_health_line must be
# byte-identical, and no writer may append to the log outside it. L3-L8
# extract the function from nas-maint (identical everywhere by L1) and
# drive it against a scratch log. L9 races four writers through the helper
# against the REAL archive step (nas-maint scheduled-run, harness as in
# EVENTS_ARCHIVE_TESTS.sh) and requires every line to survive. Never touches
# vault or /var/lib/nas-*.
#
# DIR=<path> points L1-L2 at another set of copies (the pre-fix scripts are
# the control: L1 and L2 must FAIL against them). UNLOCKED=1 makes L9 race
# plain unlocked appends instead -- the control for the race test, which
# must then lose lines.
set -u
# Repo-relative default: the tree mirrors the install paths, so the five
# writers are found in the checkout's usr/local/bin, or /usr/local/bin's.
TOP=$(cd "$(dirname "$0")/../.." && pwd)
DIR=${DIR:-$TOP/usr/local/bin}
MAINT=${MAINT:-$DIR/nas-maint}
W="$DIR/nas-feed-zpool $DIR/nas-feed-smart $DIR/nas-maint $DIR/nas-maint-finalize $DIR/nas-backup"
R=$(mktemp -d)
PASS=0; FAIL=0
trap 'rm -rf "$R"' EXIT
check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
fn() { sed -n '/^append_health_line() {/,/^}/p' "$1"; }

# ---------- L1: five identical copies ----------
n=0; distinct=$(for f in $W; do fn "$f" | md5sum; done | sort -u | grep -c '')
for f in $W; do [ -n "$(fn "$f")" ] && n=$((n + 1)); done
check L1 5 "$n" "every writer defines append_health_line"
check L1b 1 "$distinct" "all five copies byte-identical"

# ---------- L2: no append to the log outside the helper ----------
# Any `>>` onto the log variable, outside the helper body, is an unlocked
# write. The helper's own `>> "$1"` lines are excluded by deleting its body.
bad=0
for f in $W; do
  c=$(sed '/^append_health_line() {/,/^}/d' "$f" | grep -c '>> *"\$\(LOG_FILE\|EVENTS_LOG\)"')
  bad=$((bad + c))
done
check L2 0 "$bad" "no direct appends to the log remain"

# Extract once for the behaviour checks.
fn "$MAINT" > "$R/helper.sh"
LOG=$R/l/health-events.log
mkdir -p "$R/l"
app() { sh -c '. "$1"; shift; append_health_line "$@"' _ "$R/helper.sh" "$@"; }

# ---------- L3: format ----------
app "$LOG" 1700000001.5 2 smart 'msg with spaces'
check L3 "$(printf '1700000001.5\t2\tsmart\tmsg with spaces')" "$(cat "$LOG")" "one tab-separated line"

# ---------- L4: waits while the lock is held ----------
: > "$LOG"
flock "$LOG.lock" sleep 2 &
lk=$!; sleep 0.3
app "$LOG" 1700000002 2 smart waited &
ap=$!; sleep 0.7
check L4 0 "$(grep -c '' "$LOG")" "no line while the lock is held"
wait $lk $ap
check L4b 1 "$(grep -c waited "$LOG")" "line lands once the lock frees"

# ---------- L5: lock held past 10 s -> appended anyway ----------
: > "$LOG"
flock "$LOG.lock" sleep 13 &
lk=$!; sleep 0.3
start=$(date +%s)
app "$LOG" 1700000003 3 zpool timeout-path
rc=$?
waited=$(( $(date +%s) - start ))
check L5 0 "$rc" "returns 0"
check L5b 1 "$(grep -c timeout-path "$LOG")" "line appended after the 10 s wait"
check L5c yes "$([ $waited -ge 9 ] && [ $waited -le 12 ] && echo yes || echo no)" "gave up after ~10 s (${waited}s)"
wait $lk

# ---------- L6: lock file unopenable -> appended anyway ----------
: > "$LOG"; rm -f "$LOG.lock"
ln -s /nonexistent/dir/x "$LOG.lock"
app "$LOG" 1700000004 2 smart no-lockfile 2>/dev/null
check L6 0 "$?" "returns 0"
check L6b 1 "$(grep -c no-lockfile "$LOG")" "line appended without the lock"
rm -f "$LOG.lock"

# ---------- L7: flock missing -> appended anyway ----------
: > "$LOG"
env PATH=/nonexistent /bin/sh -c '. "$1"; shift; append_health_line "$@"' _ "$R/helper.sh" "$LOG" 1700000005 2 smart no-flock 2>/dev/null
check L7 0 "$?" "returns 0"
check L7b 1 "$(grep -c no-flock "$LOG")" "line appended with no flock on PATH"

# ---------- L8: write failure -> non-zero, so callers journal it ----------
app "$R/nonexistent/health-events.log" 1700000006 2 smart nowhere 2>/dev/null
check L8 yes "$([ $? -ne 0 ] && echo yes || echo no)" "returns non-zero when the line cannot be written"

# ---------- L9: four writers race the real archive step; nothing lost ----------
C=$R/conky
mkdir -p "$R/bin" "$R/maint" "$C/heartbeats" "$R/run"
printf '#!/bin/sh\necho yes\n' > "$R/bin/timedatectl"
printf '#!/bin/sh\nexit 0\n' > "$R/bin/systemd-notify"
printf '#!/bin/sh\nexit 0\n' > "$R/bin/logger"
printf '#!/bin/sh\nexit 1\n' > "$R/bin/zpool"
# Slow awk: widens the archive step's read-to-rename window to ~0.3 s so a
# writer that ignores the lock reliably lands a line in the copy being
# replaced. Without it the window is too narrow for the UNLOCKED control to
# lose anything, and a clean L9 would prove nothing.
printf '#!/bin/sh\nsleep 0.3\nexec %s "$@"\n' "$(command -v awk)" > "$R/bin/awk"
chmod +x "$R/bin/"*
LOG=$C/health-events.log
: > "$LOG"
# Every writer line is unacked (ts far above the mark) except one acked
# line per batch, so each archive pass really rewrites the file.
echo 1700000000 > "$C/events-ack"
writer() {  # writer <id>
  i=1
  while [ $i -le 150 ]; do
    if [ "${UNLOCKED:-}" = 1 ]; then
      printf '%s\t%s\t%s\t%s\n' "1800000000.$1$i" 2 race "w$1-$i" >> "$LOG"
      printf '%s\t%s\t%s\t%s\n' "1600000000.$1$i" 2 race "acked" >> "$LOG"
    else
      sh -c '. "$1"; shift; append_health_line "$@"' _ "$R/helper.sh" "$LOG" "1800000000.$1$i" 2 race "w$1-$i"
      sh -c '. "$1"; shift; append_health_line "$@"' _ "$R/helper.sh" "$LOG" "1600000000.$1$i" 2 race acked
    fi
    i=$((i + 1))
    sleep 0.05   # pace the writers so they overlap many archive passes
  done
}
archpass() {
  env PATH="$R/bin:$PATH" NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file \
    NAS_SYSTEMD_NOTIFY=$R/bin/systemd-notify NAS_ZPOOL=$R/bin/zpool \
    NAS_MAINT_STATE_DIR=$R/maint NAS_STATE_DIR=$C NAS_RUN_DIR=$R/run \
    sh "$MAINT" scheduled-run > /dev/null 2>&1
  rm -f "$R/maint/"*
}
# The archive loop runs until every writer has finished, so the two
# always overlap whatever the writers' speed.
( while [ ! -e "$R/writers-done" ]; do archpass; done ) &
arch=$!
pids=""
for id in 1 2 3 4; do writer $id & pids="$pids $!"; done
wait $pids
touch "$R/writers-done"
wait $arch
check L9a yes "$([ "$(cat "$C/health-events.archive" 2>/dev/null | grep -c '	race	acked')" -gt 0 ] && echo yes || echo no)" "archive passes overlapped the writers"
archpass   # one last pass after the writers stop
check L9 600 "$(grep -c '	race	w' "$LOG")" "all 600 unacked lines still in the live log"
check L9b 600 "$(cat "$LOG" "$C/health-events.archive" 2>/dev/null | grep -c '	race	acked')" "all 600 acked lines in the live log or the archive"
check L9c 0 "$(grep -c '	race	acked' "$LOG")" "the archive step really ran (no acked line left after the final pass)"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
