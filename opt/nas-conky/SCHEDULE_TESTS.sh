#!/bin/bash
# SCHEDULE_TESTS.sh -- nas-maint's owed computation: the hazard-3 drive
# count gate against suspend and skip, the per-anchor retry cap,
# `status`'s two owed lines, and `run --force` against the run lock.
#
# Sources a scratch copy of the REAL script with only its command dispatch
# removed, against a scratch state dir. The clock is a `date` shim on PATH
# pinned to $FAKE_NOW, as in SHORT_EARLY_TESTS; it passes every -d call to
# the real date, so code under test must build its dates from an epoch.
# zpool is a shim that fails, so no pool is touched; the drives are names
# in NAS_SMART_DRIVES.
#
# SCRIPT=<path> runs the suite against another copy. Controls: b67c56f's
# nas-maint fails G1, G1b, G1d, G1e, R2, R3, W1, W2 and W4; d80b154's
# fails F1; a copy with the run-lock check moved above the phase-file
# check fails F3.
set -u
export TZ=America/Los_Angeles
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-maint}
R=$(mktemp -d) || exit 1
case "$R" in /tmp/?*) ;; *) echo "refusing to run: scratch dir '$R' is not under /tmp"; exit 1 ;; esac
PASS=0; FAIL=0
trap 'rm -rf "${R:?}"' EXIT
mkdir -p "$R/bin" "$R/maint" "$R/conky" "$R/run"

LIB=$R/lib.sh
n=$(grep -n '^cmd="\${1:-}"$' "$SCRIPT" | tail -1 | cut -d: -f1)
[ -n "$n" ] || { echo "dispatch line not found"; exit 2; }
head -n $((n - 1)) "$SCRIPT" > "$LIB"

cat > "$R/bin/date" <<'EOF'
#!/bin/sh
for a in "$@"; do case "$a" in -d|-d*|--date*) exec /bin/date "$@" ;; esac; done
exec /bin/date -d "@$FAKE_NOW" "$@"
EOF
printf '#!/bin/sh\nexit 1\n' > "$R/bin/zpool"
printf '#!/bin/sh\nexit 0\n' > "$R/bin/logger"
printf '#!/bin/sh\necho yes\n' > "$R/bin/timedatectl"
# For the force cases: a pool with no resilver, and a systemctl that
# logs its argv.
printf '#!/bin/sh\necho "  scan: scrub repaired 0B in 01:00:00 with 0 errors"\n' > "$R/bin/zpool-idle"
printf '#!/bin/sh\necho "$*" >> "%s/systemctl.log"\nexit 0\n' "$R" > "$R/bin/systemctl-log"
chmod +x "$R/bin/"*
export PATH="$R/bin:$PATH" NAS_ZPOOL=$R/bin/zpool NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file \
  NAS_MAINT_STATE_DIR=$R/maint NAS_STATE_DIR=$R/conky NAS_RUN_DIR=$R/run \
  NAS_SYSTEMCTL=$R/bin/systemctl-log NAS_SMART_DRIVES="/dev/fake/a /dev/fake/b" LIB
for v in NAS_ZPOOL NAS_TIMEDATECTL NAS_MAINT_STATE_DIR NAS_STATE_DIR NAS_RUN_DIR NAS_SYSTEMCTL; do
	eval "val=\${$v:-}"
	case "$val" in
		"$R"/*) ;;
		*) echo "refusing to run: $v=$val is not inside $R"; exit 1 ;;
	esac
done

check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
ep() { /bin/date -d "$1" +%s; }
at() { export FAKE_NOW=$(ep "$1"); }
in_lib() { sh -c '. "$LIB"; '"$1" 2>>"$R/err"; }
# seed <short_anchor_ts> <extra shell>: bootstrapped state, scrub and long
# closed at their candidates, short at the given anchor; extra runs last
seed() {
  rm -f "$R/maint/state"
  in_lib 'now=$(now_epoch); load_state_fresh; ensure_bootstrapped >/dev/null 2>&1
    state_lock_acquire; load_state_fresh
    SHORT_ANCHOR_TS='"$1"'; SHORT_DISP=satisfied
    SCRUB_ANCHOR_TS=$(candidate_anchor_for scrub "$now"); SCRUB_DISP=satisfied
    LONG_ANCHOR_TS=$(candidate_anchor_for long "$now"); LONG_DISP=satisfied
    LONG_DRIVE_COUNT=2
    '"${2:-}"'
    commit_state "$(build_state_content)"; state_lock_release'
}
owed() { in_lib 'load_state_fresh; reconcile_and_compute_owed "$(now_epoch)"; echo $OWED_SHORT$OWED_SCRUB$OWED_LONG'; }
fail_short() { in_lib 'load_state_fresh; reconcile_and_compute_owed "$(now_epoch)"; mark_task_result short failed'; }
key() { sed -n "s/^$1: //p" "$R/maint/state"; }
status_line() { in_lib 'cmd_status' | grep "^$1:" ; }

SUN13=$(ep '2026-12-13 03:00'); SUN20=$(ep '2026-12-20 03:00'); SUN6=$(ep '2026-12-06 03:00')

echo "G: hazard-3 drive-count gate on a long-window night"
# 2027-01-17 is a long anchor (status: "long: next due 2027-01-17").
# Two days in, inside its 14-day tolerance; the anchor already satisfied,
# the recorded count 1, two drives now.
G='2027-01-19 10:00'
at "$G"; seed "$(ep '2027-01-17 03:00')" 'LONG_DRIVE_COUNT=1'
check G0 001 "$(owed)" "count changed: long owed (guard)"
seed "$(ep '2027-01-17 03:00')" 'LONG_DRIVE_COUNT=1; LONG_SUSPEND_UNTIL=$((now + 3600))'
check G1 000 "$(owed)" "a suspend holds against the gate"
seed "$(ep '2027-01-17 03:00')" 'LONG_DRIVE_COUNT=1; LONG_DISP=skipped'
check G1b 000 "$(owed)" "a skip holds against the gate"
seed "$(ep '2027-01-17 03:00')" 'LONG_DRIVE_COUNT=1; LONG_SUSPEND_UNTIL=$((now + 3600)); LONG_FORCED=1'
check G1c 001 "$(owed)" "forced overrides the suspend (guard)"
seed "$(ep '2027-01-17 03:00')" 'LONG_DRIVE_COUNT=1'
in_lib 'cmd_suspend long 24' >/dev/null; rc=$?
check G1d "0 1" "$rc $([ "$(key long_suspend_until)" -gt "$FAKE_NOW" ] && echo 1 || echo 0)" \
  "nas-maint suspend long accepted on a hazard-3 night"
seed "$(ep '2027-01-17 03:00')" 'LONG_DRIVE_COUNT=1'
in_lib 'cmd_skip long' >/dev/null; rc=$?
check G1e "0 skipped 000" "$rc $(key long_disp) $(owed)" "nas-maint skip long accepted, and holds"

echo "R: the retry cap is per anchor"
at '2026-12-20 10:00'; seed "$SUN13"
fail_short; fail_short; fail_short
check R1 "3 000" "$(key short_fail_count) $(owed)" "three failures cap this anchor (guard)"
at '2026-12-27 03:00:05'
check R2 100 "$(owed)" "the next anchor is owed again"
fail_short
check R3 1 "$(key short_fail_count)" "a failure on the new anchor counts from 1"

echo "W: status owed lines"
at '2026-12-19 10:00'; seed "$SUN13"
check W1 "owed tonight: short" "$(status_line 'owed tonight')" "Saturday: Sunday 03:00 owes short"
check W2 "owed now: nothing" "$(status_line 'owed now')" "Saturday: nothing owed right now"
at '2026-12-20 10:00'; seed "$SUN20"
check W3 "owed tonight: nothing" "$(status_line 'owed tonight')" "after Sunday's run (guard)"
# DST end: 2026-11-01 01:00 repeats. Saturday evening before it; that
# Sunday is also November's first, the scrub anchor.
at '2026-10-31 20:00'; seed "$(ep '2026-10-25 03:00')"
check W4 "owed tonight: scrub, short" "$(status_line 'owed tonight')" "Saturday before a DST change"

echo "F: run --force and the run lock"
LOCK=$R/maint/.run.lock
force() { : > "$R/systemctl.log"; NAS_ZPOOL=$R/bin/zpool-idle in_lib 'cmd_run short --force'; }
# -o: the lock fd is closed in the child, so killing flock releases it
hold() {
  rm -f "$R/held"
  flock -o "$LOCK" sh -c "touch '$R/held'; exec sleep 30" & HOLDER=$!
  i=0; while [ ! -e "$R/held" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
}
release() {
  pkill -P "$HOLDER" 2>/dev/null; kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
  i=0; until flock -n "$LOCK" true || [ "$i" -ge 50 ]; do sleep 0.1; i=$((i + 1)); done
}
at '2026-12-19 10:00'; seed "$SUN13"
hold
out=$(force); rc=$?
check F1 "0 1 0 1" "$rc $(printf '%s\n' "$out" | grep -c 'holds the maintenance run lock') $(wc -l < "$R/systemctl.log") $(key short_forced)" \
  "lock held: says so, starts nothing, task stays forced"
release
out=$(force); rc=$?
check F2 "0 1 start nas-maint.service" "$rc $(printf '%s\n' "$out" | grep -c 'starting now (forced)') $(cat "$R/systemctl.log")" \
  "lock free: starts the unit (guard)"
echo scrub > "$R/run/nas-maint.current-phase"
hold
out=$(force); rc=$?
check F3 "0 1 0" "$rc $(printf '%s\n' "$out" | grep -c 'ALREADY RUNNING') $(wc -l < "$R/systemctl.log")" \
  "phase file and lock held: the phase check answers first"
release
rm -f "$R/run/nas-maint.current-phase"

[ -s "$R/err" ] && { echo "stderr from the script:"; head -n 20 "$R/err"; }
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
