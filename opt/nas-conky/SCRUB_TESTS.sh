#!/bin/bash
# SCRUB_TESTS.sh -- nas-maint's scrub phase outcome (completed / failed /
# stopped by the operator or a resilver) as the maintenance window records
# it, and scrub reconciliation from `zpool history -i`.
#
# Sources the script's functions (a copy cut above the dispatch line, as
# SELFTEST_TESTS does). Touches nothing real: zpool, smartctl, logger,
# systemd-notify, systemctl and timedatectl are fakes in $R/bin; every
# state, run and events path is in $R, and the suite refuses to start if
# one is not.
#
# The fake zpool answers `status` from a script: call N prints $R/st.N if
# it exists, else $R/st.last. One poll cycle reads status three times
# (scan_check, resilver_check, the progress parse). A hook file names the
# status call on which the real `nas-maint suspend scrub` / `skip scrub`
# command runs, so the deferral lands between polls as it would live.
# `history -i` prints $R/history.
#
# Phase checks run the whole run_maintenance_window with only scrub owed,
# so what is checked is what the window records, not the phase's rc.
#
# SCRIPT=<path> runs the suite against another copy. Controls:
# b67c56f's nas-maint fails S2, S2b, S3, S4, S4d, S6, S6b, S6c, S7b and
# H1; a copy whose start-failure branch never fires (so a failed resume
# on a paused pool reads as a hand pause) fails S5, S5b and S5c; one
# without the paused case fails S2b, S2c and S2d; one that never clears
# forced on an operator stop fails S4b and S4e; one without the
# `scan setup func=` reset fails H1b; one without the `scan cancelled`
# rule fails H1c.
set -u
export TZ=America/Los_Angeles
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-maint}
R=$(mktemp -d) || exit 1
case "$R" in /tmp/?*) ;; *) echo "refusing to run: scratch dir '$R' is not under /tmp"; exit 1 ;; esac
PASS=0; FAIL=0
trap 'rm -rf "${R:?}"' EXIT
mkdir -p "$R/bin"

LIB=$R/lib.sh
n=$(grep -n '^cmd="\${1:-}"$' "$SCRIPT" | tail -1 | cut -d: -f1)
[ -n "$n" ] || { echo "dispatch line not found"; exit 2; }
head -n $((n - 1)) "$SCRIPT" > "$LIB"

cat > "$R/bin/zpool" <<'EOF'
#!/bin/sh
case "$1" in
	status)
		c=$(( $(cat "$FR/stcount" 2>/dev/null || echo 0) + 1 )); echo "$c" > "$FR/stcount"
		if [ "$(cat "$FR/suspend_at" 2>/dev/null)" = "$c" ]; then
			sh -c '. "$1"; cmd_suspend scrub 24' _ "$FLIB" >> "$FR/hook.out" 2>&1
		fi
		if [ "$(cat "$FR/skip_at" 2>/dev/null)" = "$c" ]; then
			sh -c '. "$1"; cmd_skip scrub' _ "$FLIB" >> "$FR/hook.out" 2>&1
		fi
		echo "  pool: vault"
		echo " state: ONLINE"
		if [ -f "$FR/st.$c" ]; then cat "$FR/st.$c"; else cat "$FR/st.last"; fi ;;
	scrub)
		echo "scrub $*" >> "$FR/calls.log"
		[ "$2" = vault ] && [ -f "$FR/scrubfail" ] && { echo "cannot scrub vault: I/O error"; exit 1; }
		exit 0 ;;
	history) cat "$FR/history" 2>/dev/null ;;
	iostat) printf '              capacity     operations     bandwidth\npool        alloc   free   read  write   read  write\nvault        1T     2T      0      0      0      0\n' ;;
esac
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$R/bin/smartctl"
printf '#!/bin/sh\necho "$*" >> "$FR/journal.log"\n' > "$R/bin/logger"
printf '#!/bin/sh\nexit 0\n' > "$R/bin/notify"
printf '#!/bin/sh\necho yes\n' > "$R/bin/timedatectl"
chmod +x "$R/bin/"*

export PATH="$R/bin:$PATH" FR=$R FLIB=$LIB \
  NAS_SMARTCTL=$R/bin/smartctl NAS_ZPOOL=$R/bin/zpool NAS_SYSTEMD_NOTIFY=$R/bin/notify \
  NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file NAS_MAINT_STATE_DIR=$R/maint NAS_STATE_DIR=$R/conky \
  NAS_RUN_DIR=$R/run NAS_POLL_INTERVAL=0 NAS_SYSTEMCTL=$R/bin/notify NAS_SMART_DRIVES=/dev/fake/d1
for v in NAS_SMARTCTL NAS_ZPOOL NAS_SYSTEMD_NOTIFY NAS_TIMEDATECTL NAS_MAINT_STATE_DIR \
         NAS_STATE_DIR NAS_RUN_DIR NAS_SYSTEMCTL; do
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
zdate() { /bin/date -d "@$1" '+%a %b %e %T %Y'; }   # zpool status's date form
NOW=$(/bin/date +%s)
RUNNING="  scan: scrub in progress since $(zdate "$NOW")"
DONE_NEW="  scan: scrub repaired 0B in 00:01:25 with 0 errors on $(zdate $((NOW + 30)))"
DONE_OLD="  scan: scrub repaired 0B in 00:01:25 with 0 errors on $(zdate $((NOW - 86400)))"
PAUSED="  scan: scrub paused since $(zdate "$NOW")"
CANCELED="  scan: scrub canceled on $(zdate "$NOW")"
RESILVERED="  scan: resilvered 1G in 00:10:00 with 0 errors on $(zdate $((NOW + 30)))"

# reset [forced]: fresh state; the scrub anchor open (closed last month)
reset() {
  rm -rf "${R:?}/maint" "${R:?}/conky" "${R:?}/run" "${R:?}"/st.* "${R:?}"/*.log \
    "${R:?}/stcount" "${R:?}/suspend_at" "${R:?}/skip_at" "${R:?}/scrubfail" \
    "${R:?}/history" "${R:?}/hook.out"
  mkdir -p "$R/maint" "$R/conky/heartbeats" "$R/run"
  sh -c '. "$1"; now=$(now_epoch); load_state_fresh; ensure_bootstrapped >/dev/null 2>&1
    state_lock_acquire; load_state_fresh
    SCRUB_ANCHOR_TS=$(( $(candidate_anchor_for scrub "$now") - 40 * 86400 )); SCRUB_DISP=satisfied
    SCRUB_FORCED=$2
    commit_state "$(build_state_content)"; state_lock_release' _ "$LIB" "${1:-0}" 2>>"$R/err"
}
# status <polls-running> <final line>: running for that many poll cycles,
# then the final line on every later call
status() {
  i=1
  while [ "$i" -le $(( $1 * 3 )) ]; do echo "$RUNNING" > "$R/st.$i"; i=$((i + 1)); done
  echo "$2" > "$R/st.last"
}
# window: one maintenance window owing scrub only
window() {
  timeout -k 5 120 sh -c '. "$1"; now=$(now_epoch); load_state_fresh
    SHORT_CANDIDATE=$(candidate_anchor_for short "$now")
    SCRUB_CANDIDATE=$(candidate_anchor_for scrub "$now")
    LONG_CANDIDATE=$(candidate_anchor_for long "$now")
    now=$(now_epoch); WINDOW_START_TS=$now
    OWED_SHORT=0; OWED_SCRUB=1; OWED_LONG=0; TEST=""
    run_maintenance_window "$now"' _ "$LIB" > "$R/res" 2>>"$R/err"
}
key() { sed -n "s/^$1: //p" "$R/maint/state"; }
cand() { sh -c '. "$1"; candidate_anchor_for scrub "$(now_epoch)"' _ "$LIB"; }
open() { [ "$(key scrub_anchor_ts)" -lt "$(cand)" ] && echo open || echo closed; }
events() { cat "$R/conky/health-events.log" 2>/dev/null | grep -c -- "$1"; }
# health-events lines are ts<TAB>sev<TAB>source<TAB>message
sev2() { cat "$R/conky/health-events.log" 2>/dev/null | awk -F'\t' '$2 == 2' | grep -c .; }
jlog() { cat "$R/journal.log" 2>/dev/null | grep -c -- "$1"; }

echo "S1: a scrub that completes closes the anchor"
reset; status 1 "$DONE_NEW"; window
check S1 closed "$(open)" "anchor closed (guard)"
check S1b 0 "$(key scrub_fail_count)" "no failure (guard)"

echo "S2: a scrub paused by hand is not done and not a failure"
reset; status 1 "$PAUSED"; window
check S2 open "$(open)" "anchor left open"
check S2b 1 "$(jlog 'scrub paused by hand')" "journal names the pause"
check S2c 0 "$(key scrub_fail_count)" "no failure (guard)"
check S2d 0 "$(sev2)" "no sev-2 event"

echo "S3: a scrub cancelled by hand leaves the anchor open"
reset; status 1 "$CANCELED"; window
check S3 open "$(open)" "anchor left open"
check S3b 0 "$(key scrub_fail_count)" "no failure (guard)"

echo "S4: suspend mid-scrub is a decline, not a failure"
reset 1; status 3 "$PAUSED"; echo 4 > "$R/suspend_at"; window
check S4 0 "$(key scrub_fail_count)" "no failure"
check S4b 0 "$(key scrub_forced)" "operator stop clears forced"
check S4c 1 "$(grep -c 'scrub -p vault' "$R/calls.log" 2>/dev/null)" "paused, not cancelled (guard)"
# Seeded forced (a GUI scrub-now): past the scrub's tolerance, `skip`
# refuses an unforced scrub as not currently due.
reset 1; status 3 "$CANCELED"; echo 4 > "$R/skip_at"; window
check S4d "0 skipped" "$(key scrub_fail_count) $(key scrub_disp)" "skip mid-scrub: no failure, cycle skipped"
check S4f 1 "$(grep -c 'scrub -s vault' "$R/calls.log" 2>/dev/null)" "the skip path cancelled it (guard)"
reset 1; status 1 "$PAUSED"; window
check S4e 0 "$(key scrub_forced)" "a hand pause clears forced"

echo "S5: a failed start on a paused pool is a failure, not a pause"
reset; status 0 "$PAUSED"; touch "$R/scrubfail"; window
check S5 1 "$(events 'scrub could not start (rc=1)')" "start failure event (guard)"
check S5b 1 "$(key scrub_fail_count)" "counted (guard)"
check S5c 0 "$(jlog 'scrub paused by hand')" "not read as a hand pause"

echo "S6: a completion older than the phase is no completion"
reset; status 1 "$DONE_OLD"; window
check S6 1 "$(key scrub_fail_count)" "counted as a failure"
check S6b 1 "$(events 'scrub phase ended with no completion record')" "sev-2 event names it"
check S6c open "$(open)" "anchor open (guard)"

echo "S7: a resilver that took over is not a failure and keeps forced"
reset 1; status 1 "$RESILVERED"; window
check S7 0 "$(key scrub_fail_count)" "no failure"
check S7b 1 "$(key scrub_forced)" "forced kept"

echo "H: scrub reconciliation from zpool history -i"
hdate() { /bin/date -d "@$1" '+%Y-%m-%d.%H:%M:%S'; }
recon() {
  timeout -k 5 60 sh -c '. "$1"; now=$(now_epoch); load_state_fresh
    reconcile_and_compute_owed "$now"' _ "$LIB" >/dev/null 2>>"$R/err"
}
C=$(cand)
reset; printf '%s [txg:1] scan setup func=1 mintxg=0 maxtxg=9\n%s (1428ms) ioctl scrub\n%s zpool scrub vault\n%s [txg:2] scan done errors=0\n' \
  "$(hdate $((C + 3600)))" "$(hdate $((C + 3602)))" "$(hdate $((C + 3602)))" "$(hdate $((C + 3700)))" > "$R/history"
recon
check H1 "$C" "$(key scrub_anchor_ts)" "func=1 + scan done credits the anchor"
# A resilver that replaces a scrub (setup func=1, then func=2, then one
# scan done): the done belongs to the resilver.
reset; printf '%s [txg:1] scan setup func=1 mintxg=0 maxtxg=9\n%s [txg:2] scan setup func=2 mintxg=1 maxtxg=9\n%s [txg:3] scan done errors=0\n' \
  "$(hdate $((C + 3600)))" "$(hdate $((C + 3650)))" "$(hdate $((C + 3700)))" > "$R/history"
recon
check H1b open "$(open)" "a resilver that replaced a scrub is not credited"
# A cancelled scrub, then a scan done with no setup line of its own.
reset; printf '%s [txg:1] scan setup func=1 mintxg=0 maxtxg=9\n%s [txg:2] scan cancelled errors=0\n%s [txg:3] scan done errors=0\n' \
  "$(hdate $((C + 3600)))" "$(hdate $((C + 3650)))" "$(hdate $((C + 3700)))" > "$R/history"
recon
check H1c open "$(open)" "a cancelled scrub is not credited"

[ -s "$R/err" ] && { echo "stderr from the script:"; head -n 20 "$R/err"; }
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
