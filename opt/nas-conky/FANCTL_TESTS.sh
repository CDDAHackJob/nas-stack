#!/bin/bash
# FANCTL_TESTS.sh -- nas-fanctl against a fake nct6798 chip
# (NAS_HWMON_DIR), a scratch feed-smart.state (NAS_STATE_DIR) and status
# dir (NAS_RUN_DIR), a fake /proc/uptime (NAS_FANCTL_UPTIME), with a 1 s
# interval and a tick bound (NAS_FANCTL_TICKS). Every run is also under
# `timeout`, so a copy without the tick bound (HEAD) ends and reports.
#
#   F1  stale feeder, uptime past grace: 255 "blind" on the first tick,
#       and that first commanded value is logged
#   F2  stale feeder, uptime inside grace: floor "grace" (guard)
#   F3  uptime unreadable: 255 "blind", the daemon keeps running
#   F4  pwm7 write fails (a link to /dev/full): zone 3 "write-failed"
#   F5  pwm7_enable write fails: zone 3 "write-failed"
#   F6  a change after pwm7_enable read 5 is logged, with the mode line
#   F7  mixed `?` and numbers for 3 ticks: one WARNING, not three
#   F8  all `?`: 255 "unreadable"; all `-`: floor "parked" (guards)
#
# SCRIPT=<path> tests another copy. Control: HEAD fails F1, F1b, F3,
# F4, F5, F6, F6b and F7.
set -u
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-fanctl}
R=$(mktemp -d) || exit 1
case "$R" in /tmp/?*) ;; *) echo "refusing to run: scratch dir '$R' is not under /tmp"; exit 1 ;; esac
PASS=0; FAIL=0
trap 'rm -rf "${R:?}"' EXIT
C=$R/hwmon/hwmon3
export NAS_HWMON_DIR=$R/hwmon NAS_STATE_DIR=$R/conky NAS_RUN_DIR=$R/run \
  NAS_FANCTL_UPTIME=$R/uptime NAS_FANCTL_INTERVAL=1 NAS_FANCTL_STALE=900
for v in NAS_HWMON_DIR NAS_STATE_DIR NAS_RUN_DIR NAS_FANCTL_UPTIME; do
	eval "val=\${$v:-}"
	case "$val" in "$R"/*) ;; *) echo "refusing to run: $v=$val is not inside $R"; exit 1 ;; esac
done

check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
chip() {   # a fresh fake chip, the BIOS owning the channel (enable 5)
	rm -rf "$R/hwmon" "$R/run"; mkdir -p "$C" "$R/conky" "$R/run"
	echo nct6798 > "$C/name"; echo 119 > "$C/pwm7"; echo 5 > "$C/pwm7_enable"
	echo 1000 > "$C/fan7_input"
}
temps() {  # temps <col6>...: one fresh feed-smart.state row per value
	: > "$R/conky/feed-smart.state"
	for t in "$@"; do
		printf 'ata-X\t0\t0:0:0:0:0\t-\t-\t%s\n' "$t" >> "$R/conky/feed-smart.state"
	done
}
uptime() { echo "$1.00 1.00" > "$R/uptime"; }
run() {    # run <ticks>: the daemon, stderr to $R/err
	NAS_FANCTL_TICKS=$1 timeout -k 2 $(( $1 * 2 + 3 )) sh "$SCRIPT" 2> "$R/err"
	echo $? > "$R/rc"
}
st() { cut -d' ' -f2- "$R/run/nas-fanctl/status" 2>/dev/null; }
field() { st | tr ' ' '\n' | sed -n "s/^$1=//p"; }

# F1/F2: stale feeder, grace from boot
chip; temps 35; touch -d '-2 hours' "$R/conky/feed-smart.state"; uptime 99999; run 1
check F1 "255 blind" "$(cat "$C/pwm7") $(field reason)" "stale feeder past boot grace: blind at once"
check F1b 1 "$(grep -c 'start: pwm7 255 (zone 3, blind' "$R/err")" "the value set at start is logged"
chip; temps 35; touch -d '-2 hours' "$R/conky/feed-smart.state"; uptime 100; run 1
check F2 "119 grace" "$(cat "$C/pwm7") $(field reason)" "inside boot grace: floor"

# F3: uptime unreadable
chip; temps 35; touch -d '-2 hours' "$R/conky/feed-smart.state"; rm -f "$R/uptime"; run 2
check F3 "255 blind 0" "$(cat "$C/pwm7") $(field reason) $(cat "$R/rc")" \
  "unreadable uptime: blind, and the run ends normally"

# F4/F5: write failures (root ignores mode bits; /dev/full fails the write)
chip; temps 35; uptime 99999; rm -f "$C/pwm7"; ln -s /dev/full "$C/pwm7"; run 1
check F4 "3 write-failed" "$(st | cut -d' ' -f1) $(field reason)" "pwm7 write fails: zone 3 write-failed"
# (a directory, not /dev/full: reading /dev/full never reaches a newline)
chip; temps 35; uptime 99999; rm -f "$C/pwm7_enable"; mkdir "$C/pwm7_enable"; run 1
check F5 "3 write-failed" "$(st | cut -d' ' -f1) $(field reason)" "pwm7_enable write fails: zone 3 write-failed"

# F6: tick 1 at 255 (all `?`); the channel taken back (enable 5) and the
# drives cool before tick 2: the change to 119 is logged
chip; temps '?'; uptime 99999
NAS_FANCTL_TICKS=2 timeout -k 2 8 sh "$SCRIPT" 2> "$R/err" &
pid=$!
for _ in $(seq 50); do [ -s "$R/run/nas-fanctl/status" ] && break; sleep 0.1; done
echo 5 > "$C/pwm7_enable"; temps 35
wait $pid
check F6 1 "$(grep -c 'pwm7 255 -> 119' "$R/err")" "change after the channel was taken back is logged"
check F6b 1 "$(grep -c "pwm7_enable read '5'" "$R/err")" "and the mode reversion is logged"

# F7: mixed `?` and numbers, three ticks
chip; temps 35 '?'; uptime 99999; run 3
check F7 "255 1" "$(cat "$C/pwm7") $(grep -c 'WARNING: .*partial blindness' "$R/err")" \
  "partial-corrupt: maximum, one warning in three ticks"

# F8: guards
chip; temps '?' '?'; uptime 99999; run 1
check F8 "255 unreadable" "$(cat "$C/pwm7") $(field reason)" "all ?: unreadable, maximum"
chip; temps - -; uptime 99999; run 1
check F8b "119 parked" "$(cat "$C/pwm7") $(field reason)" "all -: parked, floor"

echo "FANCTL_TESTS: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
