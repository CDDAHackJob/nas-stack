#!/bin/bash
# nas-maint forced-short early credit fixture suite.
#
# A forced short test whose window opens within SHORT_EARLY_D (1 day) of
# the next Sunday anchor closes THAT Sunday, so its 03:00 run has nothing
# owed; anchors never move. Sources a scratch copy of the REAL script with
# only its command dispatch removed, and calls the real functions
# (load_state_fresh, reconcile_and_compute_owed, mark_task_result,
# next_due_for) against a scratch state dir. The clock is a `date` shim on
# PATH pinned to $FAKE_NOW (the script's own seam: every clock read is bare
# `date`); zpool is a shim that fails, so no pool is ever touched.
#
# SCRIPT=<path> runs the suite against another copy. The pre-change
# script is the control: the checks marked (control) must FAIL on it.
set -u
# The DST cases below use US Pacific transitions; pinning the zone makes
# them mean the same on any machine (the zone is a test fixture).
export TZ=America/Los_Angeles
# Repo-relative default: the tree mirrors the install paths, so this finds
# the checkout's script, or /usr/local/bin's once installed.
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-maint}
R=$(mktemp -d)
PASS=0; FAIL=0
trap 'rm -rf "$R"' EXIT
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
chmod +x "$R/bin/"*
export PATH="$R/bin:$PATH" NAS_ZPOOL=$R/bin/zpool \
  NAS_MAINT_STATE_DIR=$R/maint NAS_STATE_DIR=$R/conky NAS_RUN_DIR=$R/run \
  LIB

check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-5s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-5s FAIL  %s\n         expected: %s\n         actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
ep() { /bin/date -d "$1" +%s; }
at() { export FAKE_NOW=$(ep "$1"); }
fd() { /bin/date -d "@$1" '+%Y-%m-%d %H:%M'; }
# in_lib <shell code>: run code in sh with the script's functions loaded
in_lib() { sh -c '. "$LIB"; '"$1" 2>>"$R/err"; }
# seed <short_anchor_ts> [long_anchor_ts]: a bootstrapped state, all else closed
seed() {
  rm -f "$R/maint/state"
  in_lib 'now=$(now_epoch); load_state_fresh; ensure_bootstrapped >/dev/null 2>&1
    state_lock_acquire; load_state_fresh
    SHORT_ANCHOR_TS='"$1"'; SHORT_DISP=satisfied
    SCRUB_ANCHOR_TS=$(candidate_anchor_for scrub "$now"); SCRUB_DISP=satisfied
    LONG_ANCHOR_TS='"${2:-}"'; [ -n "$LONG_ANCHOR_TS" ] || LONG_ANCHOR_TS=$(candidate_anchor_for long "$now")
    LONG_DISP=satisfied
    commit_state "$(build_state_content)"; state_lock_release'
}
# window: open a window now (real reconcile), then mark short satisfied
window_short() {
  in_lib 'load_state_fresh; reconcile_and_compute_owed "$(now_epoch)"; mark_task_result short satisfied'
}
owed_short() { in_lib 'load_state_fresh; reconcile_and_compute_owed "$(now_epoch)"; echo $OWED_SHORT'; }
anchor() { in_lib 'load_state_fresh; echo $SHORT_ANCHOR_TS'; }
next_due() { in_lib 'load_state_fresh; fd_=$(next_due_for short "$(now_epoch)"); date -d "@$fd_" "+%Y-%m-%d %H:%M"'; }

SUN13=$(ep '2026-12-13 03:00'); SUN20=$(ep '2026-12-20 03:00'); SUN6=$(ep '2026-12-06 03:00')

echo "S1: scheduled Sunday run closes its own Sunday"
at '2026-12-13 03:00'; seed "$SUN6"
at '2026-12-13 03:00:05'; window_short
check S1 "$SUN13" "$(anchor)" "closes Dec 13"
check S1b "2026-12-20 03:00" "$(next_due)" "next due Dec 20"

echo "S2: forced short on Saturday fulfils Sunday early"
at '2026-12-19 10:00'; seed "$SUN13"; window_short
check S2 "$SUN20" "$(anchor)" "closes Dec 20, a day ahead (control)"
check S2b "short_anchor_ts: $SUN20" "$(grep '^short_anchor_ts:' "$R/maint/state")" "written to the state file (S2 reads it back through the guard)"
check S2c "2026-12-27 03:00" "$(next_due)" "next due Dec 27 (control)"
at '2026-12-20 03:00:05'
check S2d 0 "$(owed_short)" "Sunday's window has nothing owed (control)"
at '2026-12-27 03:00:05'
check S2e 1 "$(owed_short)" "the Sunday after is owed as usual"

echo "S3: forced short earlier in the week is an extra test"
at '2026-12-18 10:00'; seed "$SUN13"; window_short
check S3 "$SUN13" "$(anchor)" "anchor unchanged"
at '2026-12-20 03:00:05'
check S3b 1 "$(owed_short)" "Sunday still owed"

echo "S4: early boundary is Saturday 03:00"
at '2026-12-19 02:59'; seed "$SUN13"; window_short
check S4 "$SUN13" "$(anchor)" "Sat 02:59 is outside"
at '2026-12-19 03:00'; seed "$SUN13"; window_short
check S4b "$SUN20" "$(anchor)" "Sat 03:00 is inside (control)"

echo "S5: late window still closes the open Sunday"
at '2026-12-16 02:00'; seed "$SUN6"; window_short
check S5 "$SUN13" "$(anchor)" "Wed 02:00 retry closes Dec 13, not Dec 20"
at '2026-12-19 10:00'; seed "$SUN6"; window_short
check S5b "$SUN20" "$(anchor)" "missed Dec 13 + Saturday run: closes Dec 20 (control)"

echo "S6: a long test never pulls an early-credited short back"
at '2026-12-19 10:00'; seed "$SUN20" "$(ep '2026-10-18 03:00')"
in_lib 'load_state_fresh; reconcile_and_compute_owed "$(now_epoch)"; mark_task_result long satisfied'
check S6 "$SUN20" "$(anchor)" "short stays at Dec 20 (control)"

echo "S7: corrupt future anchor still rejected"
at '2026-12-19 10:00'; seed "$(ep '2026-12-22 10:00')"
check S7 -1 "$(anchor)" "3 days ahead reads corrupt (-1)"
seed "$(ep '2026-12-20 03:00')"
check S7b "$SUN20" "$(anchor)" "17 h ahead is legitimate"

echo "S8: DST -- the closed Sunday is 03:00 local"
at '2026-10-31 03:30'; seed "$(ep '2026-10-25 03:00')"; window_short
check S8 "$(ep '2026-11-01 03:00')" "$(anchor)" "fall back: Sun Nov 1 03:00 PST"
check S8b "short_anchor_ts: $(ep '2026-11-01 03:00')" "$(grep '^short_anchor_ts:' "$R/maint/state")" "written to the state file 25 h ahead (S8 reads it back through the guard)"
at '2026-11-01 03:00:05'
check S8c 0 "$(owed_short)" "and that Sunday has nothing owed"
at '2026-03-07 10:00'; seed "$(ep '2026-03-01 03:00')"; window_short
check S8d "$(ep '2026-03-08 03:00')" "$(anchor)" "spring forward: Sun Mar 8 03:00 PDT"

echo "S10: next-due display stays 03:00 across DST"
at '2026-10-26 12:00'; seed "$(ep '2026-10-25 03:00')"
check S10 "2026-11-01 03:00" "$(next_due)" "fall back week: Nov 1 03:00, not 02:00 (control)"
at '2026-03-02 12:00'; seed "$(ep '2026-03-01 03:00')"
check S10b "2026-03-08 03:00" "$(next_due)" "spring forward week: Mar 8 03:00, not 04:00 (control)"
at '2026-10-31 10:00'; seed "$(ep '2026-11-01 03:00')"
check S10c "2026-11-08 03:00" "$(next_due)" "stepping past an early-credited Sunday across DST"
at '2026-12-14 12:00'; seed "$SUN13"
check S10d "2026-12-20 03:00" "$(next_due)" "ordinary week unchanged"

echo "S9: scrub and long crediting unchanged"
at '2026-12-19 10:00'; seed "$SUN13"
in_lib 'load_state_fresh; reconcile_and_compute_owed "$(now_epoch)"; mark_task_result scrub satisfied'
check S9 "$(ep '2026-12-06 03:00')" "$(in_lib 'load_state_fresh; echo $SCRUB_ANCHOR_TS')" "forced scrub closes the 1st-Sunday candidate as before"

echo
[ -s "$R/err" ] && { echo "stderr from the script:"; sort -u "$R/err" | head -5; }
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
