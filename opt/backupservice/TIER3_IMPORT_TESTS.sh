#!/bin/bash
# TIER3_IMPORT_TESTS.sh -- tier3-health and tier3-sync import the tier-3
# pool themselves (tier3_ensure_imported in nas-backup; plan:
# TIER3_IMPORT_PLAN.md, Part 4).
#
# Run as root (it makes one block-device node in its scratch dir, which
# nothing ever opens). Touches nothing real: zpool, zfs, findmnt,
# smartctl, age, sgdisk and stty are fakes in $R/bin reached through
# nas-backup's NAS_* seams, the label link, mount point and events log
# all live in $R, and the suite refuses to start if any seam points
# elsewhere. Never touches the tier-3 drive, vault, /mnt/tier3 or
# /var/lib/nas-*.
#
# SCRIPT=<path> runs the suite against another copy. Controls: the
# pre-change nas-backup fails T2, T2b, T2d, T3, T3b, T3d, T4, T4b, T4c,
# T4d, T5b, T5e and T6; a copy whose import step always imports fails T1; a
# copy without the BUG-058 findmnt guard fails T5, T5b, T7 and T7b; a
# copy that imports even with NAS_TIER3_DEVICE set fails T8; a copy
# that always prints the rescue-boot hint fails T4e; a run whose
# boot-disk lookup fails (an lsblk fake printing nothing) fails T3e; a
# copy without the pool-health refusal and line (sweep-2 E7) fails
# T9SUSPENDED, T9FAULTED, T9c, T10 and T10b.
set -u
# Repo-relative default: the tree mirrors the install paths, so this finds
# the checkout's script, or /usr/local/bin's once installed.
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-backup}
R=$(mktemp -d)
PASS=0; FAIL=0
trap 'rm -rf "$R"' EXIT
mkdir -p "$R/bin" "$R/mnt" "$R/dev/disk/by-label"
mknod "$R/dev/sdz3" b 7 250 || { echo "cannot mknod (run as root)"; exit 1; }
: > "$R/dev/notablock"
POOL_NAME=portableT3scratch
LINK=$R/dev/disk/by-label/$POOL_NAME

cat > "$R/bin/zpool" <<'EOF'
#!/bin/sh
echo "$*" >> "$T3R/zpool.log"
# A pool lists when Z_LIST=yes or after a successful import here. Its
# health (`-o health`) is Z_HEALTH; Z_HEALTH=fail makes that query fail.
case "$1" in
	list)
		if [ "$Z_LIST" != yes ] && [ ! -f "$T3R/imported" ]; then
			echo "cannot open 'portableT3scratch': no such pool" >&2; exit 1
		fi
		case "$*" in
			*health*)
				[ "$Z_HEALTH" = fail ] && exit 1
				echo "$Z_HEALTH" ;;
			*) echo portableT3scratch ;;
		esac
		exit 0 ;;
	import)
		case "$Z_IMPORT" in
			ok) : > "$T3R/imported"; exit 0 ;;
			mountfail) : > "$T3R/imported"; echo "Import was successful, but unable to mount some datasets" >&2; exit 0 ;;
			foreign) echo "cannot import 'portableT3scratch': pool was previously in use from another system." >&2 ;;
			*) echo "cannot import 'portableT3scratch': I/O error" >&2 ;;
		esac
		exit 1 ;;
	status)
		printf '\tportableT3scratch  ONLINE\n\t  %s  ONLINE\n' "$Z_STATUS_PATH"; exit 0 ;;
esac
exit 0
EOF
# Asked by mountpoint, findmnt names the boot disk's partitions (the
# partition-table step's lookup); otherwise it is the BUG-058 mount check.
cat > "$R/bin/findmnt" <<'EOF'
#!/bin/sh
case "$*" in
	*"--mountpoint /boot/efi"*) echo /dev/nvme1n1p1; exit 0 ;;
	*"--mountpoint /"*) echo /dev/nvme1n1p2; exit 0 ;;
esac
echo "$*" >> "$T3R/findmnt.log"
[ "$F_MOUNTED" = yes ]
EOF
printf '#!/bin/sh\necho nvme1n1\n' > "$R/bin/lsblk"
mknod "$R/dev/nvme1n1" b 7 251 || exit 1
mkdir -p "$R/by-id"
ln -s "$R/dev/nvme1n1" "$R/by-id/nvme-MODEL_SERA"
cat > "$R/bin/smartctl" <<'EOF'
#!/bin/sh
echo "$*" >> "$T3R/smartctl.log"
echo "SMART overall-health self-assessment test result: PASSED"
EOF
cat > "$R/bin/zfs" <<'EOF'
#!/bin/sh
echo "$*" >> "$T3R/zfs.log"
case "$1" in
	list) echo "vault/os-backups/os-root@test" ;;
	send) echo "stream" ;;
esac
exit 0
EOF
cat > "$R/bin/age" <<'EOF'
#!/bin/sh
echo "$*" >> "$T3R/age.log"
while [ $# -gt 0 ]; do [ "$1" = -o ] && { cat > "$2"; exit 0; }; shift; done
exit 1
EOF
cat > "$R/bin/sgdisk" <<'EOF'
#!/bin/sh
echo "$*" >> "$T3R/sgdisk.log"
for a; do case "$a" in --backup=*) echo table > "${a#--backup=}" ;; esac; done
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$R/bin/stty"
chmod +x "$R/bin/"*

unset NAS_TIER3_DEVICE
export T3R=$R NAS_ZPOOL=$R/bin/zpool NAS_ZFS=$R/bin/zfs NAS_FINDMNT=$R/bin/findmnt \
  NAS_SMARTCTL=$R/bin/smartctl NAS_AGE=$R/bin/age NAS_SGDISK=$R/bin/sgdisk \
  NAS_STTY=$R/bin/stty NAS_TIER3_LINK=$LINK NAS_TIER3_MOUNT=$R/mnt \
  NAS_EVENTS_LOG=$R/events.log NAS_TIER3_POOL=$POOL_NAME \
  NAS_BACKUP_STATE_DIR=$R/state NAS_LSBLK=$R/bin/lsblk NAS_DEV_DIR=$R/dev \
  NAS_BYID_DIR=$R/by-id
for v in NAS_ZPOOL NAS_ZFS NAS_FINDMNT NAS_SMARTCTL NAS_AGE NAS_SGDISK NAS_STTY \
         NAS_TIER3_LINK NAS_TIER3_MOUNT NAS_EVENTS_LOG NAS_BACKUP_STATE_DIR \
         NAS_LSBLK NAS_DEV_DIR NAS_BYID_DIR; do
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
reset() {
	rm -f "$R"/*.log "$R/out" "$R/rc" "$R/imported"; rm -rf "$R/mnt/current"
	export Z_LIST=no Z_IMPORT=ok F_MOUNTED=yes Z_STATUS_PATH=$R/dev/sdz3 \
		Z_HEALTH=ONLINE
	ln -sfn "$R/dev/sdz3" "$LINK"
}
run() { sh "$SCRIPT" "$@" > "$R/out" 2>&1; echo $? > "$R/rc"; }
# cnt <pattern> <log>: matching lines; 0 when the fake never ran (no log)
cnt() { if [ -f "$2" ]; then grep -c -E -- "$1" "$2"; else echo 0; fi; }
n_import() { cnt '^import' "$R/zpool.log"; }
has() { grep -cF -- "$1" "$R/out"; }

# ---------- T1: already imported -> no import ----------
reset; Z_LIST=yes; run tier3-health
check T1 0 "$(n_import)" "already imported: no import call"
check T1b 0 "$(cat "$R/rc")" "and tier3-health succeeds"

# ---------- T2: not imported, link absent ----------
reset; rm -f "$LINK"; run tier3-health
check T2 1 "$(cat "$R/rc")" "no drive: exit 1"
check T2b 1 "$(has 'tier-3 drive not detected')" "says not detected"
check T2c 0 "$(n_import)" "no import call"

# ---------- T2d: link resolves to something that is not a block device ----------
reset; ln -sfn "$R/dev/notablock" "$LINK"; run tier3-health
check T2d 1 "$(has 'tier-3 drive not detected')" "non-block target: not detected"
check T2e 0 "$(n_import)" "and no import call"

# ---------- T3: not imported, link present -> one narrow import ----------
reset; run tier3-sync
check T3 1 "$(n_import)" "exactly one import"
check T3b "import -d $R/dev/sdz3 -R $R/mnt $POOL_NAME" "$(grep '^import' "$R/zpool.log" 2>/dev/null)" "import reads only the resolved device"
check T3c 0 "$(cnt '(^| )-f( |$)' "$R/zpool.log")" "never forced"
check T3d 1 "$(has "imported $POOL_NAME at $R/mnt -- run tier3-eject before unplugging")" "reminder printed"
check T3e 0 "$(cat "$R/rc")" "and the sync completes"

# ---------- T4: import refused, another system ----------
reset; Z_IMPORT=foreign; run tier3-health
check T4 1 "$(cat "$R/rc")" "refused import: exit 1"
check T4b 1 "$(has 'the rescue boot used this drive last')" "hint printed"
check T4c 1 "$(n_import)" "no second import"

# ---------- T4d: import refused for another reason -> no rescue hint ----------
reset; Z_IMPORT=other; run tier3-health
check T4d 1 "$(cat "$R/rc")" "other refusal: exit 1"
check T4e 0 "$(has 'the rescue boot used this drive last')" "no rescue-boot hint"

# ---------- T5: imported but not mounted (tier3-sync) ----------
reset; F_MOUNTED=no; run tier3-sync
check T5 1 "$(cat "$R/rc")" "unmounted after import: exit 1"
check T5b 1 "$(has 'check its mountpoint')" "mountpoint hint"
check T5c 0 "$(cnt '^export' "$R/zpool.log")" "no export"
check T5d 0 "$(cnt '^set' "$R/zfs.log")" "no zfs set"

# ---------- T5e: import works but cannot mount -> zpool's reason shown ----------
reset; Z_IMPORT=mountfail; F_MOUNTED=no; run tier3-sync
check T5e 1 "$(has 'unable to mount some datasets')" "zpool's mount failure reaches the operator"

# ---------- T6: status path is a link -> whole disk to smartctl ----------
reset; Z_LIST=yes; ln -sfn "$R/dev/sdz3" "$R/dev/disk/by-label/tierlink"
Z_STATUS_PATH=$R/dev/disk/by-label/tierlink; run tier3-health
check T6 "-d sntasmedia -a $R/dev/sdz" "$(head -1 "$R/smartctl.log" 2>/dev/null)" "link resolved, digits stripped"

# ---------- T7: already imported, nothing mounted (BUG-058 guard) ----------
reset; Z_LIST=yes; F_MOUNTED=no; run tier3-sync
check T7 1 "$(cat "$R/rc")" "refused: exit 1"
check T7b 0 "$(cnt '^send' "$R/zfs.log")" "no zfs send"

# ---------- T8: NAS_TIER3_DEVICE set -> no import, SMART on that device ----------
reset; NAS_TIER3_DEVICE=$R/dev/sdq run tier3-health
check T8 0 "$(n_import)" "override: no import call"
check T8b "-d sntasmedia -a $R/dev/sdq" "$(head -1 "$R/smartctl.log" 2>/dev/null)" "override device used"
check T8c 0 "$(has 'pool health:')" "override, pool not imported: no health line"
check T8d 1 "$(cnt '' "$R/smartctl.log")" "and SMART still runs"

# ---------- T9: tier3-sync runs only on an ONLINE pool ----------
for h in SUSPENDED FAULTED; do
	reset; Z_LIST=yes; Z_HEALTH=$h; run tier3-sync
	check "T9$h" "1 1 1 0" \
		"$(cat "$R/rc") $(has "the tier-3 pool is $h") $(has "zpool clear $POOL_NAME") $(cnt '^send' "$R/zfs.log")" \
		"$h: refused (exit 1), says so, names the pool, no send"
done
reset; Z_LIST=yes; Z_HEALTH=fail; run tier3-sync
check T9c "1 1" "$(cat "$R/rc") $(has 'the tier-3 pool is UNKNOWN')" "no health answer: refused as UNKNOWN"
reset; Z_LIST=yes; run tier3-sync
check T9d "0 1" "$(cat "$R/rc") $(cnt '^send' "$R/zfs.log")" "ONLINE: the sync runs"

# ---------- T10: tier3-health shows the health, never gates on it ----------
reset; Z_LIST=yes; Z_HEALTH=SUSPENDED; run tier3-health
check T10 "1 1" "$(has 'pool health: SUSPENDED') $(cnt '' "$R/smartctl.log")" "SUSPENDED: line shown, SMART still runs"
reset; Z_LIST=yes; NAS_TIER3_DEVICE=$R/dev/sdq run tier3-health
check T10b 1 "$(has 'pool health: ONLINE')" "override, pool listed: line shown"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
