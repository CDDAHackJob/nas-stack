#!/bin/bash
# DRIVE_HEALTH_PLAN.md section 8 -- T2..T11 against the real poll.lua reader.
#
# Runs poll.lua HEADLESS under lua5.1 with NAS_STATE_DIR pointed at a throwaway
# fixture dir. No second conky, so the "never render-test poll.lua live" ban (both
# copies write the same state files) is never approached: nothing here writes to
# /var/lib/nas-conky and nothing here starts a renderer.
set -u
# Repo-relative default: poll.lua sits beside this suite, in a checkout and
# once installed.
POLL=${POLL:-$(cd "$(dirname "$0")" && pwd)/poll.lua}
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
PASS=0; FAIL=0

IDS=(
  ata-ST10000VE001-3BX101_TESTSN01
  ata-ST10000VE001-3BX101_TESTSN02
  ata-ST10000VE001-3BX101_TESTSN03
  ata-ST10000VX0004-1ZE101_TESTSN04
  ata-ST10000VN0004-1ZD101_TESTSN05
  ata-ST10000VN0004-1ZD101_TESTSN06
  ata-ST10000VN0004-1ZD101_TESTSN07
  ata-ST10000VN0004-1ZD101_TESTSN08
)

# poll.lua resolves slots from HBA bays at runtime. NAS_DISK_MAP replaces that
# probe with a fixture `hddN<TAB>by-id` map, so these tests never depend on which
# drives are physically installed. IDS are fixture names; any by-id names work.
disk_map() {  # disk_map <file> <id-for-hdd1> ... <id-for-hdd8>; "-" = empty bay
  local f=$1 n=0; shift; : > "$f"
  for id in "$@"; do n=$((n+1)); [ "$id" = "-" ] || printf 'hdd%s\t%s\n' "$n" "$id" >> "$f"; done
}
MAP=$ROOT/disk.map
disk_map "$MAP" "${IDS[@]}"

# fixture <dir> <smart-age> <zpool-age> ; then callers append rows
fixture() {
  local d=$1 sage=$2 zage=$3
  rm -rf "$d"; mkdir -p "$d/heartbeats" "$d/active"
  echo $(( $(date +%s) - sage )) > "$d/heartbeats/smart"
  echo $(( $(date +%s) - zage )) > "$d/heartbeats/zpool"
  : > "$d/feed-smart.state"; : > "$d/feed-zpool.state"
}
smart_row() { printf '%s\t%s\t%s\tsig\t1785115706\t-\n' "$1" "$2" "${3:-0:0:0:0:0}" >> "$4/feed-smart.state"; }
zpool_row() { printf 'dev:%s\t%s\t%s\n' "$1" "$2" "${3:-ONLINE:0:0:0}" >> "$4/feed-zpool.state"; }

zones() {  # zones <state-dir> [disk-map] -> "z1 z2 ... z8 joined", or ERROR
  # A poll that throws anywhere prints its error and returns ERROR, so every
  # check fails instead of reading zones a half-run poll left behind.
  NAS_STATE_DIR="$1" NAS_DISK_MAP="${2:-$MAP}" lua5.1 -e "
    dofile('$POLL')
    local ok, err = pcall(conky_poll)
    if not ok then io.stderr:write('conky_poll: ', tostring(err), '\n') print('ERROR') return end
    local t={} for i=1,8 do t[#t+1]=conky_drive_zone(i) end
    t[#t+1]=conky_drives_joined() print(table.concat(t,' '))"
}

check() {  # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-5s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-5s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}

# ---------- T2: zone folding = max(smart, zfs) ----------
D=$ROOT/t2; fixture "$D" 10 10
for i in 0 1 2 3 4 5 6 7; do smart_row "${IDS[$i]}" 0 "" "$D"; zpool_row "${IDS[$i]}" 0 "" "$D"; done
# override three slots
: > "$D/feed-smart.state"; : > "$D/feed-zpool.state"
smart_row "${IDS[0]}" 1 "" "$D"; zpool_row "${IDS[0]}" 0 "" "$D"   # 1,0 -> 1
smart_row "${IDS[1]}" 0 "" "$D"; zpool_row "${IDS[1]}" 2 "" "$D"   # 0,2 -> 2
smart_row "${IDS[2]}" 1 "" "$D"; zpool_row "${IDS[2]}" 3 "" "$D"   # 1,3 -> 3
smart_row "${IDS[3]}" 7 "" "$D"; zpool_row "${IDS[3]}" 0 "" "$D"   # 7 clamps to 3
# -2 in BOTH files: a -2 beside a 0 reads 0 through max() with or without
# the clamp, so only this pair reaches the lower clamp.
smart_row "${IDS[4]}" -2 "" "$D"; zpool_row "${IDS[4]}" -2 "" "$D" # -2 clamps to 0
for i in 5 6 7; do smart_row "${IDS[$i]}" 0 "" "$D"; zpool_row "${IDS[$i]}" 0 "" "$D"; done
check T2 "1 2 3 3 0 0 0 0 8" "$(zones "$D")" "max(smart,zfs) folding + clamp"

# ---------- T3: static realloc stays coloured (logsev 1, activesev 0) ----------
D=$ROOT/t3; fixture "$D" 10 10
for i in 0 1 2 3 4 5 6 7; do
  if [ $i -eq 4 ]; then smart_row "${IDS[$i]}" 1 "0:224:0:0:0" "$D"; else smart_row "${IDS[$i]}" 0 "" "$D"; fi
  zpool_row "${IDS[$i]}" 0 "" "$D"
done
check T3 "0 0 0 0 1 0 0 0 8" "$(zones "$D")" "logsev=1 with activesev=0 reads YELLOW not green"

# ---------- T4 / T5: heartbeat staleness ----------
D=$ROOT/t4; fixture "$D" 2000 10
for i in 0 1 2 3 4 5 6 7; do smart_row "${IDS[$i]}" 0 "" "$D"; zpool_row "${IDS[$i]}" 0 "" "$D"; done
check T4 "-1 -1 -1 -1 -1 -1 -1 -1 0" "$(zones "$D")" "smart heartbeat >1800s -> ALL grey"

D=$ROOT/t5; fixture "$D" 10 400
for i in 0 1 2 3 4 5 6 7; do smart_row "${IDS[$i]}" 0 "" "$D"; zpool_row "${IDS[$i]}" 0 "" "$D"; done
check T5 "-1 -1 -1 -1 -1 -1 -1 -1 0" "$(zones "$D")" "zpool heartbeat >180s -> ALL grey"

# ---------- T6: in zpool, absent from smart ----------
D=$ROOT/t6; fixture "$D" 10 10
for i in 0 1 2 3 4 5 6 7; do
  [ $i -ne 4 ] && smart_row "${IDS[$i]}" 0 "" "$D"
  zpool_row "${IDS[$i]}" 0 "" "$D"
done
check T6 "0 0 0 0 -1 0 0 0 7" "$(zones "$D")" "slot missing from one file greys, others unaffected"

# ---------- T7: join-key mismatch ----------
D=$ROOT/t7; fixture "$D" 10 10
for i in 0 1 2 3 4 5 6 7; do smart_row "${IDS[$i]}" 0 "" "$D"; zpool_row "RENAMED-${IDS[$i]}" 0 "" "$D"; done
check T7 "-1 -1 -1 -1 -1 -1 -1 -1 0" "$(zones "$D")" "renamed entities -> all grey AND joined==0"

# ---------- T8: malformed rows ----------
D=$ROOT/t8; fixture "$D" 10 10
for i in 0 1 2 3 4 5 6 7; do zpool_row "${IDS[$i]}" 0 "" "$D"; done
smart_row "${IDS[0]}" 0 "" "$D"
printf '%s\tNOTANUMBER\t0:0:0:0:0\tsig\t1\t-\n' "${IDS[1]}" >> "$D/feed-smart.state"
printf '%s' "${IDS[2]}" >> "$D/feed-smart.state"            # truncated, no newline
printf '\n' >> "$D/feed-smart.state"
for i in 3 4 5 6 7; do smart_row "${IDS[$i]}" 0 "" "$D"; done
check T8 "0 -1 -1 0 0 0 0 0 6" "$(zones "$D")" "non-numeric + truncated rows grey, no Lua error"

# ---------- T10: row order must not affect display order ----------
D=$ROOT/t10; fixture "$D" 10 10
for i in 7 3 0 5 4 1 6 2; do smart_row "${IDS[$i]}" $(( i == 4 ? 2 : 0 )) "" "$D"; done
for i in 0 1 2 3 4 5 6 7; do zpool_row "${IDS[$i]}" 0 "" "$D"; done
check T10 "0 0 0 0 2 0 0 0 8" "$(zones "$D")" "shuffled smart rows -> slot 5 still the marked one"

# ---------- T11: mid-replace, 10 dev rows against 8 slots ----------
D=$ROOT/t11; fixture "$D" 10 10
for i in 0 1 2 3 4 5 6 7; do smart_row "${IDS[$i]}" 0 "" "$D"; done
smart_row "ata-NEWDRIVE-REPLACEMENT_XYZ123" 0 "" "$D"
for i in 0 1 2 3; do zpool_row "${IDS[$i]}" 0 "" "$D"; done
zpool_row "replacing-4" 0 "" "$D"
zpool_row "${IDS[4]}" 2 "" "$D"                              # outgoing, degraded
zpool_row "ata-NEWDRIVE-REPLACEMENT_XYZ123" 0 "" "$D"        # incoming, unmapped
for i in 5 6 7; do zpool_row "${IDS[$i]}" 0 "" "$D"; done
check T11 "0 0 0 0 2 0 0 0 8" "$(zones "$D")" "replacing-N + incoming ignored; slot 5 keeps outgoing sev; NO SHIFT"

# ---------- T12: a new drive in bay 5 takes slot 5 with no poll.lua edit ----------
D=$ROOT/t12; fixture "$D" 10 10
NEW=ata-NEWDRIVE-REPLACEMENT_XYZ123
disk_map "$ROOT/t12.map" "${IDS[0]}" "${IDS[1]}" "${IDS[2]}" "${IDS[3]}" "$NEW" "${IDS[5]}" "${IDS[6]}" "${IDS[7]}"
for i in 0 1 2 3 5 6 7; do smart_row "${IDS[$i]}" 0 "" "$D"; zpool_row "${IDS[$i]}" 0 "" "$D"; done
smart_row "$NEW" 2 "" "$D"; zpool_row "$NEW" 0 "" "$D"
check T12 "0 0 0 0 2 0 0 0 8" "$(zones "$D" "$ROOT/t12.map")" "bay map, not a serial list, decides the slot"

# ---------- T13: an empty bay greys only its own slot ----------
D=$ROOT/t13; fixture "$D" 10 10
disk_map "$ROOT/t13.map" "${IDS[0]}" "${IDS[1]}" "${IDS[2]}" "${IDS[3]}" "${IDS[4]}" - "${IDS[6]}" "${IDS[7]}"
for i in 0 1 2 3 4 5 6 7; do smart_row "${IDS[$i]}" 0 "" "$D"; zpool_row "${IDS[$i]}" 0 "" "$D"; done
check T13 "0 0 0 0 0 -1 0 0 7" "$(zones "$D" "$ROOT/t13.map")" "empty bay 6 greys; its drive's rows match no slot"

echo
echo "  passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
