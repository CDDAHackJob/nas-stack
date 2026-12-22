#!/bin/bash
# SELFTEST_TESTS.sh -- nas-maint's self-test phase (run_selftest_phase,
# wait_for_drives, classify_result) and the scrub-start failure message.
#
# Sources the script's functions (a copy cut above the dispatch line, as
# SHORT_EARLY_TESTS does) and calls the phases directly. Touches nothing
# real: smartctl, zpool, logger, systemd-notify and timedatectl are fakes in
# $R/bin; the fake drives are names in NAS_SMART_DRIVES with per-drive state
# under $R/drv; every state, run and events path is in $R, and the suite
# refuses to start if one is not.
#
# The fake smartctl follows the verified ATA behaviour: `-t` on a drive
# already testing is refused with exit 4 and the running test continues;
# `-X` ends a run with an "Aborted by host" row; remaining-% stays at 90
# for the whole run (the worst case for a stall detector), then the run
# writes its row on the read that finds it done.
#
# SCRIPT=<path> runs the suite against another copy. Controls: the
# pre-change nas-maint fails T1, T2, T3, T4, T5, T6, T7, T7e, T8, T9, T10,
# T12 and T13; b67c56f's nas-maint (24-wide status cut) fails T14 and
# T14b. A copy whose stall counter resets on an unreadable cycle fails
# T7e; a copy whose abort also stops a test found running fails T9d.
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

cat > "$R/bin/smartctl" <<'EOF'
#!/bin/sh
for a; do dev=$a; done
d=${dev##*/}; D="$FR/drv/$d"
echo "$d $*" >> "$FR/calls.log"
[ -f "$FR/slow" ] && sleep 1
get() { cat "$D/$1" 2>/dev/null || echo "${2:-}"; }
put() { echo "$2" > "$D/$1"; }
addrow() {  # addrow <desc> <status>: newest first
	lt=$(( $(get lt 100) + 1 )); put lt "$lt"
	{ printf '%s|%s|%s\n' "$1" "$2" "$lt"; cat "$D/rows" 2>/dev/null; } > "$D/rows.new"
	mv "$D/rows.new" "$D/rows"
}
case "$1" in
	-c)
		e=$(get cempty 0)
		if [ "$e" -gt 0 ]; then put cempty $((e - 1)); exit 0; fi
		# cflip: every other read comes back empty (a flaky stuck drive)
		if [ -f "$D/cflip" ]; then
			f=$(get flipstate 0); put flipstate $((1 - f))
			[ "$f" -eq 1 ] && exit 0
		fi
		mode=$(get mode idle)
		if [ "$mode" = running ]; then
			left=$(get left 1)
			if [ "$left" -le 0 ]; then
				addrow "$(get ttype)" "$(get result 'Completed without error')"
				put mode idle; mode=idle
			else
				put left $((left - 1))
				printf 'Self-test execution status:      ( 249)\tSelf-test routine in progress...\n'
				printf '\t\t\t\t\t90%% of test remaining.\n'
			fi
		fi
		[ "$mode" = idle ] && printf 'Self-test execution status:      (   0)\tThe previous self-test routine completed\n'
		printf 'Short self-test routine \nrecommended polling time: \t (   1) minutes.\n'
		printf 'Extended self-test routine\nrecommended polling time: \t ( 862) minutes.\n'
		;;
	-l)
		e=$(get lempty 0)
		if [ "$e" -gt 0 ]; then put lempty $((e - 1)); exit 0; fi
		echo "Num  Test_Description    Status                  Remaining  LifeTime(hours)  LBA_of_first_error"
		i=1
		while IFS='|' read -r desc st lt; do
			[ -n "$desc" ] || continue
			# smartctl 7.4's own layout: Status is 29 wide
			printf '#%2s  %-19s %-29s 00%%  %8s         -\n' "$i" "$desc" "$st" "$lt"
			i=$((i + 1))
		done < "$D/rows"
		;;
	-t)
		tn=$(( $(cat "$FR/tcount" 2>/dev/null || echo 0) + 1 )); echo "$tn" > "$FR/tcount"
		[ "$(cat "$FR/resilver_at" 2>/dev/null)" = "$tn" ] && touch "$FR/resilver"
		# The suspend `nas-maint suspend long 24` records, written through
		# the script's own state functions (the command itself refuses
		# outside a long window, and today is not in one).
		[ "$(cat "$FR/suspend_at" 2>/dev/null)" = "$tn" ] && sh -c '. "$1"
			state_lock_acquire; load_state_fresh
			LONG_SUSPEND_UNTIL=$(( $(now_epoch) + 86400 ))
			commit_state "$(build_state_content)"; state_lock_release' _ "$FLIB" >> "$FR/suspend.out" 2>&1
		[ -f "$D/refuse" ] && { echo "refused"; exit 4; }
		[ "$(get mode idle)" = running ] && { echo "Can't start self-test without aborting current test"; exit 4; }
		case "$2" in
			short) put ttype "Short offline"; put left "$(get slen 1)" ;;
			long) put ttype "Extended offline"; put left "$(get llen 2)" ;;
		esac
		put result "Completed without error"
		put mode running
		;;
	-X)
		if [ "$(get mode idle)" = running ]; then
			addrow "$(get ttype)" "Aborted by host"; put mode idle
		fi
		;;
esac
exit 0
EOF
cat > "$R/bin/zpool" <<'EOF'
#!/bin/sh
case "$1" in
	status)
		if [ -f "$FR/resilver" ]; then echo "  scan: resilver in progress since Sun Dec 20 03:01:00 2026"
		else echo "  scan: none requested"; fi ;;
	iostat) printf '              capacity     operations     bandwidth\npool        alloc   free   read  write   read  write\nvault        1T     2T      0      0      0      0\n' ;;
	scrub) [ -f "$FR/scrubfail" ] && { echo "cannot scrub vault: I/O error"; exit 1; } ;;
esac
exit 0
EOF
printf '#!/bin/sh\necho "$*" >> "$FR/journal.log"\n' > "$R/bin/logger"
printf '#!/bin/sh\ndate +%%s.%%N >> "$FR/notify.log"\n' > "$R/bin/notify"
printf '#!/bin/sh\necho yes\n' > "$R/bin/timedatectl"
chmod +x "$R/bin/"*

export PATH="$R/bin:$PATH" FR=$R FLIB=$LIB \
  NAS_SMARTCTL=$R/bin/smartctl NAS_ZPOOL=$R/bin/zpool NAS_SYSTEMD_NOTIFY=$R/bin/notify \
  NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file NAS_MAINT_STATE_DIR=$R/maint NAS_STATE_DIR=$R/conky \
  NAS_RUN_DIR=$R/run NAS_POLL_INTERVAL=0 NAS_SYSTEMCTL=$R/bin/notify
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
# reset <drive>...: fresh state, idle drives with one old row of each type
reset() {
  rm -rf "${R:?}/drv" "${R:?}/maint" "${R:?}/conky" "${R:?}/run" "${R:?}"/*.log \
    "${R:?}/tcount" "${R:?}/resilver" "${R:?}/resilver_at" "${R:?}/suspend_at" \
    "${R:?}/scrubfail" "${R:?}/slow" "${R:?}/res"
  mkdir -p "$R/maint" "$R/conky/heartbeats" "$R/run"
  NAS_SMART_DRIVES=""
  for d; do
    mkdir -p "$R/drv/$d"
    printf 'Short offline|Completed without error|90\nExtended offline|Completed without error|50\n' > "$R/drv/$d/rows"
    NAS_SMART_DRIVES="$NAS_SMART_DRIVES /dev/fake/$d"
  done
  export NAS_SMART_DRIVES
  # A real window only runs a phase that is owed: leave short and long owed
  # (closed one cycle back), so suspend/skip accept them as a live run would.
  sh -c '. "$1"; now=$(now_epoch); load_state_fresh; ensure_bootstrapped >/dev/null 2>&1
    state_lock_acquire; load_state_fresh
    LONG_ANCHOR_TS=$(( $(candidate_anchor_for long "$now") - 100 * 86400 )); LONG_DISP=satisfied
    SHORT_ANCHOR_TS=$(( $(candidate_anchor_for short "$now") - 7 * 86400 )); SHORT_DISP=satisfied
    commit_state "$(build_state_content)"; state_lock_release' _ "$LIB" 2>>"$R/err"
}
set_() { echo "$3" > "$R/drv/$1/$2"; }   # set_ <drive> <key> <value>
phase() {  # phase <short|long> [timeout]: runs it, result in $R/res
  timeout -k 5 "${2:-120}" sh -c '. "$1"; RUN_START_EPOCH=$(now_epoch); run_selftest_phase "$2"' _ "$LIB" "$1" \
    > "$R/res" 2>>"$R/err"
  echo $? > "$R/rc"
}
res() { tail -1 "$R/res" 2>/dev/null; }
# counts read through cat, so a file nobody wrote counts 0, not nothing
calls() { cat "$R/calls.log" 2>/dev/null | grep -c -- "^$1 $2"; }
events() { cat "$R/conky/health-events.log" 2>/dev/null | grep -c -- "$1"; }
jlog() { cat "$R/journal.log" 2>/dev/null | grep -c -- "$1"; }

# ---------- T1: empty -c at entry never earns a PASS from an old row ----------
reset d1; set_ d1 cempty 1; phase long
check T1 1 "$(calls d1 '-t long')" "the long test is issued in a retry round"
check T1b DONE "$(res)" "then passes"

# ---------- T2: empty pre-read, same ----------
reset d1; set_ d1 lempty 1; phase long
check T2 1 "$(calls d1 '-t long')" "the long test is issued in a retry round"
check T2b DONE "$(res)" "then passes"

# ---------- T3: a run found at entry is read; an interrupted one is retried ----------
reset d1; set_ d1 mode running; set_ d1 ttype "Extended offline"; set_ d1 left 2
set_ d1 result "Interrupted (host reset)"; phase long
check T3 1 "$(calls d1 '-t long')" "interrupted run: the long test is issued"
check T3b DONE "$(res)" "then passes"

# ---------- T4: a short test found in a long phase does not count ----------
reset d1; set_ d1 mode running; set_ d1 ttype "Short offline"; set_ d1 left 1; phase long
check T4 1 "$(calls d1 '-t long')" "the long test is issued after it"
check T4b DONE "$(res)" "then passes"

# ---------- T5: a long test found in a short phase is waited for and counts ----------
reset d1 d2; set_ d1 mode running; set_ d1 ttype "Extended offline"; set_ d1 left 60; phase short
check T5 2 "$(calls d1 '-l')" "pre-read and post-run read of the running drive"
check T5b 0 "$(events 'could not complete')" "no stall, no sev-2"
check T5c 0 "$(calls d1 '-t')" "no test issued over it"
check T5d DONE "$(res)" "the short phase passes"

# ---------- T6: a healthy long run holding one value for 100 polls ----------
reset d1; set_ d1 llen 100; phase long
check T6 0 "$(jlog 'stalled')" "no stall"
check T6b 1 "$(calls d1 '-t long')" "no retry -t"
check T6c DONE "$(res)" "passes"

# ---------- T7: a short phase with a drive that never answers -c ----------
reset d1 d2; set_ d2 cempty 999999; phase short 120
check T7 0 "$(cat "$R/rc")" "ends on its own (timeout not reached)"
check T7b FAILED "$(res)" "FAILED"
check T7c 1 "$(events 'drive d2 self-test could not complete')" "one sev-2 for that drive"
check T7d 0 "$(events 'drive d1 ')" "none for the healthy drive"

# ---------- T7e: a stuck drive whose -c alternates empty / in progress ----------
reset d1 d2; set_ d2 slen 999999; set_ d2 cflip 1; phase short 120
check T7e 0 "$(cat "$R/rc")" "ends on its own (timeout not reached)"
check T7f FAILED "$(res)" "FAILED"

# ---------- T8: a resilver starting during a retry round ----------
reset d1; set_ d1 cempty 1; echo 1 > "$R/resilver_at"; phase long
check T8 DEFERRED "$(res)" "deferred"
check T8b 1 "$(calls d1 '-X')" "the running retry test is aborted"

# ---------- T9: a suspend issued during a retry round ----------
reset d1 d2; set_ d1 cempty 1; echo 1 > "$R/suspend_at"
set_ d2 mode running; set_ d2 ttype "Extended offline"; set_ d2 left 999999; phase long
check T9 DEFERRED "$(res)" "deferred"
check T9b 1 "$(calls d1 '-X')" "the running retry test is aborted"
check T9c 1 "$(events 'long test aborted; suspended until')" "and the event says why"
check T9d 0 "$(calls d2 '-X')" "a test found running (not ours) is left alone"

# ---------- T10: a refused retry -t is carried, not waited on ----------
reset d1; set_ d1 cempty 1; set_ d1 refuse 1; phase long
check T10 1 "$(jlog 'retry: smartctl -t long')" "journal says the retry did not issue"
check T10b FAILED "$(res)" "FAILED after the retries"

# ---------- T12: a failed scrub start logs zpool's own line ----------
reset d1; touch "$R/scrubfail"
timeout -k 5 60 sh -c '. "$1"; run_scrub_phase' _ "$LIB" >/dev/null 2>>"$R/err"
check T12 1 "$(events 'scrub could not start (rc=1): cannot scrub vault: I/O error')" "event quotes zpool"
check T12b 0 "$(events 'scan:')" "no zpool status text"

# ---------- T13: the watchdog is pinged between every drive ----------
reset d1 d2 d3 d4 d5 d6; for d in d1 d2 d3 d4 d5 d6; do set_ "$d" llen 0; done
# A ping just before and just after the phase brackets it, as the window's
# own pings do, so a long stretch at the start or end counts too.
touch "$R/slow"
timeout -k 5 300 sh -c '. "$1"; RUN_START_EPOCH=$(now_epoch); notify_watchdog
  run_selftest_phase long; notify_watchdog' _ "$LIB" > "$R/res" 2>>"$R/err"
gap=$(awk 'NR > 1 { g = $1 - p; if (g > m) m = g } { p = $1 } END { printf "%d", m + 0.999 }' "$R/notify.log")
check T13 1 "$([ "$gap" -le 5 ] && echo 1 || echo 0)" "longest gap between pings ${gap}s (limit 5)"

# ---------- T14: a 29-character status is read whole ----------
# Asserted on the parser directly: through the phase, a misread failure
# reads INCOMPLETE, the retry's fresh row passes, and the phase ends DONE
# either way.
reset d1
printf 'Short offline|Completed: electrical failure|101\n' > "$R/drv/d1/rows"
row=$(sh -c '. "$1"; newest_selftest_row "$($NAS_SMARTCTL -l selftest /dev/fake/d1)"' _ "$LIB" 2>>"$R/err")
check T14 "Short offline|Completed: electrical failure|00% 101 -" \
  "$(printf '%s' "$row" | tr -s ' ')" "status read whole, rest from Remaining"
cls=$(sh -c '. "$1"; classify_result old "$2" short ""' _ "$LIB" "$row" 2>>"$R/err")
check T14b DEFINITIVE "$cls" "electrical failure is a definitive failure"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
