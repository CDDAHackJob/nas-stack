#!/bin/bash
# nas-doctor -- fixture suite for the clock check, the stale-heartbeat
# hints, the hb:@NAME=UNIT manifest link and the control group.
#
# nas-doctor has no seams, so each case runs a scratch COPY whose manifest
# heartbeat paths (and, where a case needs it, one manifest line) are
# rewritten to point into a scratch dir. Every rewrite asserts its own match
# count first, so a rewrite that silently matched nothing fails loudly
# instead of testing the live paths. PATH shims stand in for timedatectl and
# journalctl. Reads only: units and timers are the real ones, read through
# systemctl show, exactly as the doctor does live.
#
# SCRIPT=<path> runs the suite against another copy (the pre-change backup is
# the control: the clock, hint and link cases must FAIL against it).
set -u
# Repo-relative default: the tree mirrors the install paths, so this finds
# the checkout's script, or /usr/local/bin's once installed.
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-doctor}
R=$(mktemp -d)
PASS=0; FAIL=0
trap 'rm -rf "$R"' EXIT
mkdir -p "$R/bin" "$R/hb"
# A fixture site directory: the doctor's site rows read OK, so the cases
# below test the doctor, not whether this machine has a site directory.
mkdir -p "$R/site"
for f in conn-whitelist.conf nvme-disks admin-user values; do echo x > "$R/site/$f"; done
echo '# no site rows' > "$R/site/doctor-manifest"
export NAS_SITE=$R/site

cat > "$R/bin/timedatectl" <<'EOF'
#!/bin/sh
printf '%s' "$CLOCK_ANSWER"
[ -n "$CLOCK_ANSWER" ] && echo
EOF
cat > "$R/bin/journalctl" <<'EOF'
#!/bin/sh
echo "$*" >> "$JOURNAL_ARGS"
[ -n "$JOURNAL_LINE" ] && echo "$JOURNAL_LINE"
exit 0
EOF
chmod +x "$R/bin/"*
export PATH="$R/bin:$PATH" JOURNAL_ARGS=$R/jargs \
  JOURNAL_LINE='Nov 10 14:14:15 nasbox nas-maint[1829]: declined: clock not NTP-synchronized' \
  CLOCK_ANSWER=yes

check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
# copy_with <from> <to> <want-count>: scratch copy with one substring
# replaced, refusing (and failing the run) unless it matched want-count lines.
copy_with() {
  _n=$(grep -cF -- "$1" "$R/doctor")
  if [ "$_n" != "$3" ]; then
    FAIL=$((FAIL+1)); printf '  ---- FAIL  rewrite %s matched %s lines, expected %s\n' "$1" "$_n" "$3"
    return 1
  fi
  awk -v a="$1" -v b="$2" '{ while ((i = index($0, a)) > 0) $0 = substr($0, 1, i-1) b substr($0, i+length(a)); print }' \
    "$R/doctor" > "$R/doctor.new" && mv "$R/doctor.new" "$R/doctor"
}
base() {  # fresh scratch copy, heartbeats redirected into $R/hb
  cp "$SCRIPT" "$R/doctor"
  copy_with /var/lib/nas-conky/heartbeats/ "$R/hb/" 3
  # The clock row's synced-this-boot file: a scratch path, absent unless a
  # case creates it (the live one exists on a synced box).
  copy_with /run/systemd/timesync/synchronized "$R/timesync" 1
  rm -f "$R/timesync"
  now=$(date +%s)
  for f in zpool smart maint; do echo "$now" > "$R/hb/$f"; done
  rm -f "$JOURNAL_ARGS"
}
run() { sh "$R/doctor" "$@" > "$R/out" 2>&1; echo $? > "$R/rc"; }
line() { grep -F -- "$1" "$R/out" | head -1; }
has() { grep -cF -- "$1" "$R/out"; }
after() {  # after <pattern> <n>: the nth line following the first match
  awk -v p="$1" -v n="$2" 'f && ++c == n { print; exit } index($0, p) { f = 1 }' "$R/out"
}
trim() { sed 's/^ *//'; }
nfail() { sed -n 's/^[0-9][0-9]* OK  \([0-9][0-9]*\) FAIL.*/\1/p' "$R/out"; }

# ---------- D1: clock states ----------
# D1c compares against the synced run just before (the D7b pattern): the
# real box may already have FAILs, so the exit code alone cannot fail.
base; CLOCK_ANSWER=yes run; clean=$(nfail)
check D1 1 "$(has 'clock                                      NTP-synchronized')" "synced clock reads OK"
CLOCK_ANSWER=no run
check D1b 1 "$(line ' clock ' | grep -c '^  FAIL .*NOT NTP-synchronized')" "unsynced clock is a FAIL"
check D1c "$((${clean:-0} + 1))" "$(nfail)" "and counts as exactly one more FAIL"
CLOCK_ANSWER='' run
check D1d 1 "$(line ' clock ' | grep -c '^  UNKNOWN .*timedatectl unreadable')" "unreadable clock is UNKNOWN"
touch -d '2026-12-21 12:11' "$R/timesync"
CLOCK_ANSWER=no run
check D1e 1 "$(line ' clock ' | grep -c '^  OK .*synchronized this boot; no NTP contact since 2026-12-21 12:11')" \
  "NTP lost after a sync this boot is OK, with the last contact"
CLOCK_ANSWER='' run
check D1f 1 "$(line ' clock ' | grep -c '^  OK .*synchronized this boot')" "and so with timedatectl unreadable"
rm -f "$R/timesync"
CLOCK_ANSWER=yes

# ---------- D2: all fresh -> no hints, rc 0 for this group ----------
base; run
check D2 0 "$(has 'last beat:')" "fresh heartbeats print no hints"
check D2b 0 "$(has 'MANIFEST ERROR')" "live manifest links are all valid"
check D2c 0 "$(has 'blind spot')" "feeder symmetry still holds with =UNIT links"
check D2d 0 "$(has 'nothing greys if it stops')" "no phantom declared-but-unregistered feeder"
# The rest of the doctor reads the real box, so its exit code and FAIL
# count belong to the box; only the rows this suite controls are asserted.
check D2e 0 "$(grep -E '^  (FAIL|UNKNOWN)' "$R/out" | grep -cE ' clock |hb/')" \
  "no FAIL or UNKNOWN on the clock or heartbeat rows"

# ---------- D3: stale maint heartbeat -> three hints ----------
base; echo 1794049203 > "$R/hb/maint"; run
check D3 1 "$(line 'hb/maint' | grep -c '^  FAIL .*STALE')" "stale beat is a FAIL"
check D3b "last beat: $(date -d @1794049203 '+%a %Y-%m-%d %H:%M:%S %Z')" "$(after 'hb/maint' 1 | trim)" "hint 1: last beat as a date"
nx=$(systemctl show nas-maint.timer -p NextElapseUSecRealtime --value)
check D3c "next run: $nx (nas-maint.timer)" "$(after 'hb/maint' 2 | trim)" "hint 2: next run from the real timer"
check D3d "last message: Nov 10 14:14:15 nas-maint[1829]: declined: clock not NTP-synchronized" \
  "$(after 'hb/maint' 3 | trim)" "hint 3: last journal line, hostname stripped"
check D3e 1 "$(grep -c '^_SYSTEMD_UNIT=nas-maint.service ' "$JOURNAL_ARGS")" "journal read by the unit's own lines"
check D3f 0 "$(after 'hb/zpool' 1 | grep -c 'last beat')" "fresh neighbour gets no hints"

# ---------- D4: hints survive --quiet ----------
run --quiet
check D4 1 "$(has 'last beat:')" "--quiet still prints the hints"
check D4b 0 "$(has '  OK  ')" "--quiet still hides OK lines"

# ---------- D5: journal shows nothing ----------
JOURNAL_LINE='' run
check D5 "last message: none visible for nas-maint.service (no lines, or journal unreadable)" \
  "$(after 'hb/maint' 3 | trim)" "empty journal says so"

# ---------- D6: missing link ----------
base; copy_with 'hb:@maint=nas-maint.service' 'hb:@maint' 1
echo 1794049203 > "$R/hb/maint"; run
check D6 1 "$(has 'manifest:maint')" "missing link reported once"
check D6b 1 "$(line 'manifest:maint' | grep -c 'MANIFEST ERROR: no service linked')" "as a manifest error"
check D6c "no service linked in the manifest -- cannot say more" "$(after 'hb/maint' 2 | trim)" "stale hint says why it stops"
check D6d 0 "$(has 'blind spot')" "bare hb:@NAME still satisfies symmetry"

# ---------- D7: link to an undeclared unit ----------
# D7b compares against a clean run taken just before, so a FAIL the real
# box already has cannot make it pass.
base; run; clean=$(nfail)
copy_with 'hb:@smart=nas-events-smart.service' 'hb:@smart=nas-nonesuch.service' 1
run
check D7 1 "$(line 'manifest:smart' | grep -c 'links nas-nonesuch.service, which group B does not declare')" "typo'd unit is a manifest error"
check D7b "$((${clean:-0} + 1))" "$(nfail)" "and counts as exactly one more FAIL"

# ---------- D8: control group ----------
base; run
check D8 1 "$(line 'clear-events' | grep -c '^  OK .*absent, as expected')" "clear-events asserted absent"
check D8b 1 "$(line 'backup-last' | grep -c '^  OK .*present, non-empty')" "backup-last now checked live"
check D8c 0 "$(has 'EMPTY -- nothing asserted absent')" "control group is not empty"
touch "$R/clear-events"; copy_with /usr/local/bin/clear-events "$R/clear-events" 1; run
check D8d 1 "$(line "$R/clear-events" | grep -c 'PRESENT -- manifest stale')" "a planted clear-events is caught"

# ---------- D9: GUI export-on-demand rows ----------
# A systemctl shim adds nas-export-wake.path to the unit list (before it is
# installed); the surprise pass must not call it undeclared, and the demand
# dirs must have rows.
cat > "$R/bin/systemctl" <<'EOF'
#!/bin/sh
case "$1" in
list-units) /usr/bin/systemctl "$@"; echo "nas-export-wake.path loaded active waiting x" ;;
*) exec /usr/bin/systemctl "$@" ;;
esac
EOF
chmod +x "$R/bin/systemctl"
base; run
check D9 0 "$(grep -cE 'nas-export-wake\.path +live unit not declared' "$R/out")" \
  "wake path unit declared (surprise pass)"
check D9b 1 "$(grep 'nas-export-wake\.path' "$R/out" | grep -vc 'not declared')" \
  "and checked as its own unit row"
for d in /run/nas-demand /run/nas-demand/web /run/nas-demand/remote; do
  check D9c 1 "$(grep -cE -- " $d( |$)" "$R/out")" "row for $d"
done
check D9d 1 "$(line '/var/lib/nas-conky/export/export.json' | grep -c 'max 1020s')" \
  "export.json bound is FLOOR plus two timer periods (1020 s)"
rm -f "$R/bin/systemctl"

# ---------- D10: panel USB transfer errors from the kernel log ----------
# kjournal prints $R/klog (verbatim kernel-log shapes, -o short-unix) and
# exits $KJ_RC. The doctor reaches it through NAS_DOCTOR_JOURNAL.
cat > "$R/bin/kjournal" <<EOF
#!/bin/sh
cat "$R/klog" 2>/dev/null
exit \${KJ_RC:-0}
EOF
chmod +x "$R/bin/kjournal"
now=$(date +%s)
klog() {  # klog <age-s> <message>...: one kernel line per message
  _a=$1; shift
  for _m in "$@"; do printf '%s.123456 nasbox kernel: %s\n' "$((now - _a))" "$_m"; done
}
FAILED='usb 1-9: Failed to update display -110'
# Driver 1.0 forms (DRM_DEV_ERROR) and driver 1.1 forms (dev_err_ratelimited,
# copied from a 1.1 test-build journal, 2026-12-22).
BULK='[drm:beada_send_tag [beadaDRM]] *ERROR* usb_bulk_msg() error -110'
SHORT='[drm:beada_fb_mark_dirty [beadaDRM]] *ERROR* short pixel transfer 100/768000 bytes'
BULK11='usb 1-9: usb_bulk_msg() error -110'
SHORT11='usb 1-9: short pixel transfer 767999/768000 bytes'
base
klog 4000 'usb 1-9: new high-speed USB device number 3' > "$R/klog"
klog 60 "$BULK" "$SHORT" >> "$R/klog"
NAS_DOCTOR_JOURNAL=kjournal run
check D10 1 "$(line 'panel USB transfers' | grep -c '^  FAIL .*2 transfer errors in the last 15 min (last at ')" \
  "errors 60 s old: FAIL with the count and time"
check D10g 1 "$(line 'panel USB transfers' | grep -c 'a panel replug can log some; count can be low')" \
  "FAIL detail names the replug cause and the low count"
klog 1000 "$BULK" > "$R/klog"
NAS_DOCTOR_JOURNAL=kjournal run
check D10b 1 "$(line 'panel USB transfers' | grep -c '^  OK .*none in the last 15 min (1 this boot, last at ')" \
  "error 1000 s old: OK with the boot count and time"
klog 60 'usb 1-9: new high-speed USB device number 3' > "$R/klog"
NAS_DOCTOR_JOURNAL=kjournal run
check D10c 1 "$(line 'panel USB transfers' | grep -c '^  OK .*no transfer errors this boot')" \
  "no error lines: OK, none this boot"
NAS_DOCTOR_JOURNAL=no-such-journal-cmd run
check D10d 1 "$(line 'panel USB transfers' | grep -c '^  UNKNOWN .*no-such-journal-cmd not on PATH')" \
  "journal command missing: UNKNOWN (ERR)"
klog 60 "$FAILED" > "$R/klog"
NAS_DOCTOR_JOURNAL=kjournal run
check D10e 1 "$(line 'panel USB transfers' | grep -c '^  FAIL .*1 transfer errors')" \
  "'usb <port>: Failed to update display' alone is caught (no beada in the line)"
KJ_RC=124 NAS_DOCTOR_JOURNAL=kjournal run
check D10f 1 "$(line 'panel USB transfers' | grep -c '^  UNKNOWN .*kernel log unreadable (kjournal exit 124)')" \
  "journal read timed out or failed: UNKNOWN, never OK"
klog 60 "$BULK11" "$SHORT11" 'usb 1-9: Failed to update display -5' > "$R/klog"
NAS_DOCTOR_JOURNAL=kjournal run
check D10h 1 "$(line 'panel USB transfers' | grep -c '^  FAIL .*3 transfer errors in the last 15 min')" \
  "driver 1.1 line forms (no [drm:...] prefix) are all caught"
rm -f "$R/klog"

# ---------- D11: installed config files outside the units ----------
base; run
n=0
for p in /etc/logrotate.d/nas-health-events /etc/logrotate.d/nas-remote \
  /etc/modprobe.d/beadadrm.conf /etc/modules-load.d/beada.conf \
  /etc/systemd/system/nas-web.service.d/sandbox.conf \
  /etc/systemd/system/ssh.service.d/nas-runtime-dir.conf \
  /etc/X11/xorg.conf.d/10-no-autoaddgpu.conf /usr/share/applications/nas-gui.desktop; do
  n=$((n + $(line "$p" | grep -c '^  OK ')))
done
check D11 8 "$n" "each installed config file has an OK row"
base; copy_with /etc/X11/xorg.conf.d/10-no-autoaddgpu.conf "$R/no-such-xorg.conf" 1; run
check D11b 1 "$(line "$R/no-such-xorg.conf" | grep -c '^  FAIL ')" "a missing one is a FAIL"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
