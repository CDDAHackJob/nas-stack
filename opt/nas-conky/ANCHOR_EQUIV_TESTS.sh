#!/bin/bash
# ANCHOR_EQUIV_TESTS.sh -- nas-maint's memoized date helpers against the
# printing helpers they replaced, and the cost of `status`.
#
#   A1  for every day of 2026-2028 at 02:59, 03:00 and 03:01 local (both
#       DST changes of each year included), the candidate anchor, the
#       next anchor after it, next_due (anchor open, anchor closed, and
#       for short closed one Sunday early) for short, scrub and long, and
#       the next 03:00 window, all equal REF's. The new forms run in ONE
#       shell per chunk, so their memo is shared across every instant.
#   A2  control: a copy with the n-th Sunday off by one day fails A1.
#   C1  `status` against a seeded state runs under 60 external commands
#       (counted by logging shims on PATH).
#   C2  control: REF's `status` counts 60 or more, so C1's count fires.
#
# REF (default: the repo's 87ff7e8, the last commit with the printing
# helpers) is read with `git show`. SCRIPT=<path> tests another copy.
# Takes a few minutes: the reference helpers fork `date` dozens of times
# per instant, so the days run in parallel chunks.
set -u
export TZ=America/Los_Angeles
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-maint}
REF=${REF:-87ff7e8}
R=$(mktemp -d) || exit 1
case "$R" in /tmp/?*) ;; *) echo "refusing to run: scratch dir '$R' is not under /tmp"; exit 1 ;; esac
PASS=0; FAIL=0
trap 'rm -rf "${R:?}"' EXIT
mkdir -p "$R/bin" "$R/maint" "$R/conky" "$R/run" "$R/out"

cut_lib() {   # cut_lib <script> <lib>: everything above the dispatch line
	n=$(/usr/bin/grep -n '^cmd="\${1:-}"$' "$1" | tail -1 | cut -d: -f1)
	[ -n "$n" ] || { echo "dispatch line not found in $1"; exit 2; }
	head -n $((n - 1)) "$1" > "$2"
}
git -C "$TOP" show "$REF:usr/local/bin/nas-maint" > "$R/ref.sh" || exit 2
cut_lib "$SCRIPT" "$R/new.lib"
cut_lib "$R/ref.sh" "$R/ref.lib"
cp "$R/new.lib" "$R/bad.lib"
sed -i 's/DH_DAY=\$((DH_ns_first + (\$3 - 1) \* 7))/DH_DAY=$((DH_ns_first + ($3 - 1) * 7 + 1))/' "$R/bad.lib"
cmp -s "$R/new.lib" "$R/bad.lib" && { echo "control plant did not apply"; exit 2; }

printf '#!/bin/sh\nexit 1\n' > "$R/bin/zpool"
printf '#!/bin/sh\nexit 0\n' > "$R/bin/logger"
printf '#!/bin/sh\necho yes\n' > "$R/bin/timedatectl"
chmod +x "$R/bin/"*
export PATH="$R/bin:$PATH" NAS_ZPOOL=$R/bin/zpool NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file \
  NAS_MAINT_STATE_DIR=$R/maint NAS_STATE_DIR=$R/conky NAS_RUN_DIR=$R/run \
  NAS_SMART_DRIVES="/dev/fake/a /dev/fake/b"
for v in NAS_ZPOOL NAS_TIMEDATECTL NAS_MAINT_STATE_DIR NAS_STATE_DIR NAS_RUN_DIR; do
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

# Instants: one line per epoch, every day from 2026-01-01 to 2028-12-31.
d0=$(/bin/date -d "2026-01-01 12:00" +%s)
day=0
: > "$R/instants"
while :; do
	ds=$(/bin/date -d "@$((d0 + day * 86400))" +%Y-%m-%d)
	case "$ds" in 2029-*) break ;; esac
	# 02:59 does not exist on a spring-forward day: date refuses it.
	for t in 02:59 03:00 03:01; do /bin/date -d "$ds $t" +%s 2>/dev/null; done >> "$R/instants"
	day=$((day + 1))
done
split -n l/12 -d "$R/instants" "$R/chunk."

# One line per instant. REF uses its printing helpers (each in $(...),
# as its callers did); the new code uses the *_v forms its callers use.
REF_BODY='
nd() { eval "$1_ANCHOR_TS=$3"; next_due_for "$2" "$4"; }
while read -r now; do
	line="$now $(next_window_epoch "$now")"
	for t in short scrub long; do
		T=$(echo "$t" | tr a-z A-Z)
		c=$(candidate_anchor_for "$t" "$now")
		x=$(next_anchor_after "$t" "$c")
		line="$line $t $c $x $(nd "$T" "$t" -1 "$now") $(nd "$T" "$t" "$c" "$now")"
		[ "$t" = short ] && line="$line $(nd "$T" "$t" "$x" "$now")"
	done
	echo "$line"
done'
NEW_BODY='
nd() { eval "$1_ANCHOR_TS=$3"; next_due_v "$2" "$4"; }
while read -r now; do
	next_window_v "$now"; line="$now $DH_R"
	for t in short scrub long; do
		case $t in short) T=SHORT ;; scrub) T=SCRUB ;; long) T=LONG ;; esac
		candidate_v "$t" "$now"; c=$DH_R
		next_after_v "$t" "$c"; x=$DH_R
		nd "$T" "$t" -1 "$now"; n1=$DH_R
		nd "$T" "$t" "$c" "$now"; n2=$DH_R
		line="$line $t $c $x $n1 $n2"
		if [ "$t" = short ]; then nd "$T" "$t" "$x" "$now"; line="$line $DH_R"; fi
	done
	echo "$line"
done'

run_set() {   # run_set <lib> <body> <tag>: every chunk in parallel
	for c in "$R"/chunk.*; do
		LIB=$1 sh -c '. "$LIB"; '"$2" < "$c" > "$R/out/$3.${c##*.}" 2>>"$R/err" &
	done
	wait
	cat "$R"/out/"$3".* > "$R/$3.all"
}
run_set "$R/ref.lib" "$REF_BODY" ref
run_set "$R/new.lib" "$NEW_BODY" new
run_set "$R/bad.lib" "$NEW_BODY" bad

lines=$(wc -l < "$R/instants")
check A0 "$lines" "$(wc -l < "$R/ref.all")" "reference answered every instant ($lines)"
check A0b 0 "$(awk 'NF != 18' "$R/ref.all" | wc -l)" "every reference line has all 18 fields"
check A1 0 "$(diff "$R/ref.all" "$R/new.all" | /usr/bin/grep -c '^[<>]')" \
	"new helpers equal the reference at every instant (no line missing or changed)"
check A1b "$lines" "$(wc -l < "$R/new.all")" "new helpers answered every instant"
check A1c 0 "$(LIB=$R/new.lib sh -c '. "$LIB"; '"$NEW_BODY" < "$R/chunk.00" 2>&1 >/dev/null | wc -l)" \
	"new helpers write nothing to stderr"
bad=$(diff "$R/ref.all" "$R/bad.all" | /usr/bin/grep -c '^[<>]')
check A2 yes "$([ "$bad" -gt 0 ] && echo yes || echo "no ($bad)")" \
	"control: off-by-one n-th Sunday differs ($bad lines)"

# C1/C2: count external commands of `status` with logging shims.
mkdir -p "$R/count"
for n in date grep awk sed tr tail head cut timeout cat smartctl lsblk sort wc; do
	for d in /usr/bin /usr/sbin; do
		[ -x "$d/$n" ] || continue
		printf '#!/bin/sh\necho %s >> "%s"\nexec %s "$@"\n' "$n" "$R/count.log" "$d/$n" > "$R/count/$n"
		chmod +x "$R/count/$n"
		break
	done
done
seed() {
	rm -f "$R/maint/state"
	LIB=$R/new.lib sh -c '
		. "$LIB"; now=$(now_epoch); load_state_fresh
		ensure_bootstrapped >/dev/null 2>&1' 2>>"$R/err"
	[ -s "$R/maint/state" ] || { echo "seed wrote no state"; exit 2; }
}
count() {   # count <script> <tag>: external commands of one `status`
	seed
	: > "$R/count.log"
	PATH="$R/count:$PATH" sh "$1" status > "$R/status.$2" 2>>"$R/err"
	wc -l < "$R/count.log"
}
nnew=$(count "$SCRIPT" new)
nref=$(count "$R/ref.sh" ref)
check C0 yes "$(/usr/bin/grep -q '^owed now:' "$R/status.new" && echo yes || echo no)" \
	"the new status ran to its owed lines"
check C0b 0 "$(diff "$R/status.ref" "$R/status.new" | /usr/bin/grep -c '^[<>]')" \
	"the new status prints what the reference prints"
check C1 yes "$([ "$nnew" -lt 60 ] && echo yes || echo "no ($nnew)")" \
	"status runs under 60 external commands ($nnew)"
check C2 yes "$([ "$nref" -ge 60 ] && echo yes || echo "no ($nref)")" \
	"control: the reference status counts 60 or more ($nref)"

echo "ANCHOR_EQUIV_TESTS: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
