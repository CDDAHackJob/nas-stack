#!/bin/bash
# nas-backup fixed-anchor suite (BUG-075): a forced run never moves the
# weekly Friday anchor; it counts for the next Friday only from 3 days
# before it, and is otherwise an extra backup.
#
# Drives a scratch copy of the REAL script whose capture and auxiliary
# steps are replaced by stubs (the stub records each capture); everything
# else -- compute_owed, state file, locks, force flag, skip, status -- is
# the real code. The clock is a `date` shim pinned to $FAKE_NOW, and
# `systemctl start` is a shim that runs the scheduled entrypoint in the
# foreground, so `run --force` exercises the real flag path. Never touches
# vault, /recovery or /var/lib/nas-*.
#
# SCRIPT=<path> runs the suite against another copy. The pre-BUG-075
# script is the control: it must FAIL the checks marked (control) below.
# A copy without sweep-2's E5 (malformed anchor read as corrupt and
# written back raw) fails every L check but L5; one without E3's outcome
# report fails B4b.
set -u
# The DST cases below use US Pacific transitions; pinning the zone makes
# them mean the same on any machine (the zone is a test fixture).
export TZ=America/Los_Angeles
# Repo-relative default: the tree mirrors the install paths, so this finds
# the checkout's script, or /usr/local/bin's once installed.
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-backup}
R=$(mktemp -d)
PASS=0; FAIL=0
trap 'rm -rf "$R"' EXIT
mkdir -p "$R/bin" "$R/state" "$R/maint" "$R/recovery" "$R/conky"

# Scratch copy: stub the capture, then dispatch as usual.
T=$R/nas-backup
grep -v '^main "\$@"$' "$SCRIPT" > "$T"
cat >> "$T" <<'EOF'
do_capture_and_derive() {
	echo "$FAKE_NOW" >> "$CAPTURES"
	[ -f "$CAPTURE_FAIL" ] && return 1
	# Operator skip landing while the capture runs (test K).
	if [ -f "$SKIP_DURING" ]; then rm -f "$SKIP_DURING"; sh "$T" skip >/dev/null 2>&1; fi
	return 0
}
do_auxiliary_steps() { :; }
main "$@"
EOF
[ "$(grep -c '^main "\$@"$' "$T")" = 1 ] || { echo "scratch copy malformed"; exit 2; }

cat > "$R/bin/date" <<'EOF'
#!/bin/sh
for a in "$@"; do case "$a" in -d|-d*|--date*) exec date "$@" ;; esac; done
exec date -d "@$FAKE_NOW" "$@"
EOF
cat > "$R/bin/timedatectl" <<'EOF'
#!/bin/sh
echo yes
EOF
# start runs the scheduled entrypoint in the foreground and records its
# exit; show answers what run --force asks: the unit is idle before a
# start, each start is a new invocation, and Result / ExecMainStatus
# follow the run's exit.
cat > "$R/bin/systemctl" <<'EOF'
#!/bin/sh
case "$1" in
	start)
		# The flag's 1 h expiry compares its mtime with the (fake) clock.
		touch -d "@$FAKE_NOW" "$NAS_BACKUP_STATE_DIR/.force"
		n=$(cat "$SC_COUNT" 2>/dev/null || echo 0); echo $((n + 1)) > "$SC_COUNT"
		sh "$T" scheduled-run >> "$OUT" 2>&1; rc=$?
		echo "$rc" > "$SC_RC"
		exit "$rc" ;;
	show)
		case "$*" in
			*ActiveState*) echo inactive ;;
			*InvocationID*) echo "id$(cat "$SC_COUNT" 2>/dev/null || echo 0)" ;;
			*Result*) if [ "$(cat "$SC_RC")" = 0 ]; then echo success; else echo exit-code; fi ;;
			*ExecMainStatus*) cat "$SC_RC" ;;
		esac
		exit 0 ;;
esac
exit 1
EOF
# The run's output already reaches $OUT through the start shim.
printf '#!/bin/sh\nexit 0\n' > "$R/bin/journalctl"
chmod +x "$R/bin/"*
export NAS_DATE=$R/bin/date NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file \
  NAS_SYSTEMCTL=$R/bin/systemctl NAS_JOURNALCTL=$R/bin/journalctl \
  SC_COUNT=$R/sc-count SC_RC=$R/sc-rc NAS_BACKUP_STATE_DIR=$R/state \
  NAS_MAINT_RUN_LOCK=$R/maint/.run.lock NAS_RECOVERY_DIR=$R/recovery \
  NAS_EVENTS_LOG=$R/conky/health-events.log \
  NAS_BACKUP_LAST_FILE=$R/conky/backup-last NAS_CLOCK_POLL=1 \
  CAPTURES=$R/captures CAPTURE_FAIL=$R/capture-fail OUT=$R/out T=$T \
  SKIP_DURING=$R/skip-during

check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-5s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-5s FAIL  %s\n         expected: %s\n         actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
ep() { date -d "$1" +%s; }                 # local wall time -> epoch
at() { export FAKE_NOW=$(ep "$1"); }
state() {  # state <anchor_closed_ts> [disposition] [suspend_until]
  rm -f "$R/state/.force" "$R/captures" "$R/capture-fail"
  printf 'version=1\nanchor_closed_ts=%s\nanchor_disposition=%s\nsuspend_until_ts=%s\n' \
    "$1" "${2:-satisfied}" "${3:-0}" > "$R/state/state"
}
closed() { sed -n 's/^anchor_closed_ts=//p' "$R/state/state" 2>/dev/null; }
disp() { sed -n 's/^anchor_disposition=//p' "$R/state/state" 2>/dev/null; }
ncap() { [ -f "$R/captures" ] && wc -l < "$R/captures" || echo 0; }
nightly() { : > "$OUT"; sh "$T" scheduled-run >> "$OUT" 2>&1; }
force() { : > "$OUT"; sh "$T" run --force >> "$OUT" 2>&1; }
field() { sh "$T" status 2>/dev/null | sed -n "s/^$1 *: //p"; }

FRI_DEC11=$(ep '2026-12-11 03:00'); FRI_DEC18=$(ep '2026-12-18 03:00')
FRI_DEC25=$(ep '2026-12-25 03:00'); FRI_JAN01=$(ep '2027-01-01 03:00')

echo "A: migration from a pre-BUG-075 state (run finish time, Tue Dec 8 03:31)"
state "$(ep '2026-12-08 03:31')"
at '2026-12-14 16:00'
check A1 "2026-12-18 03:00" "$(field next-due)" "next due is Friday, not Tuesday (control)"
check A2 "2026-12-04 (satisfied)" "$(field 'last-closed anchor')" "old value read as the slot at or before it"
at '2026-12-15 03:30'; nightly
check A3 0 "$(ncap)" "Tuesday nightly run captures nothing (control)"
at '2026-12-18 03:30'; nightly
check A4 1 "$(ncap)" "Friday nightly run captures"
check A5 "$FRI_DEC18" "$(closed)" "state records the Friday slot, not the finish time (control)"
at '2026-12-19 03:30'; nightly
check A6 1 "$(ncap)" "Saturday: nothing owed"

echo "B: forced run outside the early window is an extra backup"
state "$FRI_DEC18"
at '2026-12-21 10:00'
check B1 "extra backup; the Fri 2026-12-25 run still happens" "$(field 'run --force now')" "status predicts an extra backup"
force
check B2 1 "$(ncap)" "forced run captured"
check B3 "$FRI_DEC18" "$(closed)" "anchor unchanged after an extra backup (control)"
check B4 1 "$(grep -c 'extra backup, schedule unchanged' "$OUT")" "run reports extra backup"
check B4b 1 "$(grep -c 'run finished OK' "$OUT")" "and run --force reports the run finished OK"
at '2026-12-25 03:30'; nightly
check B5 2 "$(ncap)" "Friday still runs after the extra backup (control)"
check B6 "$FRI_DEC25" "$(closed)" "Friday closes its own slot"

echo "C: forced run inside the early window fulfills Friday early"
state "$FRI_DEC25"
at '2026-12-29 03:30'
check C1 "counts for the Fri 2027-01-01 anchor" "$(field 'run --force now')" "status predicts early fulfillment"
force
check C2 1 "$(ncap)" "forced run captured"
check C3 "$FRI_JAN01" "$(closed)" "closes the coming Friday's slot (control)"
check C4 "2027-01-08 03:00" "$(field next-due)" "next due one week after that Friday, still a Friday"
at '2027-01-01 03:30'; nightly
check C5 1 "$(ncap)" "Friday's nightly run has nothing owed"
at '2027-01-08 03:30'; nightly
check C6 2 "$(ncap)" "following Friday runs on schedule"

echo "D: early-window boundary is Tuesday 03:00"
state "$FRI_DEC18"
at '2026-12-22 02:59'
check D1 "extra backup; the Fri 2026-12-25 run still happens" "$(field 'run --force now')" "Tue 02:59 is outside"
at '2026-12-22 03:00'
check D2 "counts for the Fri 2026-12-25 anchor" "$(field 'run --force now')" "Tue 03:00 is inside (control)"

echo "E: late window and missed slots"
state "$FRI_DEC18"
at '2026-12-28 02:59'
check E1 yes "$(field owed | cut -d' ' -f1)" "Mon 02:59 still inside the 3-day late window"
at '2026-12-28 03:30'
check E2 no "$(field owed)" "Mon 03:30 is past it: slot missed, not owed"
check E3 "2027-01-01 03:00" "$(field next-due)" "missed slot is not queued; next Friday is due"
state "$FRI_DEC18" satisfied
at '2026-12-26 03:30'; touch "$R/capture-fail"; nightly
check E4 "$FRI_DEC18" "$(closed)" "failed capture closes nothing"
rm -f "$R/capture-fail"; at '2026-12-27 03:30'; nightly
check E5 2 "$(ncap)" "next night retries inside the late window"
check E6 "$FRI_DEC25" "$(closed)" "retry closes the Friday slot, not the retry day (control)"

echo "F: skip"
state "$FRI_DEC18"
at '2026-12-23 12:00'
sh "$T" skip > "$OUT" 2>&1
check F1 "$FRI_DEC25" "$(closed)" "mid-week skip closes the coming Friday"
check F2 skipped "$(disp)" "disposition skipped"
check F3 "2027-01-01 03:00" "$(field next-due)" "next due the Friday after"
at '2026-12-25 03:30'; nightly
check F4 0 "$(ncap)" "skipped Friday does not run"
state "$FRI_JAN01"
at '2026-12-30 12:00'
sh "$T" skip > "$OUT" 2>&1; rc=$?
check F5 1 "$rc" "skip refuses when the coming Friday is already closed"
check F6 "$FRI_JAN01" "$(closed)" "state unchanged by the refused skip"
state "$FRI_DEC18"
at '2026-12-26 12:00'
sh "$T" skip > "$OUT" 2>&1
check F7 "$FRI_DEC25" "$(closed)" "skip while owed closes the owed slot"

echo "G: corrupt stored anchors resolve toward running"
state "$(ep '2030-06-07 03:00')"
at '2026-12-25 03:30'
check G1 1 "$(field 'last-closed anchor' | grep -c unreadable)" "far-future value reported unreadable"
nightly
check G2 1 "$(ncap)" "Friday runs despite the far-future value"
check G3 "$FRI_DEC25" "$(closed)" "the write replaces the corrupt value"
at '2026-12-26 03:30'; nightly
check G4 1 "$(ncap)" "and the next night is quiet again"
state 999999999999999999
at '2026-12-25 03:30'; nightly
check G5 "$FRI_DEC25" "$(closed)" "out-of-range value: Friday runs and repairs it"

echo "H: bootstrap (no state file)"
rm -f "$R/state/state" "$R/captures" "$R/state/.force"
at '2026-12-21 10:00'
check H1 "2026-12-25 03:00" "$(field next-due)" "never-seeded next due is the coming Friday"
nightly
check H2 0 "$(ncap)" "nothing owed before the first forced run"
force
check H3 "$FRI_DEC18" "$(closed)" "first forced run seeds the current slot"
at '2026-12-25 03:30'; nightly
check H4 2 "$(ncap)" "then the coming Friday is owed and runs"

echo "I: DST -- the slot stays at 03:00 local"
state "$(ep '2026-03-06 03:00')"
at '2026-03-13 03:30'; nightly
check I1 "$(ep '2026-03-13 03:00')" "$(closed)" "spring forward: closes Fri Mar 13 03:00 PDT"
check I2 "2026-03-20 03:00" "$(field next-due)" "next due 03:00, not 04:00"
state "$(ep '2026-10-30 03:00')"
at '2026-11-06 03:30'; nightly
check I3 "$(ep '2026-11-06 03:00')" "$(closed)" "fall back: closes Fri Nov 6 03:00 PST"

echo "J: Friday before 03:00, and suspend"
state "$FRI_DEC18"
at '2026-12-25 01:00'
check J1 "counts for the Fri 2026-12-25 anchor" "$(field 'run --force now')" "Fri 01:00 counts for today's slot"
check J2 no "$(field owed)" "but the nightly run is not owed before 03:00"
state "$FRI_DEC18" satisfied "$(ep '2026-12-26 12:00')"
at '2026-12-25 03:30'; nightly
check J3 0 "$(ncap)" "suspended: Friday does not run"
at '2026-12-27 03:30'; nightly
check J4 "$FRI_DEC25" "$(closed)" "after the suspend expires the late window still catches it"

echo "K: a skip landing mid-capture is never undone by the capture's write"
state "$FRI_DEC18"
at '2026-12-25 03:30'; touch "$R/skip-during"; nightly
check K1 "$FRI_DEC25" "$(closed)" "the skip closed the owed Dec 25 slot"
check K2 skipped "$(disp)" "the capture's write did not overwrite the operator's skip"

echo "L: a malformed stored anchor is corrupt, not never-seeded (sweep-2 E5)"
# Sat Dec 26 12:00 is inside the Dec 25 slot's late window.
for v in abc 12345678901234567890; do
  state "$v"
  at '2026-12-26 12:00'
  check "L1-${#v}" 1 "$(field 'last-closed anchor' | grep -c unreadable)" "'$v': status says unreadable (control)"
  check "L2-${#v}" yes "$(field owed | cut -d' ' -f1)" "'$v': owed inside the late window (control)"
  sh "$T" suspend 3d > "$OUT" 2>&1
  check "L3-${#v}" "$v" "$(closed)" "'$v': suspend writes the raw value back (control)"
  sh "$T" run > "$OUT" 2>&1
  check "L4-${#v}" "$v" "$(closed)" "'$v': plain run writes the raw value back (control)"
done
rm -f "$R/captures" "$R/state/.force"
printf 'version=1\nanchor_disposition=seeded\nsuspend_until_ts=0\n' > "$R/state/state"
at '2026-12-26 12:00'
check L5 "never no" "$(field 'last-closed anchor' | cut -d' ' -f1) $(field owed)" "absent key: never seeded, nothing owed"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
