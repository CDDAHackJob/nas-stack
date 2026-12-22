#!/bin/bash
# nas-maint replace -- fixture suite (DRIVE_SWAP_ANALYSIS.md section 5.2).
#
# Drives the REAL script against a throwaway file-backed raidz2 pool, with
# fake by-path (bay) and by-id links in a scratch dir, a fake bay table, and
# shims for smartctl, timedatectl and logger. Never touches `vault`, the
# live bay table, /dev/disk, or /var/lib/nas-*: every state path is
# redirected. The pool is created and re-imported with cachefile=none and
# no mountpoint, so it never enters /etc/zfs/zpool.cache or the root
# filesystem; its fixed name means a run killed before its EXIT trap leaves
# the one pool the next run's fresh_pool destroys first. nas-maint's own
# journal lines go to the logger shim; zed still logs the test pool's
# events (a real pool's events reach zed whatever a test does).
# The pool is destroyed on exit. What this cannot prove: real hot-plug, the
# HBA bay_identifier cross-check, and the lsblk partition check (files have
# no partitions) -- those were checked read-only on the real drives.
set -u
# Repo-relative default: the tree mirrors the install paths, so this finds
# the checkout's script, or /usr/local/bin's once installed.
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-maint}
R=$(mktemp -d)
POOL=nasreplacetest
START=$(date '+%Y-%m-%d %H:%M:%S')
PASS=0; FAIL=0
cleanup() { zpool destroy -f "$POOL" 2>/dev/null; rm -rf "$R"; }
trap cleanup EXIT

mkdir -p "$R/byid" "$R/bypath" "$R/bin" "$R/maint" "$R/conky/heartbeats" "$R/run" "$R/img"
for i in 1 2 3 4; do printf "\thdd$i = 'pci-test-phy$i',\n"; done > "$R/bays.lua"
cat > "$R/bin/smartctl" <<'EOF'
#!/bin/sh
for a; do d=$a; done
case "$*" in
  *" -c "*) echo "Self-test execution status: ( 0) The previous self-test routine completed" ;;
  *) [ -f "$d.smartfail" ] && echo "SMART overall-health self-assessment test result: FAILED!" \
       || echo "SMART overall-health self-assessment test result: PASSED"
     echo "  5 Reallocated_Sector_Ct   0x0033   100   100   010    Pre-fail  Always       -       0" ;;
esac
EOF
printf '#!/bin/sh\necho yes\n' > "$R/bin/timedatectl"
printf '#!/bin/sh\necho "$*" >> "%s/journal.log"\n' "$R" > "$R/bin/logger"
chmod +x "$R/bin/smartctl" "$R/bin/timedatectl" "$R/bin/logger"

export PATH="$R/bin:$PATH" NAS_POOL=$POOL NAS_BYID_DIR=$R/byid NAS_BYPATH_DIR=$R/bypath NAS_BAY_TABLE=$R/bays.lua \
  NAS_SMARTCTL=$R/bin/smartctl NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file \
  NAS_MAINT_STATE_DIR=$R/maint NAS_STATE_DIR=$R/conky NAS_RUN_DIR=$R/run \
  NAS_REPLACE_STDIN_OK=1 NAS_REPLACE_WAIT=20 NAS_REPLACE_POLL=1

disk() {  # disk <serial> <bay|-> [size]: file + by-id link, + bay link unless "-"
  truncate -s "${3:-256M}" "$R/img/$1"
  ln -sfn "$R/img/$1" "$R/byid/ata-FAKE_$1"
  [ "$2" = - ] || ln -sfn "$R/byid/ata-FAKE_$1" "$R/bypath/pci-test-phy$2"
}
fresh_pool() {
  zpool destroy -f "$POOL" 2>/dev/null
  rm -f "$R/byid/"* "$R/bypath/"* "$R/img/"* "$R/maint/"*; rm -f "$R/conky/health-events.log"
  for i in 1 2 3 4; do disk "SER$i" "$i"; done
  zpool create -f -o cachefile=none -m none "$POOL" raidz2 "$R/byid/ata-FAKE_SER1" "$R/byid/ata-FAKE_SER2" \
    "$R/byid/ata-FAKE_SER3" "$R/byid/ata-FAKE_SER4"
}
state_of() { zpool status -P "$POOL" | awk -v id="$1" 'index($1, id) { print $2 }'; }
check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
# operator <old-serial> <new-serial|-> <bay>: plays the person at the case --
# waits for ZFS to show the old drive OFFLINE, pulls it, inserts the new one.
operator() {
  for _ in $(seq 1 30); do [ "$(state_of "FAKE_$1")" = OFFLINE ] && break; sleep 0.5; done
  rm -f "$R/bypath/pci-test-phy$3"; sleep 2
  [ "$2" = - ] || disk "$2" "$3" "${4:-256M}"
}
run() { printf '%s\n' "$@" | sh "$SCRIPT" replace "$BAY" > "$R/out" 2>&1; echo $?; }

# ---------- R1: happy path, old drive present ----------
fresh_pool; BAY=2
operator SER2 NEW1 2 & run SER2 yes > "$R/rc"; wait
check R1 "0" "$(cat "$R/rc")" "full swap exits 0"
check R1b "ONLINE" "$(zpool status "$POOL" | awk '/^ *state:/ { print $2 }')" "pool ONLINE after resilver"
check R1c "ONLINE" "$(state_of FAKE_NEW1)" "new disk is a member"
check R1d "" "$(state_of FAKE_SER2)" "old disk gone from the pool"
check R1e "long_forced: 1" "$(grep '^long_forced:' "$R/maint/state")" "long test booked"
check R1f "1" "$(grep -c 'drive replace started: bay 2' "$R/conky/health-events.log")" "one audit event"

# ---------- R2: wrong serial typed -> nothing changes ----------
fresh_pool; BAY=2
check R2 "1" "$(run WRONG)" "wrong serial refuses"
check R2b "ONLINE" "$(state_of FAKE_SER2)" "old drive untouched"
check R2c "" "$(grep -s '^long_forced: 1' "$R/maint/state")" "nothing booked"

# ---------- R3: another member unhealthy -> refuse, no override ----------
fresh_pool; BAY=2; zpool offline "$POOL" "$R/byid/ata-FAKE_SER3"
check R3 "1" "$(run SER2 yes)" "another member OFFLINE refuses"
check R3b "ONLINE" "$(state_of FAKE_SER2)" "target untouched"
grep -q 'not healthy' "$R/out"; check R3c "0" "$?" "names the reason"

# ---------- R4: missing at import (guid-only member), resumed from an empty bay ----------
fresh_pool; BAY=2
zpool export "$POOL"; rm -f "$R/bypath/pci-test-phy2" "$R/byid/ata-FAKE_SER2" "$R/img/SER2"
zpool import -o cachefile=none -d "$R/byid" "$POOL" 2>/dev/null
check R4 "1" "$(zpool status -P "$POOL" | grep -c 'was ')" "fixture: member shows as guid + was-path"
( sleep 2; disk NEW2 2 ) & run yes > "$R/rc"; wait
check R4b "0" "$(cat "$R/rc")" "empty-bay resume replaces the missing member"
check R4c "ONLINE" "$(state_of FAKE_NEW2)" "new disk is a member"

# ---------- R5: replacement too small -> refuse before touching the pool ----------
fresh_pool; BAY=2
operator SER2 SMALL 2 128M & run SER2 yes > "$R/rc"; wait
check R5 "1" "$(cat "$R/rc")" "smaller disk refuses"
grep -q 'smaller than' "$R/out"; check R5b "0" "$?" "names the reason"
check R5c "OFFLINE" "$(state_of FAKE_SER2)" "old stays OFFLINE, pool not replaced"

# ---------- R6: disk with old signatures -> refuse, never wipe ----------
fresh_pool; BAY=2
( for _ in $(seq 1 30); do [ "$(state_of FAKE_SER2)" = OFFLINE ] && break; sleep 0.5; done
  rm -f "$R/bypath/pci-test-phy2"; truncate -s 256M "$R/img/USED"; mkfs.ext4 -q -F "$R/img/USED"
  sleep 1; ln -sfn "$R/img/USED" "$R/byid/ata-FAKE_USED"; ln -sfn "$R/byid/ata-FAKE_USED" "$R/bypath/pci-test-phy2" ) &
run SER2 yes > "$R/rc"; wait
check R6 "1" "$(cat "$R/rc")" "used disk refuses"
check R6b "ext4" "$(blkid -o value -s TYPE "$R/img/USED")" "signature left intact"

# ---------- R7: old drive put back -> refuse, keep OFFLINE ----------
fresh_pool; BAY=2
( for _ in $(seq 1 30); do [ "$(state_of FAKE_SER2)" = OFFLINE ] && break; sleep 0.5; done
  rm -f "$R/bypath/pci-test-phy2"; sleep 2; ln -sfn "$R/byid/ata-FAKE_SER2" "$R/bypath/pci-test-phy2" ) &
run SER2 yes > "$R/rc"; wait
check R7 "1" "$(cat "$R/rc")" "reinserted old drive refuses"
grep -q 'drive you just removed' "$R/out"; check R7b "0" "$?" "says so"

# ---------- R8: SMART failing replacement -> refuse ----------
fresh_pool; BAY=2
touch "$R/byid/ata-FAKE_BAD.smartfail"; operator SER2 BAD 2 & run SER2 yes > "$R/rc"; wait
check R8 "1" "$(cat "$R/rc")" "failing SMART refuses"

# ---------- R9: lock held -> refuse ----------
fresh_pool; BAY=2
( exec 7>"$R/maint/.run.lock"; flock 7; sleep 5 ) & sleep 1
check R9 "1" "$(run SER2 yes)" "held maintenance lock refuses"; wait
check R9b "ONLINE" "$(state_of FAKE_SER2)" "nothing changed"

# ---------- R10: argument and terminal guards ----------
check R10 "2" "$(sh "$SCRIPT" replace 9 </dev/null >/dev/null 2>&1; echo $?)" "bay 9 rejected"
check R10b "2" "$(NAS_REPLACE_STDIN_OK= sh "$SCRIPT" replace 2 </dev/null >/dev/null 2>&1; echo $?)" "non-terminal stdin rejected"

# ---------- R11: `run long` still works after the queue_task refactor ----------
rm -f "$R/maint/"*
check R11 "long test cleared and queued for tonight 03:00" "$(sh "$SCRIPT" run long 2>&1)" "run long unchanged"
check R11b "long_forced: 1" "$(grep '^long_forced:' "$R/maint/state")" "run long sets forced"

# ---------- R12: nothing above wrote to the live box's journal or pool cache ----------
check R12 0 "$(journalctl -q --no-pager SYSLOG_IDENTIFIER=nas-maint --since "$START" 2>/dev/null | grep -c FAKE_)" \
  "no nas-maint journal line about the fake drives"
check R12b 1 "$([ -s "$R/journal.log" ] && echo 1 || echo 0)" "they went to the logger shim instead"
check R12c 0 "$(strings /etc/zfs/zpool.cache 2>/dev/null | grep -c "$POOL")" "test pool not in the live pool cache"

echo
echo "  passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
