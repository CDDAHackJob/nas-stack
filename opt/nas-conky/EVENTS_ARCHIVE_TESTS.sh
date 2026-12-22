#!/bin/bash
# nas-maint -- BUG-074 archive-step fixture suite.
#
# Drives the REAL script's service entry point (scheduled-run) with every
# state path redirected to a scratch dir. Shims: timedatectl says "yes",
# systemd-notify and logger record to files, zpool exits 1 so the run stops
# at the resilver gate's "status unavailable" decline -- after step 0.1b,
# the archive step, and before anything touches a pool. Never touches vault
# or /var/lib/nas-*.
#
# Parity cases compare the archive step's keep/archive split against
# poll.lua's OWN parse_ts and ts_gt, extracted from the live poll.lua and run
# under lua5.1: every line poll.lua counts must stay in the live log, every
# line it does not count must leave it.
#
# SCRIPT=<path> runs the suite against another copy. The pre-fix nas-maint
# is the control: it has no archive step, and 20 checks across A3, A4 and
# A6-A13 fail against it. Mutants caught: seconds-only compare (A3), no
# 1e12 bound (A4), no lock in the step (A13).
set -u
# Repo-relative defaults: the tree mirrors the install paths, so these find
# the checkout's files, or the installed ones.
TOP=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=${SCRIPT:-$TOP/usr/local/bin/nas-maint}
POLL=${POLL:-$TOP/opt/nas-conky/poll.lua}
R=$(mktemp -d)
PASS=0; FAIL=0
trap 'rm -rf "$R"' EXIT

mkdir -p "$R/bin" "$R/maint" "$R/conky/heartbeats" "$R/run"
printf '#!/bin/sh\necho yes\n' > "$R/bin/timedatectl"
printf '#!/bin/sh\nexit 0\n' > "$R/bin/systemd-notify"
printf '#!/bin/sh\nfor a; do m=$a; done; echo "$m" >> "$JOURNAL_LOG"\n' > "$R/bin/logger"
printf '#!/bin/sh\nexit 1\n' > "$R/bin/zpool"
chmod +x "$R/bin/"*

export PATH="$R/bin:$PATH" \
  NAS_TIMEDATECTL=$R/bin/timedatectl NAS_TIMESYNC_FILE=$R/no-timesync-file NAS_SYSTEMD_NOTIFY=$R/bin/systemd-notify \
  NAS_ZPOOL=$R/bin/zpool NAS_MAINT_STATE_DIR=$R/maint NAS_STATE_DIR=$R/conky \
  NAS_RUN_DIR=$R/run JOURNAL_LOG=$R/journal

C=$R/conky
LOG=$C/health-events.log
ARC=$C/health-events.archive
ACK=$C/events-ack

# poll.lua's own parse_ts + ts_gt, extracted verbatim, driving a counter
# that mirrors sample_events(): newline-terminated lines only, field 1
# parsed, counted when ts_gt(line, ack); severity tonumber/floor/clamp, nil
# -> 3. Prints "<count> <max_sev>" and, with a 3rd arg, the counted lines.
{
  sed -n '/^local function parse_ts/,/^end/p' "$POLL"
  sed -n '/^local function ts_gt/,/^end/p' "$POLL"
  cat <<'EOF'
local function slurp(p) local f = io.open(p, 'r'); if not f then return nil end; local s = f:read('*a'); f:close(); return s end
local ackline = (slurp(arg[1]) or ''):match('^([^\n]*)')
local ack = parse_ts(ackline) or { sec = 0, nsec = 0 }
local chunk = slurp(arg[2]) or ''
local count, max_sev, out = 0, 0, {}
for line in chunk:gmatch('([^\n]*)\n') do
  local fields = {}
  for field in (line .. '\t'):gmatch('([^\t]*)\t') do
    fields[#fields + 1] = field
    if #fields >= 2 then break end
  end
  local lts = parse_ts(fields[1])
  if lts and ts_gt(lts, ack) then
    count = count + 1
    local sev = tonumber(fields[2])
    if not sev then sev = 3 else sev = math.floor(sev); if sev < 1 then sev = 1 end; if sev > 3 then sev = 3 end end
    if sev > max_sev then max_sev = sev end
    out[#out + 1] = line
  end
end
if arg[3] then for _, l in ipairs(out) do print(l) end else print(count .. ' ' .. max_sev) end
EOF
} > "$R/pollcount.lua"
pollcount() { lua5.1 "$R/pollcount.lua" "$ACK" "$1" ${2:+lines}; }

check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
  else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s\n        expected: %s\n        actual:   %s\n' "$1" "$4" "$2" "$3"; fi
}
reset() {
  rm -rf "$C"/* "$R/maint/"* "$R/maint/".??* "$R/journal" "$R/run/"*
  mkdir -p "$C/heartbeats"
  unset NAS_EVENTS_KEEP_CAP
}
run() { sh "$SCRIPT" scheduled-run > "$R/out" 2>&1; echo $?; }
jgrep() { cat "$R/journal" 2>/dev/null | grep -c -- "$1"; }
inode() { stat -c %i "$1" 2>/dev/null || echo none; }
lines() { [ -f "$1" ] && grep -c '' "$1" || echo 0; }
ev() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"; }   # ts sev src msg

# ---------- A1: no live log -> nothing happens ----------
reset
check A1 0 "$(run)" "exits 0"
check A1b no "$([ -e "$ARC" ] && echo yes || echo no)" "no archive file created"
check A1c 0 "$(jgrep 'archive:')" "nothing journalled"

# ---------- A2: every line unacked -> live log not rewritten ----------
reset
echo 1700000000.000000000 > "$ACK"
{ ev 1700000001.5 2 smart one; ev 1700000002.5 3 zpool two; } > "$LOG"
before=$(inode "$LOG"); sum=$(md5sum < "$LOG")
run > /dev/null
check A2 "$before" "$(inode "$LOG")" "same inode: not rewritten"
check A2b "$sum" "$(md5sum < "$LOG")" "content unchanged"
check A2c no "$([ -e "$ARC" ] && echo yes || echo no)" "no archive file"

# ---------- A3: mixed -> acked lines move, unacked stay, boundary exact ----------
reset
echo 1700000005.500000000 > "$ACK"
{ ev 1700000001.000000000 2 smart old-acked
  ev 1700000005.500000000 2 smart equal-to-ack
  ev 1700000005.500000001 1 smart one-nsec-after
  ev 1700000005.4999999999 2 smart frac-cut-to-9-below
  ev 1700000005.5 2 smart short-frac-equal
  ev 1700000005.6 3 zpool short-frac-after
  ev 1700000009 1 maint integer-only-after; } > "$LOG"
cp "$LOG" "$R/a3.orig"
want=$(pollcount "$R/a3.orig" lines)
run > /dev/null
check A3 "$want" "$(cat "$LOG")" "live log == exactly the lines poll.lua counts"
check A3b 4 "$(lines "$ARC")" "four lines at or below the mark archived (a 10-digit fraction cuts to 9)"
check A3c 7 "$(cat "$LOG" "$ARC" | sort -u | grep -c '')" "no line lost or duplicated"
check A3d 1 "$(jgrep 'archived 4 acknowledged, condensed 0 unacknowledged, kept 3')" "journalled"

# ---------- A4: parity on odd timestamps against poll.lua ----------
reset
echo ' 1700000005.5' > "$ACK"
{ printf '   1700000006.1\t2\ts\tleading-spaces\n'
  printf '1700000006.\t2\ts\tdot-no-frac\n'
  printf '0001700000006.2\t2\ts\tleading-zeros\n'
  printf '1000000000000\t2\ts\texactly-1e12\n'
  printf '1000000000001\t2\ts\tover-1e12\n'
  printf '99999999999999999999999\t2\ts\thuge\n'
  printf 'abc\t2\ts\tgarbage-ts\n'
  printf '\n'
  printf '\t2\ts\tempty-ts\n'
  printf '1700000006.3x\t2\ts\ttrailing-junk\n'
  printf '1700000006.4\n'
  printf '1700000006.5\tzz\ts\tbad-sev\n'
  printf '1700000005\t2\ts\tinteger-below\n'
  printf '1700000005.49999999999999\t2\ts\tlong-frac-below\n'; } > "$LOG"
cp "$LOG" "$R/a4.orig"
want=$(pollcount "$R/a4.orig" lines)
run > /dev/null
check A4 "$want" "$(cat "$LOG")" "live log == exactly the lines poll.lua counts"
check A4b "$(sort "$R/a4.orig")" "$(cat "$LOG" "$ARC" | sort)" "every line kept or archived, none lost"
check A4c "$(pollcount "$R/a4.orig")" "$(pollcount "$LOG")" "poll.lua count and colour unchanged"

# ---------- A5: missing or garbage watermark -> nothing parseable archived ----------
reset
{ ev 1700000001.5 2 smart a; ev 1700000002.5 2 smart b; } > "$LOG"
before=$(inode "$LOG")
run > /dev/null
check A5 "$before" "$(inode "$LOG")" "no events-ack: live log untouched"
echo garbage > "$ACK"
run > /dev/null
check A5b "$before" "$(inode "$LOG")" "garbage events-ack: live log untouched"

# ---------- A6: torn final line kept verbatim, no newline added ----------
reset
echo 1700000005 > "$ACK"
{ ev 1700000001 2 smart acked; ev 1700000006 2 smart kept; printf '1700000007.1\t3\tsm'; } > "$LOG"
run > /dev/null
check A6 "$(printf '1700000006\t2\tsmart\tkept\n1700000007.1\t3\tsm' | md5sum)" "$(md5sum < "$LOG")" "fragment kept at the end, byte for byte"
check A6b 1 "$(lines "$ARC")" "acked line archived"

# ---------- A7: keep cap condenses the oldest unacked lines ----------
reset
echo 1700000000 > "$ACK"
export NAS_EVENTS_KEEP_CAP=4096
i=1; : > "$LOG"
while [ $i -le 100 ]; do
  sev=1; [ $i -eq 7 ] && sev=3
  ev "17000001$(printf %02d $((i % 100))).$(printf %09d $i)" $sev smart \
    "unacked event number $(printf %03d $i) padded to make the line about one hundred bytes long" >> "$LOG"
  i=$((i + 1))
done
cp "$LOG" "$R/a7.orig"
run > /dev/null
size=$(stat -c %s "$LOG")
check A7 yes "$([ "$size" -le 4096 ] && echo yes || echo no)" "live log within the cap ($size bytes)"
head1=$(head -n 1 "$LOG")
ncond=$(printf '%s' "$head1" | cut -f4 | cut -d' ' -f1)
case "$ncond" in ''|*[!0-9]*) ncond=0 ;; esac   # no summary (control run)
check A7b events "$(printf '%s' "$head1" | cut -f3)" "first line is the summary"
check A7c 100 "$((ncond + $(lines "$LOG") - 1))" "summary count + kept lines = 100"
check A7d 3 "$(printf '%s' "$head1" | cut -f2)" "summary carries the sev-3 it swallowed"
newest=$(head -n "$ncond" "$R/a7.orig" | cut -f1 | sort -t. -k1,1n -k2,2n | tail -n 1)
check A7e "$newest" "$(printf '%s' "$head1" | cut -f1)" "summary ts = newest condensed ts"
check A7f "$(head -n "$ncond" "$R/a7.orig")" "$(cat "$ARC")" "condensed originals are in the archive"
check A7g "3" "$(pollcount "$LOG" | cut -d' ' -f2)" "panel colour unchanged (red)"

# ---------- A8: condensing again carries the count forward ----------
export NAS_EVENTS_KEEP_CAP=2048
run > /dev/null
head1=$(head -n 1 "$LOG")
ncond2=$(printf '%s' "$head1" | cut -f4 | cut -d' ' -f1)
case "$ncond2" in ''|*[!0-9]*) ncond2=0 ;; esac
check A8 100 "$((ncond2 + $(lines "$LOG") - 1))" "second summary still accounts for all 100"
check A8b 1 "$(grep -c 'events	' "$LOG")" "exactly one summary line"
check A8c "$(sort "$R/a7.orig")" "$(cat "$ARC" "$LOG" | grep -v '	events	' | sort)" "archive + live hold every original exactly once"

# ---------- A9: an ack clears the summary like any line ----------
unset NAS_EVENTS_KEEP_CAP
cut -f1 "$R/a7.orig" | sort -t. -k1,1n -k2,2n | tail -n 1 > "$ACK"
run > /dev/null
check A9 0 "$(stat -c %s "$LOG")" "acked to the newest event: live log empty"
check A9b "0 0" "$(pollcount "$LOG")" "panel counts nothing"

# ---------- A10: archive unwritable -> live log untouched ----------
reset
echo 1700000005 > "$ACK"
{ ev 1700000001 2 smart acked; ev 1700000006 2 smart kept; } > "$LOG"
mkdir "$ARC"
sum=$(md5sum < "$LOG")
check A10 0 "$(run)" "run still exits 0"
check A10b "$sum" "$(md5sum < "$LOG")" "live log untouched"
check A10c 1 "$(jgrep 'live log untouched')" "failure journalled"
check A10d 0 "$(ls -a "$C" | grep -c '\.tmp$')" "no temp files left"

# ---------- A11: rewrite keeps the live log's mode ----------
reset
echo 1700000005 > "$ACK"
{ ev 1700000001 2 smart acked; ev 1700000006 2 smart kept; } > "$LOG"
chmod 640 "$LOG"
run > /dev/null
check A11 640 "$(stat -c %a "$LOG")" "mode preserved"
check A11b 1 "$(lines "$LOG")" "and the rewrite happened"

# ---------- A12: `log` reads the archive and its generations, once each ----------
reset
echo 1700000005 > "$ACK"
ev 1700000001 2 smart in-archive-gen > "$C/health-events.archive.1"
{ ev 1700000002 2 smart in-archive; ev 1700000006 2 smart in-both; } > "$ARC"
ev 1700000006 2 smart in-both > "$LOG"
ev 1700000003 2 smart in-old-log-gen > "$C/health-events.log.1"
out=$(sh "$SCRIPT" log 2>&1)
check A12 1 "$(printf '%s\n' "$out" | grep -c in-archive-gen)" "archive generation read"
check A12b 1 "$(printf '%s\n' "$out" | grep -c 'in-archive$')" "archive read"
check A12c 1 "$(printf '%s\n' "$out" | grep -c in-old-log-gen)" "old live-log generation read"
check A12d 1 "$(printf '%s\n' "$out" | grep -c in-both)" "line in archive AND live log shown once"

# ---------- A13: lock held -> step waits; never rewrites under a writer ----------
reset
echo 1700000005 > "$ACK"
{ ev 1700000001 2 smart acked; ev 1700000006 2 smart kept; } > "$LOG"
flock "$LOG.lock" sleep 3 &
lk=$!
sleep 0.3
start=$(date +%s)
run > /dev/null
waited=$(( $(date +%s) - start ))
wait $lk
check A13 yes "$([ $waited -ge 2 ] && echo yes || echo no)" "waited for the lock (${waited}s)"
check A13b 1 "$(lines "$LOG")" "then archived"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
