#!/bin/sh
# LIVE_SPOOL_TEST.sh -- live checks of the deployed spool path unit and
# handler (GUI plan Verify: spool edge cases). Root only, with the
# operator's go: it adds and removes RUNTIME drop-ins (/run/systemd/system,
# gone at reboot) and runs daemon-reload. It never presses a button: every
# entry it writes is an inexact word, which the handler drops and counts
# as `unknown`.
#
#   1. Mid-drain: with the handler held between its last scan and its
#      exit (NAS_REMOTE_TEST_PAUSE; the handler creates <pause>.reached
#      once that scan is done, and the test waits for it), an entry
#      renamed into remote/ is handled after release with no later press
#      (DirectoryNotEmpty is re-checked when the handler stops).
#      Control: with the path unit on PathChanged= instead, the same entry
#      is left unhandled.
#   2. A wrong-mode spool dir is quarantined and recreated, with no
#      restart loop (at most a few handler starts in the journal).
#      Quarantine dirs that were there before the test are real evidence
#      and are left alone: only the one step 2 makes is removed. A planted
#      quarantine-remote-old proves it (it survives step 2's cleanup and
#      the EXIT trap removes it).
#
# Each inexact word (entries a-e) is counted `unknown`, so a run adds up
# to 5 `unknown` refusals to the real security audit log through
# nas-remote-summary.
set -u
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 2; }
SP=/run/nas-spool
PAUSE=/run/nas-remote/test-pause
SD=/run/systemd/system/nas-remote-request.service.d
PD=/run/systemd/system/nas-remote-request.path.d
PLANT=$SP/quarantine-remote-old
BEFORE=$(mktemp)
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok    $1"; else fail=$((fail + 1)); echo "  FAIL  $1 (want '$2', got '$3')"; fi; }
cleanup() {
	rm -f "$PAUSE" "$PAUSE.reached" "$BEFORE"
	rm -rf "$SD" "$PD" "$PLANT"
	systemctl daemon-reload
	systemctl restart nas-remote-request.path
}
trap cleanup EXIT
entry() {  # entry NAME: an inexact word, written as nas-remote, renamed in
	runuser -u nas-remote -- sh -c "printf probe > $SP/remote-tmp/$1 && mv $SP/remote-tmp/$1 $SP/remote/$1"
}
wait_empty() {  # wait_empty SECONDS: 0 once remote/ is empty
	i=0
	while [ "$i" -lt "$1" ]; do
		[ -z "$(ls -A $SP/remote)" ] && return 0
		sleep 1; i=$((i + 1))
	done
	return 1
}
held() {  # 0 once the handler is past its last scan, holding at the pause
	i=0
	while [ "$i" -lt 20 ]; do
		[ -e "$PAUSE.reached" ] && return 0
		sleep 0.5; i=$((i + 1))
	done
	return 1
}
pause() {  # hold the next handler run; a marker left by an earlier run is cleared
	rm -f "$PAUSE.reached"
	touch "$PAUSE"
}

mkdir -p "$SD"
printf '[Service]\nEnvironment=NAS_REMOTE_TEST_PAUSE=%s\n' "$PAUSE" > "$SD/test-pause.conf"
systemctl daemon-reload

echo "1. mid-drain (DirectoryNotEmpty)"
pause
entry a
held; check "handler held at the pause" 0 $?
entry b
rm -f "$PAUSE"
wait_empty 20; check "entry b handled after release, no later press" 0 $?

echo "1c. control: PathChanged= leaves it unhandled"
mkdir -p "$PD"
printf '[Path]\nDirectoryNotEmpty=\nPathChanged=%s/web\nPathChanged=%s/remote\n' "$SP" "$SP" > "$PD/test-pathchanged.conf"
systemctl daemon-reload
systemctl restart nas-remote-request.path
pause
entry c
held; check "handler held at the pause" 0 $?
entry d
rm -f "$PAUSE"
wait_empty 15; check "control: entry d left unhandled" 1 $?
rm -rf "$PD"
systemctl daemon-reload
systemctl restart nas-remote-request.path
wait_empty 20; check "restored: entry d handled" 0 $?

echo "2. wrong-mode spool dir"
mkdir -m 0700 "$PLANT"
ls -d $SP/quarantine-remote-* 2>/dev/null | sort > "$BEFORE"
since=$(date '+%Y-%m-%d %H:%M:%S')
rm -f "$SD/test-pause.conf"
systemctl daemon-reload
chmod 0755 $SP/remote
entry e
sleep 15
new=$(ls -d $SP/quarantine-remote-* 2>/dev/null | sort | comm -13 "$BEFORE" -)
check "quarantined once" 1 "$(printf '%s' "$new" | grep -c .)"
check "recreated 0700 nas-remote" "700 nas-remote" "$(stat -c '%a %U' $SP/remote)"
starts=$(journalctl -u nas-remote-request.service --since "$since" -o cat | grep -c 'Starting\|Started\|Finished')
[ "$starts" -le 9 ]; check "no restart loop ($starts unit messages)" 0 $?
for d in $new; do rm -rf "$d"; done
[ -d "$PLANT" ]; check "an older quarantine dir survives the cleanup" 0 $?

echo "LIVE_SPOOL_TEST: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
