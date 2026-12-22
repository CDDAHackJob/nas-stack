#!/bin/bash
# FEED_SMART_TESTS.sh -- nas-feed-smart's temperature column, its drive
# count file, and the non-rotational exclusion it shares with nas-maint.
#
#   S1  an awake drive with no temperature attribute: column 6 is `?`
#   S2  an awake drive with Temperature_Celsius: the number (guard)
#   S3  a parked drive (STANDBY): `-` (guard)
#   S4  a drivecount file with a baseline but no last_reported, and a
#       changed count: the "drive count changed" event is logged
#   S5  list_drives over a fake by-id dir and /sys/block: rotational 0
#       skipped, 1 kept, unreadable kept; nas-maint's list_drives the same
#
# Runs the whole feeder with NAS_STATE_DIR, NAS_SMARTCTL (a fake answering
# per drive from $R/smart/<name>), NAS_TIMESYNC_FILE present (clock
# trusted), NAS_BYID_DIR and NAS_SYS_BLOCK. Nothing live is read.
#
# SCRIPT=<feeder> MAINT=<nas-maint> test other copies. Control: HEAD fails
# S1, S4 and the rotational-0 checks of S5.
set -u
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-feed-smart}
MAINT=${MAINT:-$TOP/usr/local/bin/nas-maint}
R=$(mktemp -d) || exit 1
case "$R" in /tmp/?*) ;; *) echo "refusing to run: scratch dir '$R' is not under /tmp"; exit 1 ;; esac
PASS=0; FAIL=0
trap 'rm -rf "${R:?}"' EXIT
mkdir -p "$R/bin" "$R/smart" "$R/byid" "$R/dev" "$R/sys"
: > "$R/synchronized"
cat > "$R/bin/smartctl" <<'EOF'
#!/bin/sh
for a in "$@"; do d=$a; done
f="$SMART_DIR/${d##*/}"
[ -f "$f" ] || exit 2
cat "$f"
case $(head -1 "$f") in *STANDBY*) exit 2 ;; esac
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$R/bin/logger"
chmod +x "$R/bin/"*
export PATH="$R/bin:$PATH" SMART_DIR=$R/smart NAS_SMARTCTL=$R/bin/smartctl \
  NAS_TIMESYNC_FILE=$R/synchronized NAS_BYID_DIR=$R/byid NAS_SYS_BLOCK=$R/sys
for v in SMART_DIR NAS_SMARTCTL NAS_TIMESYNC_FILE NAS_BYID_DIR NAS_SYS_BLOCK; do
	eval "val=\${$v:-}"
	case "$val" in "$R"/*) ;; *) echo "refusing to run: $v=$val is not inside $R"; exit 1 ;; esac
done

check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
awake() {   # awake <name> [temp]: a PASSED drive, Temperature_Celsius if given
	{
		echo "=== START OF READ SMART DATA SECTION ==="
		echo "SMART overall-health self-assessment test result: PASSED"
		echo "ID# ATTRIBUTE_NAME          FLAG     VALUE WORST THRESH TYPE      UPDATED  WHEN_FAILED RAW_VALUE"
		echo "  5 Reallocated_Sector_Ct   0x0033   100   100   010    Pre-fail  Always       -       0"
		[ -n "${2:-}" ] && echo "194 Temperature_Celsius     0x0022   038   045   000    Old_age   Always       -       $2 (Min/Max 20/45)"
	} > "$R/smart/$1"
}
parked() { printf 'Device is in STANDBY mode, exit(2)\n' > "$R/smart/$1"; }
fresh() { rm -rf "$R/state"; mkdir -p "$R/state/heartbeats" "$R/state/active"; }
feed() { NAS_STATE_DIR=$R/state sh "$SCRIPT" > /dev/null 2>&1; }
col6() { awk -F'\t' -v e="$1" '$1 == e { print $6 }' "$R/state/feed-smart.state"; }

# S1-S3: column 6
fresh; awake a; awake b 38; parked c
NAS_SMART_DRIVES="/dev/fake/a /dev/fake/b /dev/fake/c" feed
check S1 "?" "$(col6 a)" "awake, no temperature attribute: ?"
check S2 38 "$(col6 b)" "awake with a temperature: the number"
check S3 - "$(col6 c)" "parked: -"

# S4: baseline without last_reported, then a changed count
fresh; awake a 30; awake b 31
printf 'baseline=3\n' > "$R/state/feed-smart.drivecount"
NAS_SMART_DRIVES="/dev/fake/a /dev/fake/b" feed
check S4 1 "$(grep -c 'drive count changed: expected 3, found 2' "$R/state/health-events.log" 2>/dev/null)" \
  "no last_reported: the changed count is logged"
check S4b "last_reported=2" "$(grep '^last_reported=' "$R/state/feed-smart.drivecount")" \
  "and recorded, so it is not logged again"

# S5: rotational flags (unset NAS_SMART_DRIVES: the real glob over $R/byid)
mk() {   # mk <id> <dev> <rotational or "none">
	: > "$R/dev/$2"; ln -sfn "$R/dev/$2" "$R/byid/ata-$1"
	if [ "$3" != none ]; then mkdir -p "$R/sys/$2/queue"; echo "$3" > "$R/sys/$2/queue/rotational"; fi
}
mk HDD1 sdq 1; mk SSD1 sdr 0; mk ODD1 sds none; ln -sfn "$R/dev/sdq" "$R/byid/ata-HDD1-part1"
fresh; awake ata-HDD1 30; awake ata-SSD1 30; awake ata-ODD1 30
unset NAS_SMART_DRIVES
feed
ents=$(cut -f1 "$R/state/feed-smart.state" | sort | tr '\n' ' ')
check S5 "ata-HDD1 ata-ODD1 " "$ents" "feeder: SSD skipped, HDD and unreadable-flag kept, partitions skipped"
mlist=$(LIB=$MAINT sh -c 'n=$(grep -n "^cmd=\"\${1:-}\"$" "$LIB" | tail -1 | cut -d: -f1)
	head -n $((n - 1)) "$LIB" > "$0.lib"; . "$0.lib"; list_drives' "$R/m" 2>&1 | sed 's#.*/##' | sort | tr '\n' ' ')
check S5b "ata-HDD1 ata-ODD1 " "$mlist" "nas-maint list_drives: the same set, no stderr"

echo "FEED_SMART_TESTS: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
