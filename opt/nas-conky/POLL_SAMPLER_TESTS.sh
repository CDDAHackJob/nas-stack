#!/bin/sh
# POLL_SAMPLER_TESTS.sh -- headless suite for poll.lua's forked samplers:
# pool and dataset gauges on a failed read, the time limits on every
# popen, the CPU guest fields, the disk-I/O clock and the 10 s gates.
#
#   sh POLL_SAMPLER_TESTS.sh
#   POLL=/path/to/poll.lua sh POLL_SAMPLER_TESTS.sh
#
# poll.lua runs under lua5.1 with NAS_STATE_DIR and NAS_SITE in a scratch
# tree. Ticks are stepped inside ONE lua5.1 process (sampler state lives
# in the process): the driver wraps os.getenv, so NAS_POLL_NOW,
# NAS_POLL_UPTIME and friends change between conky_poll calls. Fake
# zpool / zfs / df / find live in a scratch bin dir prepended to PATH
# for this process only; each reads its output from a scratch file the
# driver rewrites between ticks. The fake find prints by-path and by-id
# links for all eight bays, so the REAL MAP_CMD fills the disk nodes
# (NAS_DISK_MAP would skip MAP_CMD). Lua 5.1 proves logic only; conky
# runs Lua 5.4, so console-check the candidate before installing.
# Never touches /var/lib/nas-conky, /run/nas-conky or the live panel.
here=$(cd "$(dirname "$0")" && pwd)
POLL=${POLL:-$here/poll.lua}
R=$(mktemp -d /tmp/poll-sampler.XXXXXX)
trap 'rm -rf "$R"' EXIT
mkdir -p "$R/bin" "$R/fake" "$R/state" "$R/site" "$R/sysblock"

# Fake binaries: print fake/<name>.out; sleep 30 when fake/<name>.sleep
# exists (the time-limit cases).
for b in zpool zfs df find; do
	cat > "$R/bin/$b" <<EOF
#!/bin/sh
[ -e "$R/fake/$b.sleep" ] && sleep 30
[ -e "$R/fake/$b.out" ] && cat "$R/fake/$b.out"
exit 0
EOF
	chmod +x "$R/bin/$b"
done

n=1
: > "$R/fake/find.out"
for phy in 3 2 1 0 7 6 5 4; do
	printf '/dev/disk/by-path\tpci-0000:01:00.0-sas-phy%s-lun-0\t../../sdzz%s\n' \
		"$phy" "$n" >> "$R/fake/find.out"
	printf '/dev/disk/by-id\tata-FAKE_%s\t../../sdzz%s\n' "$n" "$n" >> "$R/fake/find.out"
	mkdir -p "$R/sysblock/sdzz$n"
	echo "0 0 0 0 0 0 0 0 0 0 0" > "$R/sysblock/sdzz$n/stat"
	n=$((n + 1))
done

stat_line() {  # stat_line <user> <idle> <guest> -> /proc/stat for 20 cpus
	i=0
	echo "cpu  0 0 0 0 0 0 0 0 0 0"
	while [ $i -lt 20 ]; do
		echo "cpu$i $1 0 0 $2 0 0 0 0 $3 0"
		i=$((i + 1))
	done
}
stat_line 100 900 0 > "$R/fake/stat1"
stat_line 200 1800 100 > "$R/fake/stat2"
echo "cat=trusted cidr=192.0.2.0/24" > "$R/site/conn-whitelist.conf"

PATH="$R/bin:$PATH" R="$R" POLL="$POLL" lua5.1 - <<'LUA'
local R, POLL = os.getenv('R'), os.getenv('POLL')
local env = {
	NAS_STATE_DIR = R .. '/state', NAS_SITE = R .. '/site',
	NAS_SYS_BLOCK = R .. '/sysblock', NAS_PROC_STAT = R .. '/fake/stat1',
	NAS_POLL_UPTIME = R .. '/fake/uptime', NAS_POLL_NOW = '1000000',
}
local real_getenv = os.getenv
os.getenv = function(k)
	if env[k] ~= nil then return env[k] or nil end
	return real_getenv(k)
end
local opens = {}
local real_open = io.open
io.open = function(p, m)
	opens[p] = (opens[p] or 0) + 1
	return real_open(p, m)
end

local function put(name, text)
	local f = assert(real_open(R .. '/fake/' .. name, 'w'))
	f:write(text); f:close()
end
local function rm(name) os.remove(R .. '/fake/' .. name) end

local PASS, FAIL = 0, 0
local function check(id, ok, what, got)
	if ok then PASS = PASS + 1; print(string.format('  %-5s PASS  %s', id, what))
	else FAIL = FAIL + 1
		print(string.format('  %-5s FAIL  %s (got %s)', id, what, tostring(got)))
	end
end

local now = 1000000
local function tick(step)
	now = now + (step or 61)
	env.NAS_POLL_NOW = tostring(now)
	local t0 = real_getenv and os.time()
	local ok, err = pcall(conky_poll)
	if not ok then print('  conky_poll error: ' .. tostring(err)) end
	return ok, os.time() - t0
end

local DS_OUT = 'vault/public\t500\t400\t1000\t0\n' ..
               'vault/games\t100\t100\t0\t1000\n'
put('zpool.out', '30%\t5.4T\t18T\n')
put('zfs.out', DS_OUT)
put('df.out', '')
put('uptime', '100.00 50.00\n')
dofile(POLL)
local ok = tick(0)
check('T0', ok, 'first tick runs without error', ok)
check('T0b', conky_zpool_zone() >= 0 and conky_zpool('capacity') == '30%',
	'good zpool read: zone >= 0, capacity 30%', conky_zpool('capacity'))
local pub_pct, pub_alloc = conky_ds_pct('PUB'), conky_ds_alloc('PUB')
check('T0c', conky_ds_zone('PUB') >= 0 and pub_pct:match('^50%%'),
	'good zfs read: PUB 50%', pub_pct)

-- T1: zpool prints nothing -> grey, last values kept; then good again.
put('zpool.out', '')
tick()
check('T1', conky_zpool_zone() == -1, 'empty zpool output: zone -1', conky_zpool_zone())
check('T1a', conky_zpool('capacity') == '30%' and conky_zpool('alloc') == '5.4T',
	'empty zpool output: last capacity/alloc kept', conky_zpool('capacity'))
put('zpool.out', '31%\t5.5T\t18T\n')
tick()
check('T1b', conky_zpool_zone() >= 0 and conky_zpool('capacity') == '31%',
	'good read again: zone >= 0, capacity 31%', conky_zpool_zone())

-- T2: '-' row from a faulted pool -> grey, values kept.
put('zpool.out', '-\t-\t-\n')
tick()
check('T2', conky_zpool_zone() == -1 and conky_zpool('capacity') == '31%',
	"'-' row: zone -1, capacity kept", conky_zpool('capacity'))
put('zpool.out', '31%\t5.5T\t18T\n')

-- T3: zfs prints nothing -> every gauge grey, strings kept.
put('zfs.out', '')
tick()
check('T3', conky_ds_zone('PUB') == -1 and conky_ds_zone('GAM') == -1,
	'empty zfs output: PUB and GAM zone -1', conky_ds_zone('PUB'))
check('T3a', conky_ds_pct('PUB') == pub_pct and conky_ds_alloc('PUB') == pub_alloc,
	'empty zfs output: PUB pct/alloc kept', conky_ds_pct('PUB'))
-- T3b: a dataset absent from a good read stays unknown.
put('zfs.out', 'vault/public\t500\t400\t1000\t0\n')
tick()
check('T3b', conky_ds_zone('PUB') >= 0 and conky_ds_pct('GAM') == '--  '
	and conky_ds_zone('GAM') == -1,
	'GAM absent from a good read: --, zone -1; PUB back', conky_ds_pct('GAM'))
put('zfs.out', DS_OUT)

-- T4: a hung zpool is cut off by the time limit.
put('zpool.sleep', '')
local _, dt = tick()
rm('zpool.sleep')
check('T4', dt < 10, 'hung zpool: conky_poll returns in < 10 s', dt .. ' s')
check('T4a', conky_zpool_zone() == -1, 'hung zpool: zone -1', conky_zpool_zone())
put('zpool.out', '31%\t5.5T\t18T\n')

-- T6: guest fields are not counted twice.
env.NAS_PROC_STAT = R .. '/fake/stat1'
tick(2)
env.NAS_PROC_STAT = R .. '/fake/stat2'
tick(2)
check('T6', conky_usage_text(1) == '10',
	'guest time inside user: usage 10%', conky_usage_text(1))

-- T7: sub-second clock for the disk-I/O rate; nodes come from MAP_CMD.
put('uptime', '200.00 50.00\n')
tick(2)
local f = real_open(R .. '/sysblock/sdzz1/stat', 'w')
f:write('0 0 3 0 0 0 0 0 0 0 0\n'); f:close()
put('uptime', '201.50 50.00\n')
tick(2)
check('T7', conky_pool_read_bps() == 1024,
	'3 sectors in 1.50 s: 1024 B/s', conky_pool_read_bps())
-- T8: unreadable uptime falls back to the epoch clock without an error.
rm('uptime')
local ok8 = tick(2)
check('T8', ok8, 'unreadable uptime: no error', ok8)
put('uptime', '300.00 50.00\n')

-- T9: whitelist and drive-health state re-read at most every 10 s.
local WL = R .. '/site/conn-whitelist.conf'
local DH = R .. '/state/feed-smart.state'
tick(20)
local w0 = opens[WL] or 0
tick(2); tick(2)
check('T9', (opens[WL] or 0) == w0, 'whitelist not re-read within 10 s',
	(opens[WL] or 0) - w0)
tick(10)
check('T9a', (opens[WL] or 0) == w0 + 1, 'whitelist re-read after 10 s',
	(opens[WL] or 0) - w0)
local hb = R .. '/state/heartbeats/smart'
os.execute('mkdir -p ' .. R .. '/state/heartbeats')
local g = real_open(hb, 'w'); g:write(tostring(now) .. '\n'); g:close()
local g2 = real_open(R .. '/state/heartbeats/zpool', 'w')
g2:write(tostring(now) .. '\n'); g2:close()
tick(20)
local d0 = opens[DH] or 0
tick(2)
check('T9b', (opens[DH] or 0) == d0, 'drive-health state not re-read within 10 s',
	(opens[DH] or 0) - d0)

-- T10: a hung find is cut off; the previous disk map stays.
put('find.sleep', '')
local _, dt10 = tick(61)
rm('find.sleep')
check('T10', dt10 < 10, 'hung find: conky_poll returns in < 10 s', dt10 .. ' s')
put('uptime', '400.00 50.00\n'); tick(2)
local f2 = real_open(R .. '/sysblock/sdzz1/stat', 'w')
f2:write('0 0 6 0 0 0 0 0 0 0 0\n'); f2:close()
put('uptime', '401.50 50.00\n'); tick(2)
check('T10a', conky_pool_read_bps() == 1024,
	'after the hung find: disk nodes kept (1024 B/s)', conky_pool_read_bps())

print(string.format('%d passed, %d failed', PASS, FAIL))
os.exit(FAIL == 0 and 0 or 1)
LUA
