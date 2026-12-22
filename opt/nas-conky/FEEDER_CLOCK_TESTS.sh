#!/bin/bash
# FEEDER_CLOCK_TESTS.sh -- the clock-trust rule at every gate that
# shares it: both feeders, nas-maint clock_synced, nas-maint-finalize's
# maint-next publish and nas-backup clock_synced. (nas-remote-request's
# guard_ntp is in HANDLER_TESTS; the doctor's row in DOCTOR_HINT_TESTS.)
#
# Rule: trusted when timesyncd's synchronized file exists (synced at least
# once since boot), else when timedatectl NTPSynchronized says yes; the
# file is tested first, so timedatectl is not run while it exists.
#
# Each gate runs with NAS_TIMESYNC_FILE pointing at a scratch file and a
# fake timedatectl (PATH for the feeders, NAS_TIMEDATECTL for the rest)
# that answers $CLOCK and logs each call. Feeders, finalize and nas-backup
# run as scripts or cut libraries; no live state is read or written.
#
# DIR=<dir> runs against other copies of the five scripts. Control:
# HEAD's copies fail every "file present, timedatectl no" check and every
# call-count check.
set -u
TOP=$(cd "$(dirname "$0")/../.." && pwd)
DIR=${DIR:-$TOP/usr/local/bin}
R=$(mktemp -d) || exit 1
case "$R" in /tmp/?*) ;; *) echo "refusing to run: scratch dir '$R' is not under /tmp"; exit 1 ;; esac
PASS=0; FAIL=0
trap 'rm -rf "${R:?}"' EXIT
mkdir -p "$R/bin" "$R/conky/heartbeats" "$R/conky/active" "$R/maint" "$R/run" "$R/backup"

cat > "$R/bin/timedatectl" <<'EOF'
#!/bin/sh
echo call >> "$TDC_LOG"
[ -n "$CLOCK" ] && echo "$CLOCK"
exit 0
EOF
printf '#!/bin/sh\necho "$*" >> "$LOGGER_LOG"\n' > "$R/bin/logger"
cat > "$R/bin/zpool" <<'EOF'
#!/bin/sh
printf '  pool: vault\n state: ONLINE\nconfig:\n\n\tNAME STATE READ WRITE CKSUM\n\tvault ONLINE 0 0 0\n\nerrors: No known data errors\n'
EOF
printf '#!/bin/sh\necho "=== START OF READ SMART DATA SECTION ==="\necho "SMART overall-health self-assessment test result: PASSED"\n' > "$R/bin/smartctl"
printf '#!/bin/sh\nexit 0\n' > "$R/bin/systemctl"
chmod +x "$R/bin/"*
export PATH="$R/bin:$PATH" TDC_LOG=$R/tdc.log LOGGER_LOG=$R/logger.log \
  NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/synchronized \
  NAS_STATE_DIR=$R/conky NAS_MAINT_STATE_DIR=$R/maint NAS_RUN_DIR=$R/run \
  NAS_SMARTCTL=$R/bin/smartctl NAS_SMART_DRIVES=/dev/fake/a NAS_ZPOOL=$R/bin/zpool \
  NAS_SYSTEMCTL=$R/bin/systemctl NAS_BACKUP_STATE_DIR=$R/backup
for v in NAS_TIMESYNC_FILE NAS_STATE_DIR NAS_MAINT_STATE_DIR NAS_RUN_DIR NAS_BACKUP_STATE_DIR; do
	eval "val=\${$v:-}"
	case "$val" in "$R"/*) ;; *) echo "refusing to run: $v=$val is not inside $R"; exit 1 ;; esac
done

check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
cut_lib() {   # everything above the line matching $2
	n=$(grep -n "$2" "$1" | tail -1 | cut -d: -f1)
	[ -n "$n" ] || { echo "dispatch line not found in $1"; exit 2; }
	head -n $((n - 1)) "$1" > "$3"
}
cut_lib "$DIR/nas-maint" '^cmd="\${1:-}"$' "$R/maint.lib"
cut_lib "$DIR/nas-backup" '^main "\$@"$' "$R/backup.lib"

# state <file: yes|no> <timedatectl answer>: set the clock inputs, clear logs
state() {
	rm -f "$R/synchronized"; [ "$1" = yes ] && : > "$R/synchronized"
	export CLOCK=$2
	: > "$R/tdc.log"; : > "$R/logger.log"
}
calls() { wc -l < "$R/tdc.log" | tr -d ' '; }

# One verdict per gate: "trusted" or "declined".
gate() {
	case $1 in
	zpool|smart)
		if sh "$DIR/nas-feed-$1" 2>&1 >/dev/null | grep -q 'declined, clock'; then
			echo declined; else echo trusted; fi ;;
	maint)
		LIB=$R/maint.lib sh -c '. "$LIB"; clock_synced' 2>/dev/null && echo trusted || echo declined ;;
	backup)
		LIB=$R/backup.lib sh -c '. "$LIB"; clock_synced' 2>/dev/null && echo trusted || echo declined ;;
	finalize)
		sh "$DIR/nas-maint-finalize" >/dev/null 2>&1
		if grep -q 'publish skipped: clock' "$R/logger.log"; then
			echo declined; else echo trusted; fi ;;
	esac
}

for g in zpool smart maint backup finalize; do
	state yes no
	check "$g" trusted "$(gate $g)" "$g: synced this boot, NTP lost now: trusted"
	check "$g.n" 0 "$(calls)" "$g: file present: timedatectl not run"
	state no yes
	check "$g.y" trusted "$(gate $g)" "$g: no file, NTPSynchronized yes: trusted"
	state no no
	check "$g.d" declined "$(gate $g)" "$g: no file, NTPSynchronized no: declined"
done

echo "FEEDER_CLOCK_TESTS: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
