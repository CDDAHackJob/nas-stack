#!/bin/bash
# BACKUP_PIPELINE_TESTS.sh -- nas-backup's send/encrypt step, the capture's
# rsync flags and refusals (os-root not mounted, tier-1 key mismatch),
# `run --force`'s outcome report, the weekly staleness check and the
# snapshot hook's clock guard.
#
# Run as root. Touches nothing real: zfs, zpool, age, rsync, sgdisk,
# sanoid, findmnt, stty, timedatectl, date, systemctl and journalctl are
# fakes in $R/bin reached through nas-backup's NAS_* seams; the real
# age-keygen only makes and reads scratch keys in $R; every state,
# artifact, dataset, site and log path lives in $R, and the suite refuses
# to start if any seam points elsewhere.
#
# SCRIPT=<path> runs the suite against another copy. Controls: the
# pre-change nas-backup fails P4, P5, P5b, P6c, P6d, C1, C3, C3b, S2, S3,
# S5, S8 and H1; a copy whose send_and_encrypt ignores the send's exit code (a
# plain pipe) fails P2 and P2b; a copy whose EXIT trap does not restore
# the terminal fails P6d and P7c; a copy that dumps a fixed /dev/nvme0n1
# with no boot-disk lookup (66a1f34) fails every PT check but PT1b; a
# copy without sweep-2's E1, E3 and E6 fails M-unmounted, M-elsewhere,
# K1, K2 and every F check.
set -u
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-backup}
R=$(mktemp -d) || exit 1
case "$R" in /tmp/?*) ;; *) echo "refusing to run: scratch dir '$R' is not under /tmp"; exit 1 ;; esac
PASS=0; FAIL=0
trap 'rm -rf "${R:?}"' EXIT
mkdir -p "$R/bin"
REAL_DATE=$(command -v date)

cat > "$R/bin/zfs" <<'EOF'
#!/bin/sh
echo "$*" >> "$PR/zfs.log"
last=""; for a; do last=$a; done
case "$1" in
	list)
		case "$*" in
			*"-o creation"*)
				case "$last" in
					*/os-root) [ -n "$SNAP_TS" ] && echo "$SNAP_TS" ;;
					*) [ -n "$SAN_TS" ] && echo "$SAN_TS" ;;
				esac ;;
			*"-o name"*) echo "testpool/os-backups/os-root@test" ;;
		esac
		exit 0 ;;
	send)
		ls -a "$PR/mnt/current" "$PR/recovery/current" >> "$PR/ls.log" 2>/dev/null
		case "$ZSEND" in
			fail) printf 'PARTIAL'; exit 1 ;;
			slow) printf 'A'; sleep 5; printf 'B' ;;
			*) printf 'STREAM' ;;
		esac
		exit 0 ;;
esac
exit 0
EOF
cat > "$R/bin/age" <<'EOF'
#!/bin/sh
echo "$*" >> "$PR/age.log"
out=""
while [ $# -gt 0 ]; do
	case "$1" in -d) exit 1 ;; -o) out=$2; shift ;; esac
	shift
done
[ -n "$out" ] || exit 1
if [ "$AGE_MODE" = fail ]; then cat > /dev/null; exit 1; fi
cat > "$out"
EOF
cat > "$R/bin/rsync" <<'EOF'
#!/bin/sh
echo "$*" >> "$PR/rsync.log"
exit 0
EOF
cat > "$R/bin/sgdisk" <<'EOF'
#!/bin/sh
last=""; for a; do last=$a; done
echo "$last" >> "$PR/sgdisk.log"
for a; do case "$a" in --backup=*) echo table > "${a#--backup=}" ;; esac; done
exit 0
EOF
# findmnt: the os-root source query (below), the source of / and
# /boot/efi when asked by mountpoint (the boot-disk lookup); any other
# call is tier3-sync's "is it mounted" check.
cat > "$R/bin/findmnt" <<'EOF'
#!/bin/sh
# The capture's os-root check asks `-n -o SOURCE /$root_ds`; with
# NAS_BACKUP_DS=$R/ds that path is //<R>/ds/os-root. ROOT_MNT picks the
# answer: mounted (the dataset), elsewhere (another source), unmounted
# (nothing, exit 1, as the real findmnt does for a non-mountpoint).
case "$*" in
	*"-o SOURCE /$PR/ds/os-root")
		case "$ROOT_MNT" in
			mounted) echo "$PR/ds/os-root" ;;
			elsewhere) echo "testpool/other" ;;
			*) exit 1 ;;
		esac
		exit 0 ;;
esac
case "$*" in
	*"--mountpoint /boot/efi"*) [ -n "$EFI_SRC" ] && echo "$EFI_SRC" ;;
	*"--mountpoint /"*) [ -n "$ROOT_SRC" ] && echo "$ROOT_SRC" ;;
esac
exit 0
EOF
# lsblk -no PKNAME <partition>: the disk name, or nothing when LSBLK_EMPTY=1.
cat > "$R/bin/lsblk" <<'EOF'
#!/bin/sh
[ "$LSBLK_EMPTY" = 1 ] && exit 0
last=""; for a; do last=$a; done
b=${last##*/}
echo "${b%p[0-9]*}"
EOF
# Disks: nvme1n1 is the boot disk, nvme0n1 the other one, nvme7n1 a name
# that is not a block device. by-id carries the aliases the record skips.
mkdir -p "$R/dev" "$R/by-id"
mknod "$R/dev/nvme1n1" b 7 251 || { echo "cannot mknod (run as root)"; exit 1; }
mknod "$R/dev/nvme0n1" b 7 252 || exit 1
: > "$R/dev/nvme7n1"
ln -s "$R/dev/nvme1n1" "$R/by-id/nvme-MODEL_SERA"
ln -s "$R/dev/nvme1n1" "$R/by-id/nvme-MODEL_SERA_1"
ln -s "$R/dev/nvme1n1" "$R/by-id/nvme-eui.0001"
ln -s "$R/dev/nvme1n1p1" "$R/by-id/nvme-MODEL_SERA-part1"
ln -s "$R/dev/nvme0n1" "$R/by-id/nvme-MODEL_SERB"
ln -s "$R/dev/nvme0n1" "$R/by-id/nvme-MODEL_SERB_1"
cat > "$R/bin/sanoid" <<'EOF'
#!/bin/sh
echo "$*" >> "$PR/sanoid.log"
case "$*" in *--monitor-snapshots*) exit "${MON_RC:-0}" ;; esac
exit 0
EOF
cat > "$R/bin/timedatectl" <<'EOF'
#!/bin/sh
echo "$CLOCK"
EOF
cat > "$R/bin/date" <<EOF
#!/bin/sh
for a; do case "\$a" in -d|-d*|--date*) exec $REAL_DATE "\$@" ;; esac; done
exec $REAL_DATE -d "@\$FAKE_NOW" "\$@"
EOF
# zpool (also the smartctl fake): the tier-3 pool is ONLINE when asked
# its health, so tier3-sync proceeds; any other call names the pool.
cat > "$R/bin/zpool" <<'EOF'
#!/bin/sh
case "$*" in *"-o health"*) echo ONLINE ;; *) echo testpool ;; esac
exit 0
EOF
# systemctl and journalctl for `run --force`. ActiveState is SC_STATE;
# InvocationID is SC_ID0 until a start, SC_ID1 after; a start exits SC_RC
# and consumes the force flag as the service would, unless SC_FLAG=keep;
# Result and ExecMainStatus are SC_RESULT and SC_STATUS.
cat > "$R/bin/systemctl" <<'EOF'
#!/bin/sh
echo "$*" >> "$PR/systemctl.log"
case "$1" in
	start)
		: > "$PR/started"
		[ "$SC_FLAG" = keep ] || rm -f "$NAS_BACKUP_STATE_DIR/.force"
		exit "$SC_RC" ;;
	show)
		case "$*" in
			*InvocationID*) if [ -f "$PR/started" ]; then echo "$SC_ID1"; else echo "$SC_ID0"; fi ;;
			*ActiveState*) echo "$SC_STATE" ;;
			*Result*) echo "$SC_RESULT" ;;
			*ExecMainStatus*) echo "$SC_STATUS" ;;
		esac
		exit 0 ;;
esac
exit 1
EOF
cat > "$R/bin/journalctl" <<'EOF'
#!/bin/sh
echo "$*" >> "$PR/journalctl.log"
echo "RUN-LINE from the journal"
EOF
cat > "$R/bin/stty" <<'EOF'
#!/bin/sh
[ "$1" = -g ] && { echo SAVED-STATE; exit 0; }
echo "$*" >> "$PR/stty.log"
EOF
chmod +x "$R/bin/"*
# A real scratch key pair for the capture's key-match check (age-keygen
# only reads the key file it is given), plus a second pair's public key
# for the mismatch case.
age-keygen -o "$R/tier1.key" 2>/dev/null && age-keygen -y "$R/tier1.key" > "$R/tier1.pub" \
  && age-keygen -o "$R/other.key" 2>/dev/null && age-keygen -y "$R/other.key" > "$R/other.pub" \
  || { echo "cannot make scratch age keys (age-keygen)"; exit 1; }
cp "$R/tier1.pub" "$R/good.pub"

printf '[testpool/test]\n\tuse_template = t\n[template_t]\n\tautosnap = yes\n' > "$R/sanoid.conf"
export PR=$R NAS_ZFS=$R/bin/zfs NAS_AGE=$R/bin/age NAS_RSYNC=$R/bin/rsync \
  NAS_SGDISK=$R/bin/sgdisk NAS_SANOID=$R/bin/sanoid NAS_SANOID_CONF=$R/sanoid.conf \
  NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file NAS_DATE=$R/bin/date NAS_ZPOOL=$R/bin/zpool \
  NAS_FINDMNT=$R/bin/findmnt NAS_STTY=$R/bin/stty NAS_SMARTCTL=$R/bin/zpool \
  NAS_LSBLK=$R/bin/lsblk NAS_DEV_DIR=$R/dev NAS_BYID_DIR=$R/by-id \
  NAS_BACKUP_STATE_DIR=$R/state NAS_RECOVERY_DIR=$R/recovery \
  NAS_EVENTS_LOG=$R/events.log NAS_BACKUP_LAST_FILE=$R/backup-last \
  NAS_MAINT_RUN_LOCK=$R/maint/.run.lock NAS_TIER3_MOUNT=$R/mnt \
  NAS_TIER3_LINK=$R/t3link NAS_BACKUP_DS=$R/ds NAS_SITE=$R/site \
  NAS_AGE_TIER1_PUB=$R/tier1.pub NAS_AGE_TIER1_KEY=$R/tier1.key \
  NAS_POOL=testpool NAS_TIER3_POOL=testt3 \
  NAS_SYSTEMCTL=$R/bin/systemctl NAS_JOURNALCTL=$R/bin/journalctl
unset NAS_TIER3_DEVICE NAS_FLOCK NAS_TIMEOUT
for v in NAS_ZFS NAS_AGE NAS_RSYNC NAS_SGDISK NAS_SANOID NAS_SANOID_CONF \
         NAS_TIMEDATECTL NAS_DATE NAS_ZPOOL NAS_FINDMNT NAS_STTY NAS_SMARTCTL \
         NAS_SYSTEMCTL NAS_JOURNALCTL \
         NAS_LSBLK NAS_DEV_DIR NAS_BYID_DIR \
         NAS_BACKUP_STATE_DIR NAS_RECOVERY_DIR NAS_EVENTS_LOG NAS_BACKUP_LAST_FILE \
         NAS_MAINT_RUN_LOCK NAS_TIER3_MOUNT NAS_TIER3_LINK NAS_BACKUP_DS NAS_SITE \
         NAS_AGE_TIER1_PUB NAS_AGE_TIER1_KEY; do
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
FINAL=$R/mnt/current/os-current.zfssend.age
reset() {
  rm -rf "${R:?}/state" "${R:?}/recovery" "${R:?}/mnt" "${R:?}/ds" \
    "${R:?}/site" "${R:?}/maint" "${R:?}"/*.log "${R:?}/out" "${R:?}/backup-last" \
    "${R:?}/started"
  mkdir -p "$R/state" "$R/recovery/current" "$R/mnt/current" "$R/ds" "$R/site" "$R/maint"
  echo OLD > "$FINAL"
  export ZSEND=ok AGE_MODE=ok CLOCK=yes MON_RC=0 SNAP_TS="" SAN_TS="" \
    ROOT_SRC=/dev/nvme1n1p2 EFI_SRC=/dev/nvme1n1p1 LSBLK_EMPTY=0 ROOT_MNT=mounted \
    SC_STATE=inactive SC_ID0=id0 SC_ID1=id1 SC_RC=0 SC_RESULT=success SC_STATUS=0 \
    SC_FLAG=consume \
    FAKE_NOW=$("$REAL_DATE" -d '2026-12-18 03:31:00' +%s)
}
run() { sh "$SCRIPT" "$@" > "$R/out" 2>&1; echo $? > "$R/rc"; }
tmps() { ls -a "$R/mnt/current" | grep -c '\.tmp$'; }
ev() {  # ev <source>: severity of the last event from that source, or none
  awk -F'\t' -v s="$1" '$3 == s { v = $2 } END { print (v == "" ? "none" : v) }' \
    "$R/events.log" 2>/dev/null || echo none
}
# The script reads events through its own lock dir; make sure the file exists.
evs() { [ -f "$R/events.log" ] || : > "$R/events.log"; ev "$1"; }

# ---------- P: send_and_encrypt through tier3-sync ----------
reset; run tier3-sync
check P1 0 "$(cat "$R/rc")" "success exits 0"
check P1b STREAM "$(cat "$FINAL")" "final holds the encrypted stream"
check P1c 0 "$(tmps)" "no temp left"
check P4 0 "$(grep -c 'raw\.tmp' "$R/ls.log")" "no plaintext temp exists while streaming"

reset; ZSEND=fail run tier3-sync
check P2 1 "$(cat "$R/rc")" "failed send exits 1"
check P2b OLD "$(cat "$FINAL")" "failed send leaves the old artifact"
check P2c 0 "$(tmps)" "and no temp"

reset; AGE_MODE=fail run tier3-sync
check P3 1 "$(cat "$R/rc")" "failed age exits 1"
check P3b OLD "$(cat "$FINAL")" "failed age leaves the old artifact"
check P3c 0 "$(tmps)" "and no temp"

reset; echo secret > "$R/mnt/current/os-current.zfssend.age.123.raw.tmp"; run tier3-sync
check P5 0 "$(ls "$R/mnt/current" | grep -c 'raw\.tmp')" "old plaintext temp removed"
check P5b 1 "$(grep -c 'removed a plaintext temp' "$R/out")" "and named"

reset; export ZSEND=slow
setsid sh "$SCRIPT" tier3-sync > "$R/out" 2>&1 &
pid=$!
for _ in $(seq 1 40); do [ -s "$R/ls.log" ] && break; sleep 0.1; done
sleep 0.3
kill -HUP -- "-$pid" 2>/dev/null
wait "$pid"; rc=$?
check P6 1 "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "HUP mid-stream exits non-zero (rc $rc)"
check P6b OLD "$(cat "$FINAL")" "and leaves the old artifact"
check P6c 0 "$(tmps)" "and no temp"
check P6d SAVED-STATE "$(tail -1 "$R/stty.log")" "and the terminal state is restored"

# Ctrl-C at the passphrase prompt: INT to the whole group, as a terminal
# sends it. A job started with & inherits SIGINT ignored, which a shell
# can neither trap nor reset; a terminal's foreground job has it at the
# default. The launcher restores the default, then starts a new session.
reset; export ZSEND=slow
python3 -I -c 'import os, signal, sys
signal.signal(signal.SIGINT, signal.SIG_DFL)
os.setsid()
os.execvp("sh", ["sh"] + sys.argv[1:])' "$SCRIPT" tier3-sync > "$R/out" 2>&1 &
pid=$!
for _ in $(seq 1 40); do [ -s "$R/ls.log" ] && break; sleep 0.1; done
sleep 0.3
kill -INT -- "-$pid" 2>/dev/null
wait "$pid"; rc=$?
check P7 1 "$([ "$rc" -ne 0 ] && echo 1 || echo 0)" "Ctrl-C mid-stream exits non-zero (rc $rc)"
check P7b OLD "$(cat "$FINAL")" "and leaves the old artifact"
check P7c SAVED-STATE "$(tail -1 "$R/stty.log")" "and the terminal state is restored"

# ---------- C: the capture's rsync flags and the keys event ----------
reset; echo testadmin > "$R/site/admin-user"; touch "$R/state/.force"
run scheduled-run
check C1 1 "$(grep -- ' / ' "$R/rsync.log" | grep -- '-aHAX' | grep -c -- '--numeric-ids')" "root leg: -aHAX --numeric-ids"
check C2 -a "$(grep -- '/boot/efi/ ' "$R/rsync.log" | awk '{print $1}')" "EFI leg: plain -a"
check C3 1 "$(evs backup)" "missing authorized_keys: sev-1 event"
check C3b 1 "$(grep -c 'no authorized_keys for testadmin' "$R/events.log")" "naming the login"

# ---------- PT: the partition table comes from the boot disk ----------
PTF=$R/recovery/current/partition-table.sgdisk
# cnt0 <pattern> <file>: matching lines, 0 when the file does not exist
cnt0() { cat "$2" 2>/dev/null | grep -c -e "$1"; }
capture() {  # a forced scheduled-run with an old table file in place
  echo testadmin > "$R/site/admin-user"; touch "$R/state/.force"
  echo OLDTABLE > "$PTF"
  run scheduled-run
}
reset; capture
check PT1 "$R/dev/nvme1n1" "$(tail -1 "$R/sgdisk.log" 2>/dev/null)" "capture dumps the disk holding / and /boot/efi"
check PT1b 0 "$(cat "$R/rc")" "and succeeds"
check PT5 "boot nvme-MODEL_SERA|other nvme-MODEL_SERB" \
  "$(sort "$R/recovery/current/boot-disk.txt" 2>/dev/null | paste -sd'|')" \
  "boot-disk.txt: one name per disk, aliases skipped"
pt_refused() {  # pt_refused <id> <what>: nothing ran, old table kept
  check "$1" 1 "$(cat "$R/rc")" "$2: capture fails"
  check "${1}b" 0 "$(( $(cnt0 . "$R/rsync.log") + $(cnt0 . "$R/sgdisk.log") + $(cnt0 '^snapshot' "$R/zfs.log") + $(cnt0 '^send' "$R/zfs.log") ))" "$2: no rsync, sgdisk, snapshot or send"
  check "${1}c" OLDTABLE "$(cat "$PTF")" "$2: old table kept"
}
reset; ROOT_SRC=/dev/nvme0n1p2; capture; pt_refused PT2 "/ and /boot/efi on different disks"
# PT3d and PT4d name the check that refused: without it a later check
# (the block test, the by-id lookup) would still refuse, for another reason.
reset; LSBLK_EMPTY=1; capture; pt_refused PT3 "lsblk gives nothing"
check PT3d 1 "$(grep -c 'cannot find the boot disk' "$R/out")" "lsblk gives nothing: refused by the lookup check"
reset; ROOT_SRC=/dev/nvme7n1p2 EFI_SRC=/dev/nvme7n1p1; capture; pt_refused PT4 "not a block device"
check PT4d 1 "$(grep -c 'is not a block device' "$R/out")" "not a block device: refused by the block-device check"

reset; run tier3-sync
check PT6 "$R/dev/nvme1n1" "$(tail -1 "$R/sgdisk.log" 2>/dev/null)" "tier3-sync dumps the boot disk"
check PT6b "boot nvme-MODEL_SERA|other nvme-MODEL_SERB" \
  "$(sort "$R/mnt/current/boot-disk.txt" 2>/dev/null | paste -sd'|')" "and writes boot-disk.txt"
reset; ROOT_SRC=/dev/nvme0n1p2; run tier3-sync
check PT6c 1 "$(cat "$R/rc")" "tier3-sync with no single boot disk fails"
check PT6d 0 "$(cnt0 '^send' "$R/zfs.log")" "before the send"

reset; touch -d '-3 hours' "$R/recovery/current/.boot-disk.txt.999.tmp"; capture
check PT7 0 "$(ls -a "$R/recovery/current" | grep -c 'boot-disk.txt.*tmp')" "stale record temp removed (capture)"
reset; touch "$R/mnt/current/.boot-disk.txt.999.tmp"; run tier3-sync
check PT7b 0 "$(ls -a "$R/mnt/current" | grep -c 'boot-disk.txt.*tmp')" "stale record temp removed (tier3-sync)"

# ---------- M: the capture refuses when os-root is not mounted ----------
lines() { cat "$1" 2>/dev/null | grep -c .; }
for m in unmounted elsewhere; do
  reset; ROOT_MNT=$m; capture
  check "M-$m" "1 1 0 0 1" \
    "$(cat "$R/rc") $(grep -c 'os-root is not mounted at' "$R/out") $(lines "$R/rsync.log") $(cnt0 '^snapshot' "$R/zfs.log") $(lines "$R/events.log")" \
    "$m: refused (exit 1, the line), no rsync, no snapshot, one (generic) event"
done
reset; capture
check M-mounted "0 2" "$(cat "$R/rc") $(lines "$R/rsync.log")" "mounted: capture runs both rsync legs"

# ---------- K: the capture refuses a pub that does not match the key ----------
reset; cp "$R/other.pub" "$R/tier1.pub"; capture
# (The fixture has no authorized_keys, so the run past the rsync also logs
# that sev-1 event, as C3 shows; the refusal adds none of its own.)
check K1 "1 1 2 1 0 1 0" \
  "$(cat "$R/rc") $(grep -c 'age-tier1.pub does not match age-tier1.key' "$R/out") $(lines "$R/rsync.log") $(cnt0 '^snapshot' "$R/zfs.log") $(cnt0 '^send' "$R/zfs.log") $(cnt0 'scheduled run failed' "$R/events.log") $(cnt0 'age-tier1' "$R/events.log")" \
  "mismatched pub: refused after rsync and snapshot, no send, the generic event only"
cp "$R/good.pub" "$R/tier1.pub"
reset; mv "$R/tier1.key" "$R/tier1.key.away"; capture
check K2 "1 1 1 0" \
  "$(cat "$R/rc") $(grep -c 'cannot read age-tier1.key' "$R/out") $(cnt0 '^snapshot' "$R/zfs.log") $(cnt0 '^send' "$R/zfs.log")" \
  "missing key: refused after the snapshot, no send"
mv "$R/tier1.key.away" "$R/tier1.key"
reset; capture
check K3 "0 1" "$(cat "$R/rc") $(cnt0 '^send' "$R/zfs.log")" "matching pair: the artifact is written"

# ---------- F: run --force reports what the run did ----------
flag() { [ -f "$R/state/.force" ] && echo flag || echo noflag; }
has() { grep -cF -- "$1" "$R/out"; }
reset; run run --force
check F1 "0 1 1 noflag" "$(cat "$R/rc") $(has 'RUN-LINE') $(has 'run finished OK') $(flag)" "OK: journal lines, finished OK, exit 0"
check F1b "1 1" "$(grep -c '_SYSTEMD_INVOCATION_ID=id1' "$R/journalctl.log") $(grep -c ' + INVOCATION_ID=id1' "$R/journalctl.log")" \
  "journal asked for the run's own and systemd's lines of the new invocation"
reset; SC_RC=1 SC_RESULT=exit-code SC_STATUS=1; run run --force
check F2 "1 1 0" "$(cat "$R/rc") $(has 'run FAILED (exit 1)') $(has 'nothing started')" "failed: FAILED (exit 1), never 'nothing started'"
reset; SC_RC=1 SC_RESULT=exit-code SC_STATUS=1 SC_FLAG=keep; run run --force
check F3 "1 1 0 noflag" "$(cat "$R/rc") $(has 'run FAILED') $(has 'not run') $(flag)" "failed, flag left: FAILED, not 'not run', flag removed"
# A refused start, and a start that joined a run already past its flag
# check, never consume the flag (SC_FLAG=keep): only run --force removes it.
reset; SC_ID1=id0 SC_RC=1 SC_FLAG=keep; run run --force
check F4 "1 1 1 noflag 0" "$(cat "$R/rc") $(has 'could not start nas-backup.service') $(has 'systemctl status nas-backup.service') $(flag) $(lines "$R/journalctl.log")" "refused: could not start, points at systemctl status, flag removed, no journal read"
for rc in 0 1; do
  reset; SC_STATE=activating SC_ID1=id0 SC_RC=$rc SC_FLAG=keep; run run --force
  check "F5-$rc" "1 1 0 noflag" "$(cat "$R/rc") $(has 'already in progress') $(has 'could not start') $(flag)" \
    "joined a run in progress (start exit $rc): own line, flag removed"
done
reset; SC_FLAG=keep; run run --force
check F6 "1 1 flag" "$(cat "$R/rc") $(has 'force request not run') $(flag)" "declined: not run, flag left, exit 1"
reset; SC_ID0=""; run run --force
check F7 "0 1" "$(cat "$R/rc") $(has 'run finished OK')" "first run since boot (no ID before): finished OK"
reset; SC_RC=1 SC_RESULT=timeout SC_STATUS=0; run run --force
check F8 "1 1 0" "$(cat "$R/rc") $(has 'run FAILED (timeout)') $(has 'exit 0')" "timeout: FAILED (timeout), never 'exit 0'"

# ---------- S: weekly staleness (now: Fri 2026-12-18 03:31) ----------
SL0=$("$REAL_DATE" -d '2026-12-18 03:00:00' +%s)
SL1=$("$REAL_DATE" -d '2026-12-11 03:00:00' +%s)
SL2=$("$REAL_DATE" -d '2026-12-04 03:00:00' +%s)
stale() {  # stale <closed> <disposition> <suspend> <capture-ts>
  printf 'version=1\nanchor_closed_ts=%s\nanchor_disposition=%s\nsuspend_until_ts=%s\n' \
    "$1" "$2" "$3" > "$R/state/state"
  SNAP_TS=$4
  touch -d "@$4" "$R/recovery/current/os-current.zfssend.age"
  [ -n "$SAN_TS" ] || SAN_TS=$((FAKE_NOW - 60))
  export SNAP_TS SAN_TS
  run snapshot-hook
}
# A real capture's snapshot lands after the rsync, minutes past 03:30
# (03:35 here); the hook that finds no new capture runs at 03:31. Last
# week's snapshot is therefore a few minutes SHORT of 7 days old -- the
# case a floored day count reads as 0 weeks.
CAP=2100
reset; stale "$SL0" satisfied 0 $((FAKE_NOW - 20))
check S1 none "$(evs backup-stale)" "healthy week: silent"
reset; stale "$SL1" satisfied 0 $((SL1 + CAP))
check S2 1 "$(evs backup-stale)" "first dead week: sev 1"
reset; stale "$SL1" skipped 0 $((SL2 + CAP))
check S3 1 "$(evs backup-stale)" "skip excuses one of two missed weeks: sev 1"
reset; stale "$SL0" skipped 0 $((SL1 + CAP))
check S4 none "$(evs backup-stale)" "skipped this week only: silent"
reset; SAN_TS=$((SL2 + 1860)); stale "$SL0" skipped 0 $((SL1 + CAP))
check S5 2 "$(evs snapshot-stale)" "skip does not silence the sanoid check"
reset; stale "$SL1" satisfied $((FAKE_NOW + 3600)) $((SL1 + CAP))
check S6 none "$(evs backup-stale)" "active suspend: silent"
reset; SAN_TS=$((SL2 + 1860)); stale "$SL1" satisfied $((FAKE_NOW + 3600)) $((SL1 + CAP))
check S8 2 "$(evs snapshot-stale)" "suspend does not silence the sanoid check"
reset; stale "$SL0" satisfied 0 "$("$REAL_DATE" -d '2026-12-16 10:00:00' +%s)"
check S7 none "$(evs backup-stale)" "early-window capture covers this slot: silent"

# ---------- H: the snapshot hook's clock guard ----------
reset; CLOCK=no run snapshot-hook
check H1 0 "$(cat "$R/sanoid.log" 2>/dev/null | wc -l)" "unsynced clock: sanoid not run"
check H1b 0 "$(cat "$R/rc")" "and the hook exits 0"
reset; run snapshot-hook
check H2 1 "$(grep -c -- '--cron' "$R/sanoid.log")" "synced clock: sanoid --cron once"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
