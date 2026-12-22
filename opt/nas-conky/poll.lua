--[[
  poll.lua -- single-scan sensor poller for nas-panel.conf

  Replaces 22 per-object ${execibar ...} shell pipelines with one sweep of sysfs.
  Steady-state cost:

      CPU + NVMe temps   0 processes, every tick   (hwmon reads in /sys)
      HDD temps          0 processes, every HDD_INTERVAL
      zpool              2 processes (timeout + zpool) every ZPOOL_INTERVAL
      disk map           3 processes (sh, timeout, find) every MAP_INTERVAL, to
                         map bays to hwmon nodes

  Every temperature this panel shows is already exported by the kernel:

      coretemp    12 CPU cores    -> Core 0,4,8,12,16,20,24,28,36,37,38,39
                                    (8 P-cores + 4 E-cores; 20 logical CPUs.
                                     Both CPU columns are indexed by PHYSICAL
                                     core -- see map_cpu_topology.)
      drivetemp    8 SATA HDDs    -> module already loaded; no smartctl needed
      nvme         2 NVMe drives

  hwmonN numbering is NOT stable across boots, and neither is sdX.  Vault
  drives are resolved by bay (HBA port, /dev/disk/by-path) -> block device ->
  by-id name + hwmon, re-resolved every MAP_INTERVAL so a hot-swapped drive is
  picked up without a restart.  NVMe drives resolve by by-id name.


  DRIVE POWER STATE -- there is NO spin-down on this box any more
  --------------------------------------------------------------
  hd-idle was REMOVED 2026-08-04 (see plan-archive/HD_IDLE_REMOVAL_PLAN.md).  The 8 pool HDDs
  now spin continuously.  APM is unavailable on these drives and ZFS does not
  idle disks, so hd-idle was the ONLY spin-down path -- with it gone, nothing
  parks a drive.  HDD_STANDBY_GATE is therefore false: the CHECK POWER MODE
  probe it performed can no longer find a parked disk, so it was pure cost
  (8 smartctl forks per HDD_INTERVAL).

  Why the drives are no longer parked, in one line: spin-down was costing the
  DETECTION layer more than it saved.  It forced nas-maint to stop/restart a
  second uncoordinated actuator around every self-test, hid ~1/3 of real spin
  cycles from its own log, and its 52-67 s cold-wake latency blew two `timeout`
  wrappers -- producing a false sev-2 on the shared annunciator and a failed
  pool-health feeder on 2026-08-04.  Measured wear was never the constraint
  (~0.6 spin cycles/drive/day quiet, decades of headroom).

  WHAT STILL MATTERS HERE, unchanged by the removal:

    * `smartctl -a` genuinely spins a standby drive up.  This file replaces it
      with `smartctl -n standby`.  Do not reintroduce `-a` -- a drive can still
      be parked by hand (`smartctl -s standby,now`) or land oddly after an S3
      resume, and the gate code is retained for exactly that.
    * A failed read retains the last good value and marks the reading stale, so
      a drive that does not answer shows its last temperature (dimmed) not zero.
    * Per Documentation/hwmon/drivetemp.rst a hwmon read "may reset the spin
      down timer on some drives".  Irrelevant now (no timer to reset), but it is
      why HDD_INTERVAL's 30 s was ever a question.  Verified 2026-07-16 and still
      true: hwmon and SMART reads are NOT block I/O -- a drivetemp read,
      `smartctl -n standby`, `zpool list` and `df` each produced a ZERO
      /proc/diskstats delta.

  Reading a temperature does not WEAR a drive.  Wear is mechanical: spin-up/down
  cycles and head load/unload.  A hwmon read is an ATA register read.

  DO NOT conclude from "nothing parks any more" that this file may now poll the
  drives directly.  The feeder-writes / poll.lua-reads split has two independent
  justifications and only the spin-down one lapsed; poll.lua is still the
  fork-free render path.  See plan-archive/HD_IDLE_REMOVAL_PLAN.md section 5c.


  Usage from conky.config:

      lua_load = '/opt/nas-conky/poll.lua',

  Usage from conky.text -- conky_poll must be called ONCE, before any getter:

      ${lua poll}                        refresh the cache; prints nothing
      ${lua_bar 10,100 temp cpu1}        bar, degrees C on a 0-100 scale
      ${lua temp_text hdd1}              "34", or "--" if never read
      ${lua temp_alltime hdd1}           firmware-recorded lifetime high
      ${lua temp_hottest}                hottest HDD right now
      ${lua zpool capacity}              "0%"   (also: alloc, size)
      ${lua_bar 30,400 zpool_bar}        bar, pool capacity percent
      ${lua_bar 11,100 fs_pct fsroot}    bar, filesystem percent-full (0-100 scale)
      ${lua fs_pctf fsroot}              "12.34%" -- Use%, 2 decimal places
      keys: fsboot (/boot/efi), fsroot (/), fshome (/home), fsvirt (/virt-machines)
      ${lua_graph pool_read_bps 50,195 008024 00FF48 -t}   pool aggregate read, bytes/s (dark->bright green)
      ${lua_graph pool_write_bps 50,195 804014 FF7F27 -t}  pool aggregate write, bytes/s (dark->bright orange)
      ${lua events_zone}                 -1 grey / 0-3 zone, health-events annunciator
      ${lua events_text}                 latched unread count, "0".."99+"
      ${lua conn_count in}               true count of active inbound TCP+UDP connections
      ${lua conn_count out}              true count of active outbound TCP+UDP connections
      ${lua conn_line in 1}              row 1..CONN_MAX_ROWS, "T :445  192.0.2.10:51823", or "" past the end
      ${lua conn_more in}                "+N more" if truncated past CONN_MAX_ROWS, else ""
      ${lua conn_cat in 1}               category id of that row (0 unknown/1 trusted/2 mine/3 internet), for an ${if_match} color chain
      (same getters with 'out' for the outbound list)
      ${lua pool_state}                  pool-state annunciator word, e.g. "ONLINE" -- see POOL_STATE_PLAN.md
      ${lua pool_state_sub}              paired message, e.g. "MY LEGS ARE OK"
      ${lua pool_state_zone}             -1 grey / 0 green / 1 yellow / 2 orange / 3 red

  Dimming a stale (asleep) drive, using conky's own if_match:

      ${if_match ${lua temp_stale hdd1} == 1}${color 555555}${else}${color FFF200}${endif}${lua_bar 11,100 temp hdd1}
]]

-- Path-override seam (TIMER_PLAN.md item 0 precondition -- poll.lua had ZERO
-- test seams before this: every file-path constant below was a hardcoded
-- literal pointing at the live production directory). Mirrors the
-- NAS_STATE_DIR pattern nas-maint/nas-maint-finalize already use, so
-- a test can redirect the WHOLE tree into a scratch directory. os.getenv
-- returns nil (not '') when unset, so `or` falls through to the real path
-- correctly either way -- production behaviour is unchanged.
local STATE_DIR = os.getenv('NAS_STATE_DIR') or '/var/lib/nas-conky'

-- Site directory: values that belong to this box, not to the code (the
-- connection whitelist, the NVMe by-id names). Untracked; site.example/ in
-- the repo shows the shape. A missing site file reads as empty: the panel
-- keeps drawing, with those rows unknown or unavailable.
local SITE_DIR = os.getenv('NAS_SITE') or '/etc/nas-stack/site'

-- Clock-override seam (same item 0 precondition) -- NAS_POLL_NOW, checked
-- once here, lets a test freeze time instead of racing a real 5-minute wait
-- (item 4's staleness threshold) or a multi-hour ETA. Every os.time() call
-- site in this file routes through this wrapper; falls through to the real
-- clock when unset, so production is unaffected.
local function poll_now()
	local override = os.getenv('NAS_POLL_NOW')
	if override then
		local n = tonumber(override)
		if n then return n end
	end
	return os.time()
end

local ZPOOL_NAME     = 'vault'
local ZPOOL_INTERVAL = 30    -- seconds; pool usage does not move fast
local HDD_INTERVAL   = 30    -- seconds; see SPIN-DOWN SAFETY in nas-feed-smart before lowering
local FS_INTERVAL    = 60    -- seconds; filesystem usage moves slower than pool usage

-- Health-events counter (latching annunciator) -- see EVENTS_COUNTER_PLAN.md.
-- poll.lua reads these local files only; it never forks zpool/smartctl, never
-- touches the pool or a drive. Feeders (separate track) write the log +
-- heartbeats + active files; poll.lua only reads them.
local EVENTS_INTERVAL   = 30    -- s; cadence for re-reading log + heartbeats + active
local EVENTS_LOG        = STATE_DIR .. '/health-events.log'
local EVENTS_STATE_FILE = STATE_DIR .. '/events-ack'          -- persisted ack_ts
local EVENTS_CLEAR_FLAG = STATE_DIR .. '/events-clear-request'
local EVENTS_STATUS_FILE= STATE_DIR .. '/events-status'       -- poll.lua publishes zone here
local HB_DIR            = STATE_DIR .. '/heartbeats'  -- MUST exist (create in
                                -- setup / systemd StateDirectory before feeders run)
local ACTIVE_DIR       = STATE_DIR .. '/active'      -- per-feeder live severity level
-- name -> max staleness age (s). PER-FEEDER, because cadences differ: the smart
-- feeder is spin-down-aware and beats far less often than the zpool feeder, so a
-- single global age would falsely grey the slow one. Contract: each feeder beats
-- >= 3x within ITS OWN age. Add a feeder = add a row (that is the registration).
-- 'maint' registered here (landing 2, artifact 5, MAINTENANCE_SPEC.md) so the
-- dead-timer detection actually exists: nas-maint's heartbeat is watched
-- like any other feeder from this point on. MUST ship in the SAME poll.lua
-- deploy as artifact 3 / Phase 2 below, never before nas-maint.service
-- exists -- registering it earlier demands a fresh heartbeat that nothing
-- is yet writing, which greys the panel until the orchestrator ships.
local EXPECTED_FEEDERS  = { zpool = 180, smart = 1800, maint = 108000 }
local EVENTS_DISPLAY_CAP= 99    -- counts above this render as "<cap>+"
local EVENTS_READ_CAP   = 262144  -- bytes; tail-cap the per-scan log read (256 KB)

-- Pool-state annunciator (Phase 2) -- see POOL_STATE_PLAN.md "poll.lua reader".
-- Feeder-writes / poll.lua-reads split, same shape as the health-events
-- counter: nas-feed-zpool classifies and publishes a token, this file only
-- ever reads it -- no fork, no ZFS call. Staleness reuses EXPECTED_FEEDERS.zpool
-- (180s) rather than a second constant that could drift out of step with it.
local POOL_STATE_FILE = STATE_DIR .. '/pool-state'

-- token -> word (<=10 chars) / message (<=20 chars) / zone. Authoritative table
-- from the plan; word/message wording is free to change, the length limits
-- (Phase 3) are not. No 'trim' row -- the feeder cannot emit it (Phase 1).
local POOL_STATE_MAP = {
	online    = { word = 'ONLINE',    sub = 'MY LEGS ARE OK',       zone = 0 },
	scrub     = { word = 'SCRUBBING', sub = 'MAINTENANCE',          zone = 0 },
	-- `zpool scrub -e`: re-reads only the files already listed as damaged in
	-- `zpool status -v`, so it is short and targeted rather than a full pass.
	-- Own word so the panel does not pass it off as a full scrub; same
	-- MAINTENANCE message + percentage, because it is the same kind of work.
	errorscrub = { word = 'ERRSCRUB', sub = 'MAINTENANCE',         zone = 0 },
	paused    = { word = 'PAUSED',    sub = 'TAKING A SHORT BREAK', zone = 1 },
	resilver  = { word = 'RESILVER',  sub = 'REGROWING A LIMB',     zone = 2 },
	degraded  = { word = 'DEGRADED',  sub = 'WALKING WITH A LIMP',  zone = 2 },
	faulted   = { word = 'FAULTED',   sub = 'I CANNOT STAND UP',    zone = 3 },
	missing   = { word = 'OFFLINE',   sub = 'MY LEGS ARE PACKED',   zone = 3 },
	suspended = { word = 'HALTED',    sub = 'MY LEGS WENT NUMB',    zone = 3 },
}
-- Safe default: missing/unreadable/malformed/stale/unrecognized input all
-- resolve here. Never nil, never ''  -- see conky_pool_state_zone contract.
local POOL_STATE_UNKNOWN = { word = 'UNKNOWN', sub = 'I CANNOT FEEL LEGS', zone = -1 }

-- Phase 4 (POOL_STATE_PLAN.md, "live scan progress"): while a scan is live,
-- the secondary MESSAGE only is swapped for one carrying the feeder's `pct`
-- field. Word and zone are untouched -- they keep coming from POOL_STATE_MAP.
-- Only these two tokens ever carry a meaningful percentage (see the feeder's
-- gate); a table rather than a formula because the wording differs per token
-- ("MAINTENANCE" vs "REGROWING LIMB"), not just the number.
local POOL_STATE_PCT_SUB = {
	scrub      = 'MAINTENANCE %d%%',
	errorscrub = 'MAINTENANCE %d%%',
	resilver   = 'REGROWING LIMB %d%%',
}
-- Upper bound for an accepted `pct`, before clamping to 100. A real scan can
-- overshoot 100% by a little; anything past this is a corrupt file, not a
-- scan, and must not render as a confident "100%".
local PCT_OVERSHOOT_MAX = 150

-- Maintenance counters (Phase 1: scrub, Phase 2: disk-check) -- see
-- MAINT_COUNTER_PLAN.md "Published state" / "Display". Feeder-writes /
-- poll.lua-reads split, same shape as pool-state: nas-feed-zpool's step 8
-- and nas-feed-smart's Last-DskChk aggregate each publish one epoch, this
-- file only ever formats it -- no fork, no ZFS call, no SMART call ever
-- happens here. Deliberately NO staleness gate on either file's `ts` field
-- (plan's "Do NOT apply a staleness gate" -- unlike pool-state, a stored
-- scrub_ts/dskchk_ts stays correct and keeps counting up even if the writer
-- has been dead for days; only a missing/malformed epoch renders N/A).
local MAINT_SCRUB_FILE  = STATE_DIR .. '/maint-scrub'
-- Phase 2 checklist #1: MAINT_DSKCHK_FILE path constant. Written by
-- nas-feed-smart per MAINTENANCE_SPEC.md, NOT by anything in this file.
local MAINT_DSKCHK_FILE = STATE_DIR .. '/maint-dskchk'
-- TIMER_PLAN.md item 2 -- the fourth instance of this same idiom. Written
-- by nas-maint's publish_maint_idle()/publish_maint_active() and by
-- nas-maint-finalize's publish_maint_idle(); this file only ever reads
-- it (push-not-pull, cross-cutting SETTLED section).
local MAINT_NEXT_FILE   = STATE_DIR .. '/maint-next'
-- BACKUP_PLAN.md item 6 ("Last Bckup days-since counter"). Same idiom again,
-- with ONE difference worth knowing: the writer is nas-backup itself, not a
-- feeder -- it publishes `backup_ts` as `stat -c %Y` of the artifact it just
-- wrote (/recovery/current/os-current.zfssend.age), because this file has no
-- lfs binding and therefore cannot stat anything. The value is still the
-- ARTIFACT's mtime, not a self-report; nas-backup is only the courier.
local BACKUP_LAST_FILE  = STATE_DIR .. '/backup-last'

-- Local filesystems to show usage for. No separate /boot on this box -- only
-- /boot/efi (vfat ESP) is its own partition; /, /home, /virt-machines are the
-- other three (all nvme1n1, all ext4 except the ESP).
local FS_MOUNTS = {
	fsboot = '/boot/efi',
	fsroot = '/',
	fshome = '/home',
	fsvirt = '/virt-machines',
}

-- Per-dataset fill gauges for the vault's PRIMARY datasets. Ordered list --
-- this IS the display order, left to right on one row; the conf addresses
-- each by its 3-letter key.
--
-- MEMBERSHIP RULE: a dataset earns a gauge by having a QUOTA. Without one it
-- has no denominator at all -- every ZFS dataset sees the same pool-wide free
-- space, so an unquota'd dataset would read 0% forever and then 100% on the
-- same day the pool filled, i.e. five copies of the pool bar. That rule also
-- excludes `vault/os-backups` (the parent) on its own merits: BACKUP_PLAN.md
-- deliberately gives it no quota and quota's the children individually.
--
-- TWO DELIBERATE EXCLUSIONS, neither of which the rule alone would make --
-- both are quota'd, both are omitted, and for the SAME reason: a gauge is only
-- worth its width if the number it shows actually moves.
--   `vault/os-backups/baseline` (quota=10G) is captured exactly once and never
--     refreshed, so its fill changes a single time in the system's life.
--   `vault/home-virt` (quota=2T) is manual placement only -- no automation, no
--     schedule, no snapshots -- so it moves only when someone hand-copies into
--     it, which is precisely when they already know they did.
-- Neither can be expressed by removing the quota: both quotas are load-bearing
-- (baseline's is what makes a runaway capture fail cleanly rather than eat the
-- pool). Decided 2026-08-03/04, same reasoning that gave
-- os-baseline no `Last Bckup` epoch.
--
-- A dataset that does not exist yet (such as `os-root` before the first
-- capture) renders '--' and needs no code change when it appears.
local DATASETS = {
	{ key = 'PUB', ds = 'vault/public'             },
	{ key = 'GAM', ds = 'vault/games'              },
	{ key = 'USR', ds = 'vault/users'              },
	{ key = 'OSR', ds = 'vault/os-backups/os-root' },
}
-- Same cadence as the filesystem bars: quota usage moves slowly, and this is
-- one fork per fire covering every dataset at once. Measured 2026-08-03:
-- `zfs list -Hpo ... -r vault` takes 8 ms and left all 8 HDDs in STANDBY
-- (checked with `smartctl -n standby` before and after), so it is served from
-- memory and never wakes the array -- unlike `zdb`, which bypasses ARC
-- entirely (the drive spin-down notes).
local DS_INTERVAL = 60
-- Zone thresholds.  Separate per device class, because these are different
-- devices: a spinning disk at 47C is worth a look, an NVMe at 47C is bored.
--
--   zone  0  normal      default colour
--   zone  1  high        orange
--   zone  2  dangerous   red
--   zone  3  exceeded    violet -- past the safe operating limit / 100% usage
--   zone -1 stale        grey   -- drive did not answer (asleep); value is old
--
-- ZONES[class] = { high, dangerous, exceeded }, degC (percent for usage).
local ZONES = {
	cputemp = {  50,  75, 100 },   -- CPU cooling here is robust; >50 is notable.
	                               -- coretemp itself reports high=80, crit=100.
	usage   = {  50,  75, 100 },   -- percent
	hdd     = {  45,  50,  60 },   -- Seagate: sustained >45 is worth watching
	nvme    = {  60,  70,  80 },   -- WD SN5000 throttles around 80
	fs      = {  50,  70,  90 },   -- percent full
	pool    = {  80,  90,  95 },   -- percent of the POOL, from `zpool list` CAP.
	                               -- Own class, NOT fs's {50,70,90}: 50% of a
	                               -- 51.6T archive pool is unremarkable, and an
	                               -- amber firing there just trains you past it.
	                               -- 80 = comfort ceiling, 90 = degraded-
	                               -- performance line (SAMBA_PLAN.md sec 10a D1),
	                               -- 95 = past safe operating limit. Every
	                               -- dataset now carries a quota, hard-bounding
	                               -- worst case at 45.24T = 87.7%, which
	                               -- deliberately lands in ORANGE -- the pool can
	                               -- legitimately reach a degraded band, and that
	                               -- has to be visible without crying red.
	                               -- DENOMINATOR NOTE: `zpool list` CAP is RAW
	                               -- (parity included, 72.75T) while the plan's
	                               -- 45.24T is USABLE (51.6T) -- different byte
	                               -- totals, but the PERCENTAGES coincide,
	                               -- because a logical byte costs a near-constant
	                               -- 1.41 raw (measured 2026-08-04: 12134304
	                               -- logical / 17117184 raw, matching the
	                               -- pool-wide 0.709 ratio). Approximate only --
	                               -- raidz padding varies with block size -- so
	                               -- these are band edges, not exact conversions.
	dsfill  = {  70,  85,  95 },   -- percent of a dataset's binding quota.
	                               -- Own class, NOT fs's: these quotas are
	                               -- deliberately sized against each dataset's
	                               -- own worst case, so 50% of one is
	                               -- unremarkable. Red at 95 because a quota is
	                               -- a HARD wall -- the write fails outright,
	                               -- and nothing self-remediates.
}

-- How many CPU rows the panel draws.  This is a CAP on the row count, not a
-- count of logical CPUs: both columns are indexed by PHYSICAL core (see
-- map_cpu_topology), so row N means one core in the usage column and the same
-- core in the temp column.  This box is an i7-12700K -- 12 physical cores
-- (8 hyperthreaded P-cores + 4 single-threaded E-cores) = 20 logical CPUs.
local USAGE_CPUS = 12

-- Active-connections lists (inbound/outbound, TCP+UDP). Read straight from
-- /proc/net/{tcp,tcp6,udp,udp6} -- kernel-exposed text tables, same as every
-- other read in this file -- so this is a pure file read every tick, NO
-- `ss`/`netstat` fork. Classification (inbound vs outbound) is done by
-- checking whether the LOCAL port is one this box is listening on:
--   TCP: local port appears in a row with st == LISTEN ('0A')
--   UDP: local port appears in a row with rem_address == 0 (unconnected --
--        UDP has no LISTEN state; a bound-but-peerless socket is the closest
--        analog). This can occasionally over-classify a not-yet-connected
--        ephemeral client socket as "listening" for one tick -- cosmetic,
--        self-corrects next tick, not worth a fork to avoid.
-- "Active" for display: TCP rows with st == ESTABLISHED ('01'); UDP rows
-- with a non-zero rem_address (has a peer via connect()) -- UDP is
-- connectionless so this is the closest thing to a "connection" it has.
-- Raised 10 -> 11 on 2026-08-04: the dataset-fill row's layout pass freed
-- vertical space in the right column. ELEVEN IS THE HARD CEILING, confirmed
-- by eye on the physical panel -- a 12th row pushes the
-- `conn_more` line below the 480 px panel bottom, where it renders nowhere
-- and silently drops the "+N more" truncation notice. Adding a row here also
-- requires a matching row in the conf AND compensating the last line's
-- ${voffset} (the NEXT: block is left-column but flows after these rows, so
-- it would otherwise slide down into the cairo-drawn fan, which does not move).
local CONN_MAX_ROWS = 11

-- Connection color-coding. A hand-edited whitelist (CONN_WHITELIST) maps known
-- IPs/ports to a category; each category renders in its own color, unmatched
-- connections fall to 'unknown'. The file is re-read at most every
-- GATE_INTERVAL (10 s), so manual edits appear within 10 s without a restart
-- -- it is a plain io.open read of a tiny file, no fork. CONN_CAT_IDS maps a
-- category NAME (what the user writes in the file) to the numeric id the
-- conf's ${if_match} chain switches on;
-- 0 (unknown) is the default/fallback for anything no rule matched. To ADD a
-- category: add a name->id here, an ${if_match ... == id} arm in the conf's
-- conn rows, and a color for it -- the ids are deliberately open-ended.
local CONN_WHITELIST = SITE_DIR .. '/conn-whitelist.conf'
local CONN_CAT_IDS   = { unknown = 0, trusted = 1, mine = 2, internet = 3, ups = 4, zpool = 5, git = 6 }

-- Display-priority order for the connection rows, independent of CONN_CAT_IDS
-- (those ids only drive the conf's color ${if_match} chain and stay
-- open-ended/append-only). Lower number sorts first. Order chosen
-- 2026-08-01: unknown must surface first (nothing suspicious should hide
-- behind ordinary traffic within the CONN_MAX_ROWS cap), then zpool (SMB/CIFS
-- access to the vault -- the panel's core purpose), then internet, mine, git,
-- ups, trusted last (the most routine/expected traffic).
--
-- `git` (id 6) inserted between mine and ups on 2026-08-11. It was
-- offered the slot right after zpool on the "vault access" argument, and placed
-- lower deliberately: a clone opens SEVERAL rows at once (the SSH leg plus
-- the git server's loopback calls to its own API), and high priority would have
-- pushed internet/mine/trusted off the CONN_MAX_ROWS cap for the whole transfer.
-- Inbound git is visible enough here. Relative order of every pre-existing
-- category is unchanged -- only the absolute numbers shifted.
local CONN_CAT_PRIORITY = { [0] = 0, [5] = 1, [3] = 2, [2] = 3, [6] = 4, [4] = 5, [1] = 6 }

local PROC_NET_FILES = {
	{ path = '/proc/net/tcp',  proto = 'T', v6 = false },
	{ path = '/proc/net/tcp6', proto = 'T', v6 = true  },
	{ path = '/proc/net/udp',  proto = 'U', v6 = false },
	{ path = '/proc/net/udp6', proto = 'U', v6 = true  },
}
local conn_in, conn_out             = {}, {}
local conn_in_count, conn_out_count = 0, 0
local conn_rules   = {}     -- parsed whitelist rules (see parse_conn_whitelist)
-- Last-run times of the cheap 10 s gates (whitelist re-read, drive-health
-- state parse), in one table: the main chunk is at Lua's 200-local limit.
local GATE_INTERVAL = 10
local GATE = { whitelist = -1e9, drive_health = -1e9 }

-- When true, a spinning disk's power mode is checked (CHECK POWER MODE, which
-- does NOT wake the drive) before its temperature is read.  A parked drive is
-- flagged stale and keeps its last value, so the panel greys it out (see the
-- ${if_match ${lua temp_stale ...}} chains).  Costs one `smartctl` fork per
-- spinning disk per HDD_INTERVAL -- 8 forks / 30 s here.
--
-- This is purely for the "dimmed when asleep" indicator: reading drivetemp in
-- standby was verified NOT to wake these Seagates (2026-07-14), so the gate is
-- not needed for spin-down safety.  Set false to drop the forks and show the
-- last (frozen) temperature for sleeping drives instead.
--
-- FALSE since 2026-08-04: hd-idle was removed and nothing parks these drives,
-- so the probe can never find a sleeping disk -- it was 8 forks / 30 s to
-- answer a question with one possible answer.  The gate CODE is retained (a
-- drive can still be parked by hand with `smartctl -s standby,now`); flip this
-- back to true if spin-down ever returns.  See plan-archive/HD_IDLE_REMOVAL_PLAN.md.
local HDD_STANDBY_GATE = false

-- Last-known disk temps are cached here across service restarts, so a restart
-- while drives are parked shows their retained (dimmed) temperature immediately
-- instead of "--", without waking anything to re-read.  On the NVMe root, NEVER
-- the pool.  Written ONLY on shutdown (conky_save_state via lua_shutdown_hook)
-- and read ONLY at startup (load_state in init) -- a running service never
-- touches the NVMe for this.
local STATE_FILE = STATE_DIR .. '/hddtemps'

-- Vault drive bays, in the order the panel lists them, keyed by the HBA port
-- each bay is cabled to (its /dev/disk/by-path name).  The PORT, not the
-- serial, is a slot's identity: a replacement drive in bay N shows up as hddN
-- with no edit here.  Bay N = hddN was confirmed against the sled labels
-- 2026-11-02.  The phys run reversed within each 4-lane connector; this order
-- is the HBA's own bay_identifier 0..7.  Moving a breakout cable to another
-- connector, or the HBA to another PCIe slot, remaps every bay it carries --
-- re-check this table after any cabling change.
local BAYS = {
	hdd1 = 'pci-0000:01:00.0-sas-phy3-lun-0',
	hdd2 = 'pci-0000:01:00.0-sas-phy2-lun-0',
	hdd3 = 'pci-0000:01:00.0-sas-phy1-lun-0',
	hdd4 = 'pci-0000:01:00.0-sas-phy0-lun-0',
	hdd5 = 'pci-0000:01:00.0-sas-phy7-lun-0',
	hdd6 = 'pci-0000:01:00.0-sas-phy6-lun-0',
	hdd7 = 'pci-0000:01:00.0-sas-phy5-lun-0',
	hdd8 = 'pci-0000:01:00.0-sas-phy4-lun-0',
}

-- key -> stable by-id name of the drive in that slot right now.  The NVMe
-- entries are fixed, read once from the site directory's nvme-disks file
-- (`nvmN <by-id>` per line; a missing file leaves the NVMe slots
-- unavailable).  The hddN entries are filled from BAYS by map_disks()
-- with whatever drive each bay holds (absent for an empty bay), so readers
-- keyed on by-id names -- the drive-health join -- follow a swap.
local DISKS = {}
do
	local f = io.open(SITE_DIR .. '/nvme-disks', 'r')
	if f then
		for line in f:lines() do
			local key, id = line:match('^%s*(nvm%d+)%s+(%S+)%s*$')
			if key then DISKS[key] = id end
		end
		f:close()
	end
end

-- Every disk key the panel can show, bay empty or not.  The hddtemps cache is
-- keyed by slot, so it loads and saves against this, never against DISKS
-- (which lacks an empty bay's key).
local DISK_KEYS = {}
for key in pairs(BAYS)  do DISK_KEYS[key] = true end
for key in pairs(DISKS) do DISK_KEYS[key] = true end

-- Which keys are spinning disks (gated by HDD_INTERVAL).  NVMe has no spin-down
-- concept, so it is polled every tick alongside the CPU, for free.
local SPINNING = {
	hdd1 = true, hdd2 = true, hdd3 = true, hdd4 = true,
	hdd5 = true, hdd6 = true, hdd7 = true, hdd8 = true,
}

-- One shell invocation per map_disks() run.  Emits two record shapes:
--   HW <block-dev> <hwmon-dir>        a drivetemp/nvme hwmon node and its disk
--   <link-dir> <link-name> <target>   every /dev/disk/by-id and by-path symlink
--                                     and its target (`../../sdX`)
-- Lua's stdlib has neither readdir nor readlink, hence the shell.  It costs
-- three processes (sh, timeout, one find): the hwmon loop is shell builtins
-- only, and find prints every link target in one pass.  A fork per device
-- would be ~100 processes and ~150 ms of render-thread stall on every remap.
-- The time limit sits on find alone (see sample_zpool); a timed-out find
-- prints nothing, and map_disks then keeps the previous map.
local MAP_CMD = [[
for h in /sys/class/hwmon/hwmon*; do
  read -r n 2>/dev/null < "$h/name" || continue
  case "$n" in
    drivetemp|nvme) ;;
    *) continue ;;
  esac
  for b in "$h"/device/block/* "$h"/device/nvme*n*; do
    [ -e "$b" ] || continue
    printf 'HW\t%s\t%s\n' "${b##*/}" "$h"
  done
done
timeout -k 1 5 find /dev/disk/by-id /dev/disk/by-path -maxdepth 1 -type l -printf '%h\t%f\t%l\n' 2>/dev/null
]]

-- Re-resolve the bays this often, so a drive hot-swapped into a bay gets its
-- temperature bar back without a restart.  A swap is rare and a minute's lag
-- is harmless; the cost is one MAP_CMD per interval.
local MAP_INTERVAL = 60    -- seconds

local dirs    = {}   -- key -> hwmon dir (disks only)
local nodes   = {}   -- key -> /dev block node (spinning disks; for smartctl)
local cores   = {}   -- key -> coretemp temp*_input path
local vals    = {}   -- key -> last good degC, or percent for usageN
local alltime = {}   -- key -> firmware-recorded lifetime high, degC
local stale   = {}   -- key -> true if the most recent read failed
local prev    = {}   -- key -> { total, idle } from the previous /proc/stat read
                     -- (keyed 'cpuN' by LOGICAL cpu; usage rows aggregate these)

-- Physical-core row order, built once by map_cpu_topology().  This is the SINGLE
-- axis both CPU columns index into: core_order[row] = kernel core_id, and
-- usage_rows[row] = the logical CPUs sitting on that core.  Before this existed
-- the two columns sorted themselves independently and silently disagreed --
-- usage row N was /proc/stat cpuN-1, temp row N was the Nth coretemp sensor.
local core_order = {}   -- row -> kernel core_id (ascending)
local core_row   = {}   -- kernel core_id -> row
local usage_rows = {}   -- row -> { logical cpu numbers on that core }

local ready      = false
local zpool_last = -1e9
local hdd_last   = -1e9
local map_last   = -1e9
local fs_last    = -1e9
-- `seen` gates the zone getter, NOT the bar: pct starts at 0, and 0 is a
-- perfectly plausible reading, so without this an unsampled pool would render a
-- confident healthy zone before `zpool list` has ever succeeded. Safe defaults
-- say an unproven pool is not a healthy pool -- it stays grey until one parse
-- lands. `stale` is set by every LATER failed sample (no output, a '-' row
-- from a faulted/suspended/exported pool, a timed-out `zpool list`) and
-- cleared by the next good one: the last good values stay on the bar and
-- text, and the zone goes grey -- the same "value kept, colour grey" a drive
-- that stops answering gets. Grey here can mean the pool itself is broken,
-- not only that a reader is late.
local zpool      = { capacity = '', alloc = '', size = '', pct = 0, seen = false, stale = false }
local fsinfo     = {}   -- key -> { pctf = '12.34' }, Use% to 2 decimal places

-- Dataset fill gauges. Safe-init: every DATASETS key resolves to the
-- unknown/grey state before the first sample, so a getter can never return
-- nil or '' (the ${if_match} contract -- an empty return silently takes the
-- IF-TRUE branch and is indistinguishable from a legitimate grey).
local ds_last  = -1e9
-- ds_pct pads on the RIGHT, ds_alloc on the LEFT, and that asymmetry is
-- deliberate (chosen 2026-08-04). The percent is 2-4 characters
-- wide depending on its value, so SOMETHING has to absorb the slack. Padding
-- it on the left (the obvious choice) puts the variation between the label
-- and the number -- 'PUB   0%' but 'PUB 100%' -- which reads as the label
-- drifting. Padding on the right instead fixes one space after every label
-- and moves the slack into the gap before the allocation, where it reads as
-- a column gap rather than a stutter. Entry width stays constant either way,
-- so the row never reflows as values change.
local ds_pct   = {}   -- key -> '0%  ' .. '100%' or '--  ', 4 chars, LEFT-aligned
local ds_alloc = {}   -- key -> ' 22T' / '235G' / '  --', 4 chars, right-aligned
local ds_zone  = {}   -- key -> -1 unknown, 0..3 zone
for _, d in ipairs(DATASETS) do
	ds_pct[d.key], ds_alloc[d.key], ds_zone[d.key] = '--  ', '  --', -1
end

-- Health-events counter state -- see EVENTS_COUNTER_PLAN.md "State vars".
local events_last    = -1e9        -- interval timer
local events_unacked = 0           -- displayed count (true value; clamp is display-only)
local events_zone    = -1          -- resolved zone (-1/0/1/2/3); start grey until proven live
local events_ack     = { sec = 0, nsec = 0 }   -- persisted watermark
local hb_last        = {}          -- name -> last good heartbeat ts (kept across torn reads)
local active_last    = {}          -- name -> last good live severity 0-3 (kept across torn reads)

-- Pool-state annunciator: resolved display fields, start grey/unknown until
-- proven live (mirrors events_zone's -1 init) -- the panel must never render
-- blank or partially initialized before the first successful read.
local pool_state_word = POOL_STATE_UNKNOWN.word
local pool_state_sub  = POOL_STATE_UNKNOWN.sub
local pool_state_zone = POOL_STATE_UNKNOWN.zone

-- Maintenance scrub counter: resolved display fields, start at the safe
-- "nothing recorded" state until the first sampler run proves otherwise --
-- mirrors pool_state_zone's -1 init (Phase 1 verification row R10: a test
-- conf that never calls ${lua poll} must still see these exact values).
local maint_scrub_text = 'N/A'
local maint_scrub_zone = -1

-- Maintenance dskchk counter (Phase 2) -- same safe-init contract as above:
-- never nil, never '', so an untriggered test conf (no ${lua poll}) still
-- resolves to a legitimate "nothing recorded" value, not a getter crash.
local maint_dskchk_text = 'N/A'
local maint_dskchk_zone = -1

-- Last-Bckup counter (BACKUP_PLAN.md item 6) -- same safe-init contract as
-- the two above. It sits at N/A grey until nas-backup publishes its first
-- capture: before that /recovery holds no artifact and there is nothing to
-- count. That is the correct bootstrap state (it matches dskchk_cov=none)
-- and deliberately NOT red -- a permanently red element before any backup
-- exists would spend the panel's green-is-trustworthy budget on a
-- condition the operator already knows.
local backup_last_text = 'N/A'
local backup_last_zone = -1

-- Maintenance timer (TIMER_PLAN.md) -- resolved display fields, same
-- never-nil/never-'' safe-init contract as every other reader above. No
-- zone: this widget is neutral-facts-only by design (cross-cutting
-- SETTLED section -- "may state NEXT: SCRUB ~3d, never turn a red counter
-- green"), so there is no conky_maint_next_zone getter to pair with it.
-- Two fields (not one combined string) so the conf can colour just the
-- lead-in, mirroring the already-verified test line's style -- see
-- sample_maint_next()'s own comment.
local maint_next_label = 'NEXT:'
local maint_next_body  = 'N/A'

local function read_line(path)
	local f = io.open(path, 'r')
	if not f then return nil end
	local s = f:read('*l')
	f:close()
	return s
end

-- millidegrees -> degrees C, rounded.  nil on any failure, which for a drivetemp
-- node means the disk did not answer (e.g. it is in standby).
local function read_temp(path)
	if not path then return nil end
	local s = read_line(path)
	if not s then return nil end
	local n = tonumber(s)
	if not n then return nil end
	return math.floor(n / 1000 + 0.5)
end

-- Walk hwmonN without readdir: probe a fixed range, ignore the gaps.
local function each_hwmon(fn)
	for i = 0, 63 do
		local dir  = '/sys/class/hwmon/hwmon' .. i
		local name = read_line(dir .. '/name')
		if name then fn(dir, name) end
	end
end

-- Build the physical-core row order from kernel topology.  Logical CPUs are
-- numbered contiguously from 0, and each exposes the core_id it sits on, so
-- grouping by core_id and sorting ascending gives the row order.  On this box:
--   row 1..8  -> core_id 0,4,8,12,16,20,24,28   (P-cores, 2 logical CPUs each)
--   row 9..12 -> core_id 36,37,38,39            (E-cores, 1 logical CPU each)
-- The kernel numbers core_ids the same way coretemp labels them ("Core 16"),
-- which is what lets map_cores place a sensor by core_id instead of by sort
-- position.  FALLBACK: if topology is unreadable, degrade to the old 1:1
-- row->logical-CPU mapping rather than leaving every bar dead.
local function map_cpu_topology()
	local ids, groups = {}, {}
	for cpu = 0, 4095 do
		local line = read_line('/sys/devices/system/cpu/cpu' .. cpu .. '/topology/core_id')
		if not line then break end
		local id = tonumber(line)
		if id then
			if not groups[id] then
				groups[id] = {}
				ids[#ids + 1] = id
			end
			groups[id][#groups[id] + 1] = cpu
		end
	end

	table.sort(ids)
	for row, id in ipairs(ids) do
		core_order[row] = id
		core_row[id]    = row
		usage_rows[row] = groups[id]
	end

	if #core_order == 0 then
		for row = 1, USAGE_CPUS do usage_rows[row] = { row - 1 } end
	end
end

-- coretemp exposes tempN_label ("Core 12") beside tempN_input.  The indices are
-- sparse and unordered.  Place each sensor on the row its core_id already owns,
-- so the temp column lands on the same axis as the usage column.  A core with
-- no sensor simply leaves that row's temp unset -- it can no longer shift every
-- row below it, which is what an independent sort used to do.
local function map_cores(dir)
	local found = {}
	for i = 1, 64 do
		local label = read_line(dir .. '/temp' .. i .. '_label')
		if label then
			local id = label:match('^Core%s+(%d+)$')   -- skips "Package id 0"
			if id then
				found[#found + 1] = { id = tonumber(id), path = dir .. '/temp' .. i .. '_input' }
			end
		end
	end

	if #core_order > 0 then
		for _, c in ipairs(found) do
			local row = core_row[c.id]
			if row then cores['cpu' .. row] = c.path end
		end
	else
		-- No topology: preserve the historical sort-and-map-ascending behaviour.
		table.sort(found, function(a, b) return a.id < b.id end)
		for n, c in ipairs(found) do cores['cpu' .. n] = c.path end
	end
end

-- Load the persisted temps.  Values come back flagged stale (they are
-- last-known, not live), so parked drives render dimmed until a real read; an
-- awake drive is refreshed on the first poll and clears its stale flag.
local function load_state()
	local f = io.open(STATE_FILE, 'r')
	if not f then return end
	for line in f:lines() do
		local key, v, hi = line:match('^(%S+)\t(%-?%d*)\t(%-?%d*)$')
		if key and DISK_KEYS[key] then
			local nv = tonumber(v)
			if nv then vals[key] = nv; stale[key] = true end
			local nh = tonumber(hi)
			if nh then alltime[key] = nh end
		end
	end
	f:close()
end

-- Global on purpose: conky's lua_shutdown_hook resolves 'save_state' to the
-- conky_-prefixed name.  Fires once on clean exit (SIGTERM from systemctl
-- stop/restart).  Atomic write (temp + rename) so a kill mid-write can't leave a
-- truncated file.  Persists only disks that have a value.
function conky_save_state()
	local tmp = STATE_FILE .. '.tmp'
	local f = io.open(tmp, 'w')
	if not f then return end
	local rows = 0
	for key in pairs(DISK_KEYS) do
		local v, hi = vals[key], alltime[key]
		if v or hi then
			f:write(string.format('%s\t%s\t%s\n', key, v or '', hi or ''))
			rows = rows + 1
		end
	end
	f:close()
	-- NEVER rename an EMPTY file over a good cache. `vals`/`alltime` are
	-- file-scope locals, so ANY re-execution of this chunk (a poll.lua edit, or
	-- a conf edit -- conky reloads the Lua on either) resets them to empty. If a
	-- SIGTERM lands in the gap before the next conky_poll() repopulates them,
	-- this hook would otherwise atomically write nothing over the whole cache.
	--
	-- That is not hypothetical: it happened 2026-07-28 20:28:04. A conf edit and
	-- a `systemctl restart` landed in the SAME SECOND, conky logged "received
	-- SIGTERM" and "conf modified, reloading..." together, and this hook wrote a
	-- 0-byte file. The damage is durable and silent, because a parked drive is
	-- never read (sample() returns early on the standby gate) -- so the cache can
	-- only be refilled by a spin-up, which on an idle archive may be days away.
	--
	-- Losing one save is free; losing the cache is not. Bail instead.
	if rows == 0 then os.remove(tmp); return end
	os.rename(tmp, STATE_FILE)
end

-- Health-events timestamp parse/compare -- see EVENTS_COUNTER_PLAN.md
-- "Timestamp parse & comparison". Transcribed verbatim: the frac = '' fallback
-- and the pad-to-9 are both load-bearing (see the plan for why). sec/nsec are
-- kept as a pair, never folded into one Lua double, so the comparison stays
-- exact past microsecond precision.
local function parse_ts(s)
	if not s then return nil end             -- nil input (missing file / empty read) -> nil, not crash
	local sec, frac = s:match('^%s*(%d+)%.(%d+)')
	if not sec then
		sec, frac = s:match('^%s*(%d+)'), ''   -- integer-only: feeder's date lacks %N
	end
	if not sec then return nil end           -- empty / garbage / partial line -> skip
	sec = tonumber(sec)
	-- Magnitude bound (BUG-065): a digit-string past 2^63 converts to a
	-- FLOAT under the panel's Lua 5.4, and save_events_ack's '%d' then
	-- THROWS ("no integer representation") -- aborting conky_poll mid-tick,
	-- every 30s, forever, because the throw lands before the clear flag is
	-- removed. (Under the box's 5.1 CLI it silently formats garbage instead
	-- -- the suite passes on code the panel cannot run.) No plausible epoch
	-- exceeds 1e12; anything bigger is a corrupt or hand-poked flag and is
	-- rejected whole, same as an unparseable one.
	if not sec or sec > 1e12 then return nil end
	return { sec = sec, nsec = tonumber((frac .. '000000000'):sub(1, 9)) }
end

local function ts_gt(a, b)                 -- test a line/target against events_ack
	return a.sec > b.sec or (a.sec == b.sec and a.nsec > b.nsec)
end

-- Persisted ack watermark. On-disk format is a single 'sec.nnnnnnnnn' line
-- (see save_events_ack) -- the SAME shape parse_ts reads, so load/save are
-- symmetric. Missing file or garbage line -> {0, 0} (ack nothing yet).
local function load_events_ack()
	local line = read_line(EVENTS_STATE_FILE)
	events_ack = parse_ts(line) or { sec = 0, nsec = 0 }
end

-- Resolve every bay to the drive in it now, and every disk to its hwmon node
-- and block device.  Builds fresh tables and swaps them in whole, so a slot
-- whose drive is gone loses its node (and greys) instead of reading a vanished
-- one.  A run that sees no by-path links at all is a failed probe, not eight
-- empty bays: the previous map is kept.
--
-- NAS_DISK_MAP names a fixture file of `hddN<TAB>by-id` lines for the
-- headless test harness.  It replaces the bay probe entirely and resolves no
-- hwmon nodes.  Never set it for the live panel.
local function map_disks()
	local fixture = os.getenv('NAS_DISK_MAP')
	if fixture then
		local f = io.open(fixture, 'r')
		if not f then return end
		for key in pairs(BAYS) do DISKS[key] = nil end
		for line in f:lines() do
			local key, id = line:match('^(%S+)\t(%S+)$')
			if key and BAYS[key] then DISKS[key] = id end
		end
		f:close()
		return
	end

	local hw, byid, bypath = {}, {}, {}
	local p = io.popen(MAP_CMD, 'r')
	if not p then return end
	for line in p:lines() do
		local a, b, c = line:match('^(%S+)\t(%S+)\t(%S+)$')
		if a == 'HW' then
			hw[b] = c
		elseif a == '/dev/disk/by-id' then
			if not b:find('-part', 1, true) then byid[b] = c:match('([^/]+)$') end
		elseif a == '/dev/disk/by-path' then
			bypath[b] = c:match('([^/]+)$')
		end
	end
	p:close()
	if next(bypath) == nil then return end

	-- Block device -> its ata- by-id name, for the bays.  ata- names only, so
	-- the wwn- alias every SATA disk also carries can never be picked instead.
	local ata_of = {}
	for id, blk in pairs(byid) do
		if id:sub(1, 4) == 'ata-' then ata_of[blk] = id end
	end
	for key, port in pairs(BAYS) do
		local blk = bypath[port]
		DISKS[key] = blk and ata_of[blk] or nil
	end

	local new_dirs, new_nodes = {}, {}
	for key, id in pairs(DISKS) do
		local blk = byid[id]
		local dir = blk and hw[blk]
		if dir then new_dirs[key] = dir end
		if blk then new_nodes[key] = '/dev/' .. blk end
	end
	for key in pairs(dirs) do
		if not new_dirs[key] then stale[key] = true end
	end
	dirs, nodes = new_dirs, new_nodes
end

local function init()
	map_cpu_topology()          -- MUST precede map_cores: it defines the row axis
	each_hwmon(function(dir, name)
		if name == 'coretemp' then map_cores(dir) end
	end)

	map_disks()
	map_last = poll_now()

	load_state()
	load_events_ack()
	ready = true
end

-- Is this disk parked?  Uses CHECK POWER MODE via `smartctl -n standby`, which
-- reports power state WITHOUT waking the drive.  When parked, smartctl prints
-- "Device is in STANDBY mode" and skips the device; when spun up it prints the
-- power mode.  Parse stdout (conky's Lua cannot see popen exit codes reliably).
-- Any failure (smartctl missing, parse miss, time limit) returns false, so the
-- panel never blanks a drive it merely failed to probe.
local function is_standby(dev)
	if not dev then return false end
	local p = io.popen('timeout -k 1 5 smartctl -n standby -i ' .. dev .. ' 2>&1', 'r')
	if not p then return false end
	local out = p:read('*a') or ''
	p:close()
	return out:find('STANDBY') ~= nil or out:find('SLEEP') ~= nil
end

local function sample(key, dir)
	-- Parked spinning disk: flag stale (panel dims it) and keep its last value.
	-- Skipping the temp read here is cosmetic, not for safety -- the read was
	-- verified not to wake these drives.
	if SPINNING[key] and HDD_STANDBY_GATE and is_standby(nodes[key]) then
		stale[key] = true
		return
	end

	local t = read_temp(dir .. '/temp1_input')
	if t then
		vals[key]  = t
		stale[key] = false
	else
		stale[key] = true   -- keep the previous value; the drive did not answer
	end

	-- The drive's own firmware high-water mark.  Survives reboots, and tells you
	-- whether a disk has EVER run hot without any polling history of your own.
	local hi = read_temp(dir .. '/temp1_highest')
	if hi then alltime[key] = hi end
end

-- Per-core CPU usage straight out of /proc/stat -- kernel counters, no fork.
-- Usage is the delta between ticks, so the first tick after start reads 0.
--
-- Rows are PHYSICAL cores, so a hyperthreaded core aggregates its two logical
-- CPUs with MAX, not mean.  One thread pinned at 100% saturates most of the
-- core's real throughput and heats it accordingly -- a mean would draw a
-- half-full bar beside a temp bar in the danger zone, which is the same
-- usage-says-one-thing/temp-says-another confusion this mapping removes.
-- E-core rows hold a single logical CPU, where both formulas agree anyway.
--
-- Only the first eight fields count (user nice system idle iowait irq softirq
-- steal). guest and guest_nice (9, 10) are already included in user and nice,
-- so adding them counts a VM's time twice. NAS_PROC_STAT is the test seam.
local function sample_usage()
	local f = io.open(os.getenv('NAS_PROC_STAT') or '/proc/stat', 'r')
	if not f then return end

	local raw = {}
	for line in f:lines() do
		local n, rest = line:match('^cpu(%d+)%s+(.*)$')
		if n then
			local total, idle = 0, 0
			local field = 0
			for v in rest:gmatch('%d+') do
				field = field + 1
				if field > 8 then break end
				v = tonumber(v)
				total = total + v
				-- fields 4 and 5 are idle and iowait
				if field == 4 or field == 5 then idle = idle + v end
			end
			raw[tonumber(n)] = { total = total, idle = idle }
		end
	end
	f:close()

	for row = 1, USAGE_CPUS do
		local members = usage_rows[row]
		if members then
			local worst
			for _, cpu in ipairs(members) do
				local cur = raw[cpu]
				if cur then
					-- prev is keyed by LOGICAL cpu: each thread needs its own
					-- baseline, and a row's membership must not change what a
					-- delta is measured against.
					local key = 'cpu' .. cpu
					local p   = prev[key]
					if p then
						local dt = cur.total - p.total
						local di = cur.idle  - p.idle
						if dt > 0 then
							local pct = math.floor((dt - di) / dt * 100 + 0.5)
							if pct < 0   then pct = 0   end
							if pct > 100 then pct = 100 end
							if not worst or pct > worst then worst = pct end
						end
					end
					prev[key] = cur
				end
			end
			if worst then vals['usage' .. row] = worst end
		end
	end
end

local function sample_zpool()
	local now = poll_now()
	-- Backward-clock clamp (BUG-067a, all five gates): an NTP step-back of
	-- S seconds leaves the gate timestamp in the future and freezes the
	-- sampler for ~S -- fresh-looking but frozen data, not grey. One line,
	-- same clock-trust family as the feeders' clock gate.
	if now < zpool_last then zpool_last = now end
	if now - zpool_last < ZPOOL_INTERVAL then return end
	zpool_last = now

	-- `timeout -k 1 5`: a hung `zpool list` must not stall the render thread
	-- (every popen here is read on conky's draw path). It bounds an
	-- interruptible hang only: a child stuck in uninterruptible sleep (D
	-- state) cannot be killed and still stalls the read.
	local p = io.popen('timeout -k 1 5 zpool list -Ho capacity,alloc,size ' ..
	                   ZPOOL_NAME .. ' 2>/dev/null', 'r')
	local line
	if p then
		line = p:read('*l')
		p:close()
	end

	local cap, alloc, size = (line or ''):match('^(%S+)%s+(%S+)%s+(%S+)')
	-- A landed parse needs a NUMERIC capacity (BUG-066): `zpool list` prints
	-- '-' for an unavailable/suspended pool, which matches the row pattern.
	-- Every failure (no fork, no output, timeout, '-' row) marks the reading
	-- stale and keeps the last good values; see the `zpool` table's comment.
	local pct_n = cap and tonumber((cap:gsub('%%', '')))
	if not pct_n then
		zpool.stale = true
		return
	end
	zpool.capacity = cap
	zpool.alloc    = alloc
	zpool.size     = size
	zpool.pct      = pct_n
	zpool.seen     = true
	zpool.stale    = false
end

-- Filesystem usage for FS_MOUNTS. One `df` fork covers all mounts in a single
-- call -- usage moves slowly, so this is gated by FS_INTERVAL same as zpool.
-- Each mount lands under its own key (fsboot/fsroot/fshome/fsvirt) in vals/
-- fsinfo/stale, same store the temp getters already use, so the conf can
-- address each partition independently: ${lua fs_pct fsroot}, ${lua zone
-- fsroot}, ${lua fs_pctf fsroot}, and so on per key.
-- `-P`: forces the one-line-per-fs POSIX format (no wrapping on a long device
-- name) and reports 1024-block counts, so the exact Use% can be recomputed to
-- two decimals -- df's own Capacity column is pre-rounded to a whole percent.
local function sample_fs()
	local now = poll_now()
	if now < fs_last then fs_last = now end   -- BUG-067a clamp, see sample_zpool
	if now - fs_last < FS_INTERVAL then return end
	fs_last = now

	local mounts = {}
	for key, path in pairs(FS_MOUNTS) do mounts[#mounts + 1] = path end

	-- Time limit: see sample_zpool. A timed-out df prints nothing, so every
	-- mount goes stale below.
	local p = io.popen('timeout -k 1 5 df -P ' .. table.concat(mounts, ' ') .. ' 2>/dev/null', 'r')
	if not p then return end
	local out = p:read('*a') or ''
	p:close()

	local byMount = {}
	for line in out:gmatch('[^\n]+') do
		local total, used, pct, mount = line:match('^%S+%s+(%d+)%s+(%d+)%s+%d+%s+(%d+)%%%s+(%S+)$')
		if total then
			byMount[mount] = { total = tonumber(total), used = tonumber(used), pct = tonumber(pct) }
		end
	end

	for key, path in pairs(FS_MOUNTS) do
		local r = byMount[path]
		if r then
			vals[key]   = r.pct          -- whole-percent Capacity, drives the bar
			local pctf  = r.pct
			if r.total > 0 then
				pctf = string.format('%.2f', 100.0 * r.used / r.total)
			end
			fsinfo[key] = { pctf = pctf }
			stale[key]  = false
		else
			stale[key]  = true   -- df failed for this mount; keep last known reading
		end
	end
end

-- Zone for a dataset fill percentage. Own ladder (ZONES.dsfill), never
-- shared with the fs bars -- see that entry's own comment for why.
local function ds_zone_for_pct(pct)
	local z = ZONES.dsfill
	if pct >= z[3] then return 3 end
	if pct >= z[2] then return 2 end
	if pct >= z[1] then return 1 end
	return 0
end

-- Render a byte count as the short allocation string the row displays.
-- Bounded at 4 characters, which the conf's column arithmetic depends on:
-- >=10 of a unit prints as an integer ('22T', '235G'), below 10 gets one
-- decimal with a bare '.0' stripped ('2T', '1.5T'). A value never reaches 4
-- digits in a unit because 1024 of one unit is 1 of the next.
local function ds_human(bytes)
	local T, G, M = 1024^4, 1024^3, 1024^2
	local v, u
	if     bytes >= T then v, u = bytes / T, 'T'
	elseif bytes >= G then v, u = bytes / G, 'G'
	elseif bytes >= M then v, u = bytes / M, 'M'
	else                   return tostring(math.floor(bytes)) .. 'B'
	end
	local s
	if v >= 10 then
		-- math.floor, NOT a bare '%d' on the float: conky embeds Lua 5.4,
		-- where string.format('%d', 22.5) is a hard error ("number has no
		-- integer representation") that aborts conky_poll for the whole
		-- tick. Lua 5.1 truncates instead, so a headless 5.1 test passes on
		-- code conky cannot run -- verify this file under 5.4.
		s = string.format('%d', math.floor(v + 0.5))
	else
		s = (string.format('%.1f', v):gsub('%.0$', ''))
	end
	return s .. u
end

-- Per-dataset fill against the BINDING wall -- BACKUP_PLAN.md-adjacent panel
-- work, specified 2026-08-03. One `zfs list` fork per DS_INTERVAL
-- covers every dataset at once, same shape as sample_fs's single `df`.
--
-- THE BINDING-WALL RULE, and why it is not just `used/quota`. Each dataset
-- can carry TWO limits that mean different things:
--   quota    -- this dataset + its descendants + their SNAPSHOTS
--   refquota -- this dataset's own referenced (live) data only
-- The gap between them is deliberate snapshot headroom (public is 22T/20T,
-- games 11T/10T -- sized against sanoid's weekly=8/monthly=6 retention), so
-- BOTH are real walls and either can be hit first. This takes the ratio that
-- is CLOSER to its wall, and reports the limit that produced it -- so the
-- percentage and the allocation beside it always describe the same wall. A
-- fixed `used/quota` would under-report a dataset whose live data is what is
-- growing; a fixed `refer/refquota` would miss snapshot bloat entirely.
--
-- `zfs list -p` prints an UNSET quota/refquota as 0, not '-' or 'none', so 0
-- is the "no such wall" test. A dataset with neither (never listed here, but
-- possible if someone clears a quota) falls through to the unknown state
-- rather than fabricating a denominator.
--
-- A dataset that does not exist yet simply has no row in the output and stays
-- at '--'/-1 -- that is how the two unprovisioned backup datasets render, and
-- why they need no code change when they are created.
local function sample_datasets()
	local now = poll_now()
	if now < ds_last then ds_last = now end   -- BUG-067a clamp, see sample_zpool
	if now - ds_last < DS_INTERVAL then return end
	ds_last = now

	-- Time limit: see sample_zpool.
	local p = io.popen('timeout -k 1 5 zfs list -Hpo name,used,referenced,quota,refquota -r ' ..
	                   ZPOOL_NAME .. ' 2>/dev/null', 'r')
	local out = ''
	if p then
		out = p:read('*a') or ''
		p:close()
	end

	local byName = {}
	for line in out:gmatch('[^\n]+') do
		local name, used, refer, quota, refquota =
			line:match('^(%S+)\t(%d+)\t(%d+)\t(%d+)\t(%d+)$')
		if name then
			byName[name] = {
				used     = tonumber(used),
				refer    = tonumber(refer),
				quota    = tonumber(quota),
				refquota = tonumber(refquota),
			}
		end
	end

	-- A totally failed read (no fork, no output, timeout, nothing parsable --
	-- which includes a faulted or exported pool) keeps every gauge's last
	-- percentage and allocation and greys its zone: value kept, colour grey,
	-- as for a stale drive temperature. A dataset absent from an otherwise
	-- good read is handled below (unknown, not provisioned).
	if not next(byName) then
		for _, d in ipairs(DATASETS) do ds_zone[d.key] = -1 end
		return
	end

	for _, d in ipairs(DATASETS) do
		local r = byName[d.ds]
		local pct_s, alloc_s, zone = '--  ', '  --', -1

		if r then
			local ratio, limit
			if r.quota > 0 then
				ratio, limit = r.used / r.quota, r.quota
			end
			if r.refquota > 0 then
				local rr = r.refer / r.refquota
				if not ratio or rr > ratio then ratio, limit = rr, r.refquota end
			end
			if ratio then
				-- Floor, not round: 99.6% must not read as a full 100%, which
				-- on a quota means writes are already failing.
				local pct = math.floor(ratio * 100)
				if pct < 0   then pct = 0   end
				if pct > 100 then pct = 100 end
				pct_s   = string.format('%-4s', string.format('%d%%', pct))
				alloc_s = string.format('%4s', ds_human(limit))
				zone    = ds_zone_for_pct(pct)
			end
			-- else: no quota AND no refquota -> stays unknown, never invents
			-- a denominator from pool-wide free space.
		end
		-- else: dataset absent (not provisioned yet) -> stays unknown

		ds_pct[d.key], ds_alloc[d.key], ds_zone[d.key] = pct_s, alloc_s, zone
	end
end

-- /proc/net/{tcp,udp} address fields are 8 hex chars = a raw 32-bit word,
-- printed as it sits in memory (little-endian on x86) -- so byte-swap it to
-- get the dotted-quad. "0100007F" -> bytes 01 00 00 7F -> reversed -> 127.0.0.1.
local function hexip4(h)
	return string.format('%d.%d.%d.%d',
		tonumber(h:sub(7, 8), 16), tonumber(h:sub(5, 6), 16),
		tonumber(h:sub(3, 4), 16), tonumber(h:sub(1, 2), 16))
end

-- /proc/net/{tcp6,udp6} address is 32 hex chars = four of the same
-- little-endian 32-bit words back to back, in network order across words.
-- Decode to 16 raw bytes; the byte-swap-per-word is the same trick as hexip4.
local function hexip6bytes(h)
	local b = {}
	for w = 0, 3 do
		local word = h:sub(w * 8 + 1, w * 8 + 8)
		b[#b + 1] = tonumber(word:sub(7, 8), 16)
		b[#b + 1] = tonumber(word:sub(5, 6), 16)
		b[#b + 1] = tonumber(word:sub(3, 4), 16)
		b[#b + 1] = tonumber(word:sub(1, 2), 16)
	end
	return b
end

-- This LAN is IPv4-only in practice (see the hardening notes), so the
-- v6 case that actually matters is a dual-stack socket showing a v4 peer as
-- an IPv4-mapped address (::ffff:a.b.c.d) -- unwrap that to plain dotted-quad.
-- A genuine native-v6 peer (not expected here) is RFC5952-compressed -- the
-- longest run of zero hextets collapses to '::' -- so a row stays short enough
-- for the panel column (2001:db8:0:0:0:0:0:10 -> 2001:db8::10).
local function fmt_v6(b)
	local mapped = b[11] == 255 and b[12] == 255
	if mapped then
		for i = 1, 10 do if b[i] ~= 0 then mapped = false break end end
	end
	if mapped then
		return string.format('%d.%d.%d.%d', b[13], b[14], b[15], b[16])
	end
	local hextets = {}
	for i = 1, 16, 2 do hextets[#hextets + 1] = b[i] * 256 + b[i + 1] end

	-- Find the longest run of consecutive zero hextets (>=2, per RFC5952) to
	-- replace with '::'. Ties resolve to the leftmost run, also per RFC5952.
	local best_start, best_len, run_start, run_len = nil, 0, nil, 0
	for i = 1, 8 do
		if hextets[i] == 0 then
			if not run_start then run_start, run_len = i, 0 end
			run_len = run_len + 1
			if run_len > best_len then best_start, best_len = run_start, run_len end
		else
			run_start, run_len = nil, 0
		end
	end

	local parts = {}
	for i = 1, 8 do parts[i] = string.format('%x', hextets[i]) end
	if best_len >= 2 then
		local head = table.concat(parts, ':', 1, best_start - 1)
		local tail = table.concat(parts, ':', best_start + best_len, 8)
		return head .. '::' .. tail          -- '::' with empty head/tail collapses the ends correctly
	end
	return table.concat(parts, ':')
end

-- "hexaddr:hexport" -> ip string, port number. nil, nil on a malformed field.
local function decode_addr(s, v6)
	local h, p = s:match('^(%x+):(%x+)$')
	if not h then return nil end
	local port = tonumber(p, 16)
	local ip = v6 and fmt_v6(hexip6bytes(h)) or hexip4(h)
	return ip, port
end

-- Read one /proc/net/{tcp,tcp6,udp,udp6} table, skipping its header line.
-- Only the three columns actually used (local/remote address:port, state)
-- are captured. Missing file (e.g. IPv6 disabled) -> empty, not an error.
local function read_proc_net(path)
	local rows = {}
	local f = io.open(path, 'r')
	if not f then return rows end
	local first = true
	for line in f:lines() do
		if first then
			first = false
		else
			local laddr, raddr, st = line:match('^%s*%S+%s+(%S+)%s+(%S+)%s+(%S+)')
			if laddr then rows[#rows + 1] = { laddr = laddr, raddr = raddr, st = st } end
		end
	end
	f:close()
	return rows
end

-- A zero remote address (any hex-digit-length all-'0' address:port) means
-- "no peer" -- true for a plain LISTEN/bound socket, on either v4 or v6.
local function no_peer(raddr) return raddr:match('^0+:0+$') ~= nil end

-- Category priority is the PRIMARY sort key (see CONN_CAT_PRIORITY above) so
-- an unknown/red row always survives the CONN_MAX_ROWS truncation ahead of
-- ordinary trusted traffic; the old proto+addr key is now only the tiebreak
-- within a category, kept for the same reason it existed before -- a stable,
-- deterministic order so rows don't jitter tick to tick.
local function conn_sort_key(e)
	local pri = CONN_CAT_PRIORITY[e.cat] or 0
	return string.format('%d', pri) .. e.proto .. string.format('%05d', e.lport) .. e.raddr .. string.format('%05d', e.rport)
end

-- ---- Connection whitelist: parse, CIDR match, classify -------------------

-- "a.b.c.d" or "a.b.c.d/n" -> { v6=false, net=<uint32>, bits=n }. nil on junk.
-- net is in network order (a<<24|b<<16|c<<8|d) to match raw_addr's v4 value.
local function parse_cidr4(s)
	local ip, bits = s:match('^(%d+%.%d+%.%d+%.%d+)/(%d+)$')
	if not ip then ip, bits = s:match('^(%d+%.%d+%.%d+%.%d+)$'), '32' end
	if not ip then return nil end
	bits = tonumber(bits)
	if not bits or bits < 0 or bits > 32 then return nil end
	local o1, o2, o3, o4 = ip:match('^(%d+)%.(%d+)%.(%d+)%.(%d+)$')
	o1, o2, o3, o4 = tonumber(o1), tonumber(o2), tonumber(o3), tonumber(o4)
	if o1 > 255 or o2 > 255 or o3 > 255 or o4 > 255 then return nil end
	return { v6 = false, net = ((o1 * 256 + o2) * 256 + o3) * 256 + o4, bits = bits }
end

-- A v6 address string (with optional one '::' run) -> 16 network-order bytes.
-- Embedded-v4 tail (::ffff:1.2.3.4) is not handled here -- write those as hex
-- in the whitelist; the LAN is v4-only in practice so it is a non-case.
local function parse_v6_addr(s)
	local function hextets(part)
		local t = {}
		if not part or part == '' then return t end
		for h in part:gmatch('[^:]+') do
			local n = tonumber(h, 16)
			if not n or n < 0 or n > 0xffff then return nil end
			t[#t + 1] = n
		end
		return t
	end
	local dc = s:find('::', 1, true)
	local groups
	if dc then
		local h = hextets(s:sub(1, dc - 1))
		local t = hextets(s:sub(dc + 2))
		if not h or not t or (#h + #t) > 8 then return nil end
		groups = {}
		for i = 1, #h do groups[i] = h[i] end
		for i = #h + 1, 8 - #t do groups[i] = 0 end        -- the '::' zero fill
		for i = 1, #t do groups[8 - #t + i] = t[i] end
	else
		groups = hextets(s)
		if not groups or #groups ~= 8 then return nil end
	end
	local bytes = {}
	for i = 1, 8 do
		bytes[#bytes + 1] = math.floor(groups[i] / 256)
		bytes[#bytes + 1] = groups[i] % 256
	end
	return bytes
end

local function parse_cidr6(s)
	local addr, bits = s:match('^(.-)/(%d+)$')
	if not addr then addr, bits = s, '128' end
	bits = tonumber(bits)
	if not bits or bits < 0 or bits > 128 then return nil end
	local bytes = parse_v6_addr(addr)
	if not bytes then return nil end
	return { v6 = true, bytes = bytes, bits = bits }
end

local function parse_cidr(s)
	if s:find(':', 1, true) then return parse_cidr6(s) end
	return parse_cidr4(s)
end

-- v4 membership without bitwise ops (Lua 5.1 has none): drop the low (32-bits)
-- bits off both sides by an integer right-shift (divide + floor) and compare.
local function in_cidr4(ip, rule)
	if rule.bits == 0 then return true end
	local shift = 2 ^ (32 - rule.bits)
	return math.floor(ip / shift) == math.floor(rule.net / shift)
end

-- v6 membership: whole leading bytes must be equal, then the partial byte's
-- high `rem` bits.
local function in_cidr6(bytes, rule)
	local full = math.floor(rule.bits / 8)
	for i = 1, full do
		if bytes[i] ~= rule.bytes[i] then return false end
	end
	local rem = rule.bits % 8
	if rem > 0 then
		local shift = 2 ^ (8 - rem)
		if math.floor(bytes[full + 1] / shift) ~= math.floor(rule.bytes[full + 1] / shift) then
			return false
		end
	end
	return true
end

-- Raw REMOTE address for CIDR matching, from a "hexaddr:hexport" field. Returns
-- 'v4', <uint32>  or  'v6', <16 bytes>. A v4-mapped v6 address (::ffff:a.b.c.d)
-- comes back as v4 -- same unwrap fmt_v6 does for display -- so a v4 CIDR rule
-- matches it. The per-field byte order matches hexip4/hexip6bytes (little-endian
-- 32-bit words in /proc/net), rebuilt here into network order.
local function raw_addr(hexaddr, v6)
	local h = hexaddr:match('^(%x+):%x+$')
	if not h then return nil end
	if not v6 then
		local a, b = tonumber(h:sub(7, 8), 16), tonumber(h:sub(5, 6), 16)
		local c, d = tonumber(h:sub(3, 4), 16), tonumber(h:sub(1, 2), 16)
		return 'v4', ((a * 256 + b) * 256 + c) * 256 + d
	end
	local bytes = hexip6bytes(h)
	local mapped = bytes[11] == 255 and bytes[12] == 255
	if mapped then
		for i = 1, 10 do if bytes[i] ~= 0 then mapped = false break end end
	end
	if mapped then
		return 'v4', ((bytes[13] * 256 + bytes[14]) * 256 + bytes[15]) * 256 + bytes[16]
	end
	return 'v6', bytes
end

-- Re-read the hand-edited whitelist into conn_rules. One rule per line, fields
-- are key=value (any order, whitespace-separated); '#' starts a comment; blank
-- lines skipped. Keys: cat (required; name from CONN_CAT_IDS), cidr, lport,
-- rport, proto (T/U). A line with an unknown key or unparseable value is
-- dropped whole rather than half-applied. Missing file -> no rules (all
-- connections read as unknown), never an error.
local function parse_conn_whitelist()
	local rules = {}
	local f = io.open(CONN_WHITELIST, 'r')
	if not f then conn_rules = rules; return end
	for line in f:lines() do
		line = line:gsub('#.*$', ''):match('^%s*(.-)%s*$')
		if line ~= '' then
			local rule, bad = {}, false
			for k, v in line:gmatch('(%w+)=(%S+)') do
				if k == 'cat' then
					local id = CONN_CAT_IDS[v]
					if id then rule.id = id else bad = true end
				elseif k == 'cidr' then
					local c = parse_cidr(v)
					if c then rule.cidr = c else bad = true end
				elseif k == 'lport' then
					local n = tonumber(v); if n then rule.lport = n else bad = true end
				elseif k == 'rport' then
					local n = tonumber(v); if n then rule.rport = n else bad = true end
				elseif k == 'proto' then
					v = v:upper()
					if v == 'T' or v == 'U' then rule.proto = v else bad = true end
				else
					bad = true   -- unknown key: reject the whole line, don't silently ignore
				end
			end
			if rule.id and not bad then rules[#rules + 1] = rule end
		end
	end
	f:close()
	conn_rules = rules
end

-- Category id for one connection entry: the highest-specificity matching rule
-- wins (CIDR prefix bits dominate, then each port, then proto), file order
-- breaking ties. A rule matches only if EVERY field it specifies matches; an
-- omitted field is a wildcard. No match -> 0 (unknown).
local function classify_conn(e)
	local best_id, best_score = 0, -1
	for _, rule in ipairs(conn_rules) do
		local ok = true
		if rule.proto and rule.proto ~= e.proto then ok = false end
		if ok and rule.lport and rule.lport ~= e.lport then ok = false end
		if ok and rule.rport and rule.rport ~= e.rport then ok = false end
		if ok and rule.cidr then
			if rule.cidr.v6 then
				ok = (e.rfam == 'v6') and in_cidr6(e.rip6, rule.cidr)
			else
				ok = (e.rfam == 'v4') and in_cidr4(e.rip4, rule.cidr)
			end
		end
		if ok then
			local score = 0
			if rule.cidr then score = score + rule.cidr.bits * 100 end
			if rule.lport then score = score + 10 end
			if rule.rport then score = score + 10 end
			if rule.proto then score = score + 1 end
			if score > best_score then best_score, best_id = score, rule.id end
		end
	end
	return best_id
end

-- One pass to collect every row (TCP+UDP, v4+v6), one pass to build the
-- listening-port sets, one pass to build the active in/out lists against
-- those sets -- three passes over an in-memory table, not three file reads.
local function sample_conns()
	-- Re-read at most every GATE_INTERVAL, so a hand edit goes live within
	-- 10 s. BUG-067a clamp as in sample_zpool.
	local now = poll_now()
	if now < GATE.whitelist then GATE.whitelist = now end
	if now - GATE.whitelist >= GATE_INTERVAL then
		GATE.whitelist = now
		parse_conn_whitelist()
	end

	local raw = {}
	for _, spec in ipairs(PROC_NET_FILES) do
		for _, r in ipairs(read_proc_net(spec.path)) do
			raw[#raw + 1] = { proto = spec.proto, v6 = spec.v6, laddr = r.laddr, raddr = r.raddr, st = r.st }
		end
	end

	local listen = { T = {}, U = {} }
	for _, r in ipairs(raw) do
		local _, lport = decode_addr(r.laddr, r.v6)
		if lport then
			if r.proto == 'T' and r.st == '0A' then listen.T[lport] = true
			elseif r.proto == 'U' and no_peer(r.raddr) then listen.U[lport] = true end
		end
	end

	local inn, out = {}, {}
	for _, r in ipairs(raw) do
		local active = (r.proto == 'T') and (r.st == '01') or (r.proto == 'U' and not no_peer(r.raddr))
		if active then
			local _, lport = decode_addr(r.laddr, r.v6)
			local raddr, rport = decode_addr(r.raddr, r.v6)
			if lport and rport then
				local entry = { proto = r.proto, lport = lport, raddr = raddr, rport = rport }
				local rfam, rval = raw_addr(r.raddr, r.v6)
				entry.rfam = rfam
				if rfam == 'v4' then entry.rip4 = rval elseif rfam == 'v6' then entry.rip6 = rval end
				entry.cat = classify_conn(entry)
				local bucket = listen[r.proto][lport] and inn or out
				bucket[#bucket + 1] = entry
			end
		end
	end

	table.sort(inn, function(a, b) return conn_sort_key(a) < conn_sort_key(b) end)
	table.sort(out, function(a, b) return conn_sort_key(a) < conn_sort_key(b) end)

	conn_in, conn_out = inn, out
	conn_in_count, conn_out_count = #inn, #out
end

-- Pool diskio: block-layer sector counters from /sys/block/<dev>/stat, summed
-- across the spinning pool disks. This is a kernel counter read, not an ATA
-- register read -- it never touches the drive and cannot wake or reset a
-- spin-down timer (see SPIN-DOWN SAFETY in nas-feed-smart), so it is
-- sampled every tick, not gated by HDD_INTERVAL/HDD_STANDBY_GATE.
local diskio_prev    = {}   -- key -> { rd = sectors, wr = sectors, t = mono_now() }
local pool_read_bps  = 0    -- bytes/s, NOT KB -- keeps sub-KB resolution so an
local pool_write_bps = 0    -- idle pool doesn't floor to 0; lua_graph's -t flag
                             -- autoscales the graph ceiling to whatever's current,
                             -- same as diskiograph/cpugraph, so raw bytes here
                             -- read fine whether the pool is doing B/s or MB/s.

-- Seconds since boot to 1/100 s, for a rate's divisor. os.time() is whole
-- seconds, so on a 2 s tick a delta reads 1, 2 or 3 and one sample could be
-- 2x or 0.67x the real rate. Unreadable or unparsable falls back to
-- poll_now(). NAS_POLL_UPTIME (a file path) is the test seam.
local function mono_now()
	local line = read_line(os.getenv('NAS_POLL_UPTIME') or '/proc/uptime')
	local t = line and tonumber(line:match('^(%d+%.?%d*)'))
	return t or poll_now()
end

local function block_stat_path(key)
	local dev = nodes[key]
	return dev and ((os.getenv('NAS_SYS_BLOCK') or '/sys/block') .. '/' ..
	                dev:match('([^/]+)$') .. '/stat')
end

-- /sys/block/<dev>/stat fields (space-padded, all whole numbers): reads
-- completed, reads merged, sectors read, ms reading, writes completed,
-- writes merged, sectors written, ... -- sectors are always 512 bytes
-- regardless of the drive's physical sector size (kernel convention).
local function sample_diskio()
	local now = mono_now()
	local rd_sum, wr_sum, dt = 0, 0, nil

	for key in pairs(SPINNING) do
		local path = block_stat_path(key)
		local line = path and read_line(path)
		if line then
			local fields = {}
			for v in line:gmatch('%d+') do fields[#fields + 1] = tonumber(v) end
			local rd_sectors, wr_sectors = fields[3], fields[7]
			if rd_sectors and wr_sectors then
				local prev_e = diskio_prev[key]
				if prev_e then
					local d = now - prev_e.t
					if d > 0 then
						dt = d
						rd_sum = rd_sum + math.max(0, rd_sectors - prev_e.rd)
						wr_sum = wr_sum + math.max(0, wr_sectors - prev_e.wr)
					end
				end
				diskio_prev[key] = { rd = rd_sectors, wr = wr_sectors, t = now }
			end
		end
	end

	if dt and dt > 0 then
		pool_read_bps  = math.floor(rd_sum * 512 / dt + 0.5)
		pool_write_bps = math.floor(wr_sum * 512 / dt + 0.5)
	end
end

-- Atomic temp+rename write of the ack watermark, in save_events_ack's own
-- on-disk format ('sec.nnnnnnnnn', symmetric with parse_ts/load_events_ack).
-- Called ONLY on clear. Returns true/false so the caller can leave the clear
-- flag + count untouched on failure (a clear that didn't persist must not
-- appear to have taken).
local function save_events_ack(sec, nsec)
	local tmp = EVENTS_STATE_FILE .. '.tmp'
	local f = io.open(tmp, 'w')
	if not f then return false end
	local ok = f:write(string.format('%d.%09d\n', sec, nsec))
	f:close()
	if not ok then os.remove(tmp); return false end   -- don't leave an orphan .tmp on write failure
	return os.rename(tmp, EVENTS_STATE_FILE) and true or false
end

-- Publish the resolved zone for `nas-maint ack` to read -- liveness logic
-- stays in ONE place (this file); the command is a dumb reader. Atomic temp+rename,
-- same dir as EVENTS_STATUS_FILE so the rename is not a cross-device copy.
-- Called once per EVENTS_INTERVAL scan (~30s), not every conky tick.
local function publish_status(zone)
	local tmp = EVENTS_STATUS_FILE .. '.tmp'
	local f = io.open(tmp, 'w')
	if not f then return end
	f:write(tostring(zone) .. '\n')
	f:close()
	os.rename(tmp, EVENTS_STATUS_FILE)
end

-- Health-events scan: unread-log count + multi-feeder liveness + live active
-- levels -> resolved zone (precedence B) -> publish status -> service any
-- pending clear request. Gated by EVENTS_INTERVAL. See EVENTS_COUNTER_PLAN.md
-- "sample_events()" for the full case-by-case rationale; this is a verbatim
-- implementation of that section.
local function sample_events()
	local now = poll_now()
	if now < events_last then events_last = now end   -- BUG-067a clamp, see sample_zpool
	if now - events_last < EVENTS_INTERVAL then return end
	events_last = now

	-- Liveness + live active level, per feeder. A torn/missing read on either
	-- file keeps the last good value (hb_last/active_last) rather than
	-- flipping grey on one bad read. alive requires EVERY expected feeder
	-- fresh; a never-created heartbeat (feeder never started) counts as
	-- stale. active_sev only draws from feeders whose OWN heartbeat is fresh
	-- -- a stale feeder's active file is untrusted and excluded.
	local alive = next(EXPECTED_FEEDERS) ~= nil
	local active_sev = 0
	for name, max_age in pairs(EXPECTED_FEEDERS) do
		local hb = tonumber(read_line(HB_DIR .. '/' .. name))
		if hb then hb_last[name] = hb end

		local act = tonumber(read_line(ACTIVE_DIR .. '/' .. name))
		if act then
			act = math.floor(act)              -- integer levels only; a stray fractional can't leak through as a bogus zone
			if act < 0 then act = 0 end
			if act > 3 then act = 3 end
			active_last[name] = act
		end

		local fresh = hb_last[name] and (now - hb_last[name]) <= max_age
		if not fresh then alive = false end
		if fresh then
			local a = active_last[name] or 0
			if a > active_sev then active_sev = a end
		end
	end

	-- Read the log with errno. Done regardless of `alive` -- a logged alarm
	-- must surface even if a feeder is down. Absent (errno 2 / ENOENT)
	-- classifies as readable-empty, NOT unreadable-grey. Any other open
	-- failure (permission/I-O) is genuinely unreadable -> HOLD events_unacked.
	local readable, count, max_sev = true, 0, 0
	local f, errmsg, errno = io.open(EVENTS_LOG, 'r')
	if not f then
		if not (errno == 2 or (errmsg and errmsg:find('[Nn]o such file'))) then
			readable = false
		end
		-- else: absent log -- readable stays true, count stays 0
	else
		-- Tail-cap the read so a runaway log can't stall the single-threaded
		-- render. seek('end') leaves the cursor at EOF -- rewind to 0 in the
		-- untruncated case, or *a would read "" and count as 0 on every small
		-- log.
		local size = f:seek('end')
		if size > EVENTS_READ_CAP then
			f:seek('set', size - EVENTS_READ_CAP)
			f:read('*l')   -- discard the partial line the seek landed inside
		else
			f:seek('set', 0)
		end
		local chunk = f:read('*a') or ''
		f:close()

		-- Only newline-terminated lines are parsed -- an in-flight final
		-- write (no trailing \n yet) is dropped whole, never partially
		-- parsed. Only field 1 (ts) is required; a bad/missing severity
		-- clamps rather than skipping the line.
		for line in chunk:gmatch('([^\n]*)\n') do
			local fields = {}
			for field in (line .. '\t'):gmatch('([^\t]*)\t') do
				fields[#fields + 1] = field
				if #fields >= 2 then break end
			end
			local lts = parse_ts(fields[1])
			if lts and ts_gt(lts, events_ack) then
				count = count + 1
				local sev = tonumber(fields[2])
				if not sev then
					sev = 3
				else
					sev = math.floor(sev)          -- integer severity only; clamp a fractional to a real tier
					if sev < 1 then sev = 1 end
					if sev > 3 then sev = 3 end
				end
				if sev > max_sev then max_sev = sev end
			end
		end
	end

	-- Resolve zone (precedence B -- a known alarm, logged or live, is NEVER
	-- masked by grey and NEVER cleared to green by an ack).
	local colored = (count > 0) and max_sev or 0
	if active_sev > colored then colored = active_sev end

	if colored > 0 then
		events_zone = colored
		if readable then events_unacked = count end   -- else HOLD
	elseif not readable then
		events_zone = -1
	else
		events_unacked = 0
		events_zone = alive and 0 or -1
	end

	-- Clear flag -- gated on readable (NOT alive; acking readable events is
	-- always safe). The flag's CONTENT is the ack target (request wall-clock
	-- ts stamped by `nas-maint ack`), so the watermark can never reach forward
	-- over events appended later, even during an unreadable window while the
	-- flag sits pending.
	if readable then
		local flagf = io.open(EVENTS_CLEAR_FLAG, 'r')
		if flagf then
			local content = flagf:read('*a')
			flagf:close()
			local target = parse_ts(content)
			if not target then
				-- Unparseable/empty flag (only by bypassing `nas-maint
				-- ack`, i.e. a hand-poked raw flag) -> discard, no ack.
				-- Safe no-op.
				os.remove(EVENTS_CLEAR_FLAG)
			elseif ts_gt(target, events_ack) then
				local ok = save_events_ack(target.sec, target.nsec)
				if ok then
					events_ack = target
					os.remove(EVENTS_CLEAR_FLAG)
					events_unacked = 0
					-- Re-resolve post-ack zone the same way: a still-live
					-- condition keeps the panel colored instead of
					-- false-greening.
					events_zone = (active_sev > 0) and active_sev or (alive and 0 or -1)
				end
				-- else: save failed -- leave flag + ack + count, retry next tick
			else
				-- target not newer than events_ack (monotonic guard against
				-- a backward clock step) -- nothing to ack, drop the flag.
				os.remove(EVENTS_CLEAR_FLAG)
			end
		end
	end
	-- else: not readable -- leave flag pending; its stamped target is
	-- preserved, so the eventual ack still stops at request time.

	publish_status(events_zone)
end

-- Pool-state annunciator reader -- see POOL_STATE_PLAN.md "poll.lua reader".
-- Runs every tick, no interval gate: this is one open/read/close of a ~30-byte
-- file that is permanently in page cache (the feeder writes it once per 60s
-- beat, so this re-reads ~30x per write) -- cheaper than the constant/timer/
-- branch a gate would cost, and it avoids a second cadence that could drift
-- out of step with the feeder. No fork, no ZFS call, nothing that can touch
-- or wake a drive.
--
-- Any missing/unreadable/malformed/stale/unrecognized input resolves straight
-- to POOL_STATE_UNKNOWN -- never held over from a previous good read (unlike
-- the temp/events state, this token is small enough that a direct fallback is
-- simpler and the plan calls for it explicitly). Parsing accepts key=value
-- lines in any order and ignores unknown keys, so a future feeder field
-- (e.g. Phase 4's pct=) never breaks this reader.
local function sample_pool_state()
	local word, sub, zone = POOL_STATE_UNKNOWN.word, POOL_STATE_UNKNOWN.sub, POOL_STATE_UNKNOWN.zone

	local f = io.open(POOL_STATE_FILE, 'r')
	if f then
		local content = f:read('*a') or ''
		f:close()

		local ts, state, pct
		for line in content:gmatch('[^\r\n]+') do
			local k, v = line:match('^(%S-)=(%S*)$')
			if     k == 'ts'    then ts    = v
			elseif k == 'state' then state = v
			elseif k == 'pct'   then pct   = v end
		end

		local ts_n = ts and tonumber(ts)
		if ts_n then
			-- Age is now - ts; only a POSITIVE age counts as stale. A ts in the
			-- future (clock skew) yields a negative age and reads as fresh --
			-- the feeder wrote it, so the token is real. Do not abs() this.
			local age = poll_now() - ts_n
			if age <= EXPECTED_FEEDERS.zpool then
				local entry = state and POOL_STATE_MAP[state]
				if entry then
					word, sub, zone = entry.word, entry.sub, entry.zone

					-- Phase 4: pct is advisory -- absent, malformed, or out of
					-- 0-100 must fall back to the static `sub` above, never
					-- blank the element or touch word/zone. Pattern-match
					-- first (rejects "", "abc", "-5") before tonumber, so a
					-- non-numeric or signed string can't slip through.
					-- POOL_STATE_PCT_SUB only has scrub/resilver keys, so
					-- this is also the reader's independent gate: any other
					-- token (including "paused", which the feeder itself
					-- never attaches a pct to) leaves fmt nil and sub
					-- unchanged.
					local fmt = POOL_STATE_PCT_SUB[state]
					if fmt and pct and pct:match('^%d+$') then
						local pct_n = tonumber(pct)
						-- zpool-scrub(8): on a live pool a scrub "can progress
						-- slightly beyond 100% completion". Clamp a plausible
						-- overshoot to 100 so the number stays on screen at the
						-- very end of a scan instead of vanishing back to the
						-- static message. A wildly out-of-range value is file
						-- corruption rather than overshoot -- reject it and let
						-- the static message stand.
						if pct_n and pct_n >= 0 and pct_n <= PCT_OVERSHOOT_MAX then
							if pct_n > 100 then pct_n = 100 end
							sub = string.format(fmt, pct_n)
						end
					end
				end
				-- else: ts fresh but state missing/unrecognized -> stays unknown
			end
			-- else: stale -> stays unknown
		end
		-- else: missing/non-numeric ts -> stays unknown
	end
	-- else: file missing/unreadable -> stays unknown

	pool_state_word, pool_state_sub, pool_state_zone = word, sub, zone
end

-- Independent threshold function for the scrub counter -- MUST NOT be shared
-- with the dskchk counter (Phase 2), which tracks a different schedule
-- (quarterly). Rescaled 2026-07-20 for the MONTHLY scrub cadence
-- (MAINTENANCE_SPEC.md; scrub was weekly, now 1st-Sunday monthly).
-- MAINT_COUNTER_PLAN.md "Colour": zone 0 = 0-30d, 1 = 31-45d, 2 = 46-60d, 3 = 61d+.
local function maint_scrub_zone_for_days(days)
	if days >= 61 then return 3 end
	if days >= 46 then return 2 end
	if days >= 31 then return 1 end
	return 0
end

-- Maintenance scrub counter reader -- see MAINT_COUNTER_PLAN.md "Published
-- state" / "Display". Runs every tick, no interval gate: one open/read/close
-- of a ~30-byte file the feeder writes at most once an hour, so it is
-- permanently in page cache -- same reasoning as sample_pool_state() just
-- above. No fork, no ZFS call, nothing that can touch or wake a drive.
--
-- Missing file, missing `scrub_ts` field, or an unparseable value all
-- resolve to N/A / -1 -- they need not be distinguishable from each other,
-- only from a real count (plan's "Published state"). Deliberately does NOT
-- look at the file's `ts` field at all: that field is diagnostics-only here,
-- and gating display on it is exactly the mistake the plan calls out under
-- "Do NOT apply a staleness gate" -- a valid stored epoch must render its
-- day count no matter how old the writer's last beat was.
local function sample_maint_scrub()
	local text, zone = 'N/A', -1

	local f = io.open(MAINT_SCRUB_FILE, 'r')
	if f then
		local content = f:read('*a') or ''
		f:close()

		local scrub_ts
		for line in content:gmatch('[^\r\n]+') do
			local k, v = line:match('^(%S-)=(%S*)$')
			if k == 'scrub_ts' then scrub_ts = v end
		end

		local ts_n = scrub_ts and tonumber(scrub_ts)
		if ts_n then
			-- Floor, not round -- a scrub 23h ago must read 0d, never 1d.
			-- Clamp negative (future scrub_ts / clock skew) to 0, never a
			-- negative day count. No upper clamp -- a long-neglected pool is
			-- meant to look uncomfortable.
			local days = math.floor((poll_now() - ts_n) / 86400)
			if days < 0 then days = 0 end
			text = tostring(days) .. 'd'
			zone = maint_scrub_zone_for_days(days)
		end
		-- else: scrub_ts absent/empty/non-numeric -> stays N/A, -1
	end
	-- else: file missing/unreadable -> stays N/A, -1

	maint_scrub_text, maint_scrub_zone = text, zone
end

-- Phase 2 checklist #4: independent threshold function for the dskchk
-- counter -- MUST NOT share the scrub scale above (different cadence:
-- quarterly, not monthly). MAINT_COUNTER_PLAN.md "Colour":
-- zone 0 = 0-91d, 1 = 92-105d, 2 = 106-120d, 3 = 121d+.
local function maint_dskchk_zone_for_days(days)
	if days >= 121 then return 3 end
	if days >= 106 then return 2 end
	if days >= 92  then return 1 end
	return 0
end

-- Phase 2 checklist #2/#3/#5/#6/#8: Last-DskChk counter reader -- see
-- MAINT_COUNTER_PLAN.md "Which of the drives?" / "Published state" /
-- "Display". Runs every tick, no interval gate (checklist #2 -- the hourly
-- gate on the scrub reader is a FEEDER-side rule for `zpool history`, not a
-- reader rule; this is a small file read, same reasoning as
-- sample_maint_scrub() above). No fork, no SMART call, nothing that can
-- touch or wake a drive.
--
-- dskchk_cov is the authority (checklist #5/#6) -- poll.lua never infers
-- coverage from dskchk_ts alone, because `full` vs `partial` vs `none` are
-- three genuinely different states the feeder alone can distinguish (it
-- owns the drive list; this file receives one epoch or none):
--   full    + dskchk_ts present -> "<n>d", zone from the threshold table
--   partial (dskchk_ts omitted) -> "NEW", zone 3 (red) -- some drives
--                                   recorded, at least one is not
--   none    (dskchk_ts omitted) -> "N/A", zone -1 (grey) -- nothing ever
--                                   recorded (bootstrap state)
--   full but dskchk_ts MISSING  -> "N/A", zone -1 -- contradictory input
--                                   (checklist #6) must not fabricate a
--                                   count; never trust `full` alone.
--   field absent/unparseable/file missing -> "N/A", zone -1 -- safe default
-- Deliberately does NOT gate on the file's `ts` field, same as scrub: a
-- valid stored dskchk_ts must render its day count no matter how old the
-- writer's last beat was (MAINT_COUNTER_PLAN.md "Do NOT apply a staleness
-- gate").
local function sample_maint_dskchk()
	local text, zone = 'N/A', -1

	local f = io.open(MAINT_DSKCHK_FILE, 'r')
	if f then
		local content = f:read('*a') or ''
		f:close()

		local cov, dskchk_ts
		for line in content:gmatch('[^\r\n]+') do
			local k, v = line:match('^(%S-)=(%S*)$')
			if k == 'dskchk_cov' then cov = v end
			if k == 'dskchk_ts'  then dskchk_ts = v end
		end

		if cov == 'partial' then
			text, zone = 'NEW', 3
		elseif cov == 'full' then
			local ts_n = dskchk_ts and tonumber(dskchk_ts)
			if ts_n then
				-- Floor, not round; clamp negative (future ts / clock skew)
				-- to 0; no upper clamp -- same rules as the scrub counter.
				local days = math.floor((poll_now() - ts_n) / 86400)
				if days < 0 then days = 0 end
				text = tostring(days) .. 'd'
				zone = maint_dskchk_zone_for_days(days)
			end
			-- else: cov=full but dskchk_ts missing/unparseable -> stays
			-- N/A, -1 (checklist #6 -- contradictory input, never fabricate
			-- a count from it).
		end
		-- else: cov == 'none', absent, or unrecognised -> stays N/A, -1
	end
	-- else: file missing/unreadable -> stays N/A, -1

	maint_dskchk_text, maint_dskchk_zone = text, zone
end

-- Independent threshold function for the Last-Bckup counter -- MUST NOT be
-- shared with the two above, which track different cadences (monthly scrub,
-- quarterly dskchk). Backup is WEEKLY, so the whole ladder is scaled to a
-- 7-day cycle: green covers one full cycle plus a day of slack, then one
-- band per additional missed cycle. BACKUP_PLAN.md item 6 "Zones":
-- zone 0 = 0-8d, 1 = 9-15d, 2 = 16-22d, 3 = 23d+.
--
-- These numbers are deliberately NOT the ones the Friday staleness checks in
-- BACKUP_PLAN.md use ("Weekly staleness escalation"). This counter is read
-- continuously and needs slack around the cycle boundary; those checks are
-- pinned to one weekday and must have none. Different vantage points, not
-- drift -- expect the panel to sit yellow mid-week with no log line yet.
local function backup_last_zone_for_days(days)
	if days >= 23 then return 3 end
	if days >= 16 then return 2 end
	if days >= 9  then return 1 end
	return 0
end

-- Last-Bckup counter reader (BACKUP_PLAN.md item 6). Same shape as
-- sample_maint_scrub above: every tick, no interval gate, one small
-- cached-file read, no fork and nothing that can touch a drive.
--
-- Deliberately does NOT gate on the file's `ts` field (that field is
-- diagnostics-only, same as in maint-scrub): a valid stored backup_ts must
-- render its day count no matter how long ago the writer last published.
-- Missing file, missing backup_ts, or an unparseable value all resolve to
-- N/A / -1 -- they need not be distinguishable from one another, only from
-- a real count.
local function sample_backup_last()
	local text, zone = 'N/A', -1

	local f = io.open(BACKUP_LAST_FILE, 'r')
	if f then
		local content = f:read('*a') or ''
		f:close()

		local backup_ts
		for line in content:gmatch('[^\r\n]+') do
			local k, v = line:match('^(%S-)=(%S*)$')
			if k == 'backup_ts' then backup_ts = v end
		end

		local ts_n = backup_ts and tonumber(backup_ts)
		if ts_n then
			-- Floor, not round; clamp negative (future backup_ts / clock
			-- skew) to 0; no upper clamp -- same rules as the other two.
			local days = math.floor((poll_now() - ts_n) / 86400)
			if days < 0 then days = 0 end
			text = tostring(days) .. 'd'
			zone = backup_last_zone_for_days(days)
		end
		-- else: backup_ts absent/empty/non-numeric -> stays N/A, -1
	end
	-- else: file missing/unreadable -> stays N/A, -1

	backup_last_text, backup_last_zone = text, zone
end

-- phase -> Half 2 label (TIMER_PLAN.md item 10 -- pinned token, no 'TEST'
-- suffix for scrub, "resolves the width ambiguity").
local MAINT_NEXT_PHASE_LABEL = { short = 'SHORT TEST', scrub = 'SCRUB', long = 'LONG TEST' }

-- Half 1's own day/hour split (Half 1's own rule, separate from Half 2's
-- three-tier split below). Self-heals to NOW on a non-positive delta (past
-- due / clock skew) -- same token/width budget both halves share.
local function maint_next_fmt_idle(delta)
	if delta <= 0 then return 'NOW' end
	if delta < 86400 then
		local h = math.floor(delta / 3600 + 0.5)
		if h >= 24 then return '~1d' end  -- round-then-tier: 24h rounds up into the day tier
		return '~' .. tostring(h) .. 'h'
	end
	return '~' .. tostring(math.floor(delta / 86400 + 0.5)) .. 'd'
end

-- Half 2's three-tier split: <1h minutes, 1h-48h hours, >=48h days -- each
-- boundary inclusive on the coarser side (exactly 1h -> hours, exactly 48h
-- -> days). Round to nearest unit, THEN tier: a value that rounds up to the
-- next tier's floor renders in that tier (60m -> ~1h below; Half 1 does the
-- same at 24h -> ~1d). The 48h -> 2d cutover keeps plain round-to-nearest
-- (accepted cosmetic quirk, see doc). Also covers the overrun self-heal
-- (elapsed > eta_epoch while still active -> NOW, same as Half 1).
local function maint_next_fmt_eta(delta)
	if delta <= 0 then return 'NOW' end
	if delta < 3600 then
		local m = math.floor(delta / 60 + 0.5)
		if m < 1 then m = 1 end   -- avoid a nonsensical "~0m left"
		if m >= 60 then return '~1h left' end  -- round-then-tier: 60m rounds up into the hour tier
		return '~' .. tostring(m) .. 'm left'
	elseif delta < 172800 then
		return '~' .. tostring(math.floor(delta / 3600 + 0.5)) .. 'h left'
	end
	return '~' .. tostring(math.floor(delta / 86400 + 0.5)) .. 'd left'
end

-- Maintenance timer reader -- see TIMER_PLAN.md items 2/4. Runs every tick,
-- no interval gate (same reasoning as sample_maint_scrub/dskchk above: a
-- small file the publisher writes at most once a minute, permanently in
-- page cache). No fork, no ZFS/SMART call -- this file only ever reads
-- what nas-maint/nas-maint-finalize already published (push-not-pull).
--
-- Switch is driven ONLY by the `active=` value (item 2's switch rule),
-- never by field count or which other keys happen to be present.
--
-- Item 4 secondary staleness fallback: an active=1 record older than 5 min
-- is not trusted even though active=1 says so -- this is the ONLY layer
-- that catches a genuine hang (finalize's primary guard never fires,
-- because the process never stops, so it never stops rewriting... except
-- it does stop, that's the hang). NOTE (flagged for the build report,
-- TIMER_PLAN.md does not spell this out): the active form carries no
-- next_epoch/type to "revert to the idle countdown" from, so this reader
-- does not fabricate one from a possibly-hours-stale cached idle read --
-- it falls back to the same neutral "nothing known" default a missing/
-- malformed file gets, consistent with the doc's own neutral-facts /
-- safe-default philosophy (never a confident-looking but unverified
-- countdown). A fresh idle record arrives eventually either way -- the
-- systemd RuntimeMaxSec bound will kill a truly hung run, and finalize
-- (ExecStopPost) always fires on that kill.
--
-- Split into a short lead-in (rendered green by the conf, mirroring the
-- already-verified test line's `${color green}LONG TEST${color} 100% ...`
-- style) and the rest (default colour) -- rather than one combined string,
-- so the conf can colour just the lead-in without a zone getter (this
-- widget has none, by design -- neutral facts only).
local function sample_maint_next()
	local label, body = 'NEXT:', 'N/A'

	local f = io.open(MAINT_NEXT_FILE, 'r')
	if f then
		local content = f:read('*a') or ''
		f:close()

		local kv = {}
		for line in content:gmatch('[^\r\n]+') do
			local k, v = line:match('^(%S-)=(%S*)$')
			if k then kv[k] = v end
		end

		local now = poll_now()
		local ts_n = kv.ts and tonumber(kv.ts)

		if kv.active == '1' then
			if ts_n and (now - ts_n) < 300 then
				local phase_label = MAINT_NEXT_PHASE_LABEL[kv.phase or '']
				if phase_label then
					-- Bounds (BUG-067b): pool-state clamps its pct one function
					-- up; this reader took bare tonumber -- min_pct=-5 rendered
					-- "-5%", a huge eta_epoch rendered "~infh left". Out-of-range
					-- falls to N/A, the same safe default as unreadable.
					local pct_n = kv.min_pct and tonumber(kv.min_pct)
					if pct_n and (pct_n < 0 or pct_n > 100) then pct_n = nil end
					local pct_s = pct_n and (tostring(math.floor(pct_n)) .. '%') or 'N/A'

					local eta_s = 'N/A'
					local eta_n = kv.eta_epoch and tonumber(kv.eta_epoch)
					if eta_n and (eta_n < 0 or eta_n > 4e9) then eta_n = nil end
					if eta_n then eta_s = maint_next_fmt_eta(eta_n - now) end

					label = phase_label
					body = pct_s .. ' ' .. eta_s
				end
				-- else: phase absent/unrecognised -> stays the safe default
			end
			-- else: stale (>=5 min) or missing ts -> stays the safe default
		elseif kv.active == '0' then
			local type_label = (kv.type == 'scrub' and 'SCRUB') or (kv.type == 'long' and 'LONG') or nil
			local next_n = kv.next_epoch and tonumber(kv.next_epoch)
			if type_label and next_n then
				body = type_label .. ' ' .. maint_next_fmt_idle(next_n - now)
			end
			-- else: type/next_epoch absent/unparseable -> stays the safe default
		end
		-- else: active absent or neither '0' nor '1' -> stays the safe default
	end
	-- else: file missing/unreadable -> stays the safe default

	maint_next_label, maint_next_body = label, body
end

-- ===========================================================================
-- Drive-health reader (DRIVE_HEALTH_PLAN.md sections 3 + 4).
--
-- The DATA half of the drive-icon element. Lives here, beside the other
-- sample_* functions and BEFORE conky_poll, because conky_poll cannot see a
-- local declared further down the file. The DRAW half is at the end and only
-- paints from the cache this fills -- section 5.1: eight slots x two files x
-- parse, ~43k times a day, must not happen inside the render thread.
--
-- SLOT MODEL (section 3.4): exactly EIGHT slots, defined by the BAYS map, never
-- by however many rows the state files happen to hold. A slot that does not join
-- greys; a ROW that matches no slot is ignored. That is what makes a `zpool
-- replace` survivable: it emits a `dev:replacing-N` pseudo-device plus BOTH the
-- outgoing and incoming disks -- ten dev rows for eight slots -- and none of the
-- extras match a slot, so nothing shifts. Verified on a throwaway file-backed
-- raidz2, 2026-07-28.
-- ===========================================================================
local DRV_SLOTS       = 8
local DRV_SMART_STATE = STATE_DIR .. '/feed-smart.state'
local DRV_ZPOOL_STATE = STATE_DIR .. '/feed-zpool.state'

local drv_zones  = {}   -- [1..8] -> zone, the only thing the draw half reads
local drv_joined = 0    -- slots successfully joined; observability for T7
for i = 1, DRV_SLOTS do drv_zones[i] = -1 end

-- Freshness comes from the feeders' EXISTING heartbeats -- neither state file
-- needs an inline epoch the way the fan status file does, because both feeders
-- already beat and poll.lua already reads those beats for liveness.
local function drv_hb_fresh(name)
	local line = read_line(HB_DIR .. '/' .. name)
	if not line then return false end
	local epoch = tonumber(line:match('^%s*(%d+)'))
	if not epoch then return false end
	return (poll_now() - epoch) <= (EXPECTED_FEEDERS[name] or 0)
end

local function drv_clamp(v)
	local n = tonumber(v)
	if not n then return nil end
	n = math.floor(n)
	if n < 0 then return 0 end
	if n > 3 then return 3 end
	return n
end

-- Both files are tab-separated with the entity in column 1 and a severity in
-- column 2. `prefix` strips the zpool file`s `dev:` marker; rows that do not
-- carry it (pool/errors/scan/vdev:) simply never match a slot and are ignored.
local function drv_read_state(path, prefix)
	local out = {}
	local f = io.open(path, 'r')
	if not f then return nil end
	for line in f:lines() do
		local ent, sev = line:match('^([^\t]+)\t([^\t]*)')
		if ent and sev then
			if prefix then
				local stripped = ent:match('^' .. prefix .. '(.+)$')
				ent = stripped
			end
			if ent then
				local n = drv_clamp(sev)
				if n then out[ent] = n end
			end
		end
	end
	f:close()
	return out
end

local function sample_drive_health()
	-- At most every GATE_INTERVAL: the feeders write these files every 60 s.
	-- BUG-067a clamp as in sample_zpool.
	local now = poll_now()
	if now < GATE.drive_health then GATE.drive_health = now end
	if now - GATE.drive_health < GATE_INTERVAL then return end
	GATE.drive_health = now

	local smart_ok = drv_hb_fresh('smart')
	local zpool_ok = drv_hb_fresh('zpool')
	local smart = smart_ok and drv_read_state(DRV_SMART_STATE, nil) or nil
	local zpool = zpool_ok and drv_read_state(DRV_ZPOOL_STATE, 'dev:') or nil

	local joined = 0
	for i = 1, DRV_SLOTS do
		local id = DISKS['hdd' .. i]
		local z  = -1
		if smart and zpool and id then
			local a, b = smart[id], zpool[id]
			-- BOTH sources required. A slot present in one file and not the
			-- other is not a healthy drive with partial data, it is a drive
			-- that dropped out of an enumeration -- the replacement case.
			if a and b then
				z = (a > b) and a or b
				joined = joined + 1
			end
		end
		drv_zones[i] = z
	end
	drv_joined = joined
end

-- GUI export feed. Every POLL_JSON_EVERY ticks (60 s at update_interval
-- = 2) one atomic write (temp + rename) of what the exporter (nas-export)
-- cannot get anywhere else: the render epoch, the full classified
-- connection lists, the all-time drive highs, the slot map and the
-- unacked event count. /run/nas-conky is root 0700 (tmpfiles), outside
-- the exported tree; the exporter decides what leaves the box. Written on
-- the first tick too, so a restart does not leave the GUI a minute stale.
-- A run with NAS_STATE_DIR set (the headless suites) writes under it, so
-- a test never replaces the live file.
local POLL_JSON_DIR   = os.getenv('NAS_POLL_JSON_DIR')
	or (os.getenv('NAS_STATE_DIR') and os.getenv('NAS_STATE_DIR') .. '/run')
	or '/run/nas-conky'
local POLL_JSON_EVERY = 30
local POLL_JSON_MAX   = 2000   -- rows per direction, then a "more" count
local poll_json_tick  = 0

local function json_str(s)
	s = tostring(s)
	s = s:gsub('[%c"\\]', function(c)
		if c == '"' then return '\\"' elseif c == '\\' then return '\\\\' end
		return string.format('\\u%04x', c:byte())
	end)
	return '"' .. s .. '"'
end

-- Numbers via %.0f / %.17g: Lua 5.4 %d throws on a float, and NaN or inf
-- is not JSON.
local function json_num(n)
	n = tonumber(n)
	if not n or n ~= n or n == math.huge or n == -math.huge then return 'null' end
	if n == math.floor(n) then return string.format('%.0f', n) end
	return string.format('%.17g', n)
end

local function json_keys(t)
	local keys = {}
	for k in pairs(t) do keys[#keys + 1] = k end
	table.sort(keys)
	return keys
end

local function json_conns(list)
	local parts, n = {}, #list
	for i = 1, math.min(n, POLL_JSON_MAX) do
		local e = list[i]
		parts[i] = '{"proto":' .. json_str(e.proto) .. ',"lport":' .. json_num(e.lport)
			.. ',"raddr":' .. json_str(e.raddr) .. ',"rport":' .. json_num(e.rport)
			.. ',"cat":' .. json_num(e.cat) .. '}'
	end
	return '{"rows":[' .. table.concat(parts, ',') .. '],"more":'
		.. json_num(math.max(0, n - POLL_JSON_MAX)) .. '}'
end

local function write_poll_json(now)
	local out = {}
	out[#out + 1] = '{"ts":' .. json_num(now)
	out[#out + 1] = ',"conn_in":' .. json_conns(conn_in)
	out[#out + 1] = ',"conn_out":' .. json_conns(conn_out)
	local a = {}
	for _, k in ipairs(json_keys(alltime)) do a[#a + 1] = json_str(k) .. ':' .. json_num(alltime[k]) end
	out[#out + 1] = ',"alltime":{' .. table.concat(a, ',') .. '}'
	local d = {}
	for _, k in ipairs(json_keys(DISKS)) do d[#d + 1] = json_str(k) .. ':' .. json_str(DISKS[k]) end
	out[#out + 1] = ',"disks":{' .. table.concat(d, ',') .. '}'
	local b = {}
	for _, k in ipairs(json_keys(BAYS)) do b[#b + 1] = json_str(k) end
	out[#out + 1] = ',"bays":[' .. table.concat(b, ',') .. ']'
	out[#out + 1] = ',"events_unacked":' .. json_num(events_unacked) .. '}\n'
	local path = POLL_JSON_DIR .. '/poll.json'
	local tmp = path .. '.tmp'
	local f = io.open(tmp, 'w')
	if not f then return end   -- dir missing: the exporter reports poll.json unavailable
	local ok = f:write(table.concat(out))
	f:close()
	if ok then os.rename(tmp, path) else os.remove(tmp) end
end

-- Live record for the GUI's Panel tab, written every tick. Defined near the
-- end of this file, after the fan and drive-icon state it reads.
local write_live_json
local live_last_err

-- Called once per conky tick, from the top of conky.text.
function conky_poll()
	if not ready then init() end
	local now = poll_now()

	for key, path in pairs(cores) do
		local t = read_temp(path)
		if t then vals[key] = t; stale[key] = false else stale[key] = true end
	end

	if now < map_last then map_last = now end   -- BUG-067a clamp, see sample_zpool
	if (now - map_last) >= MAP_INTERVAL then
		map_last = now
		map_disks()
	end

	if now < hdd_last then hdd_last = now end   -- BUG-067a clamp, see sample_zpool
	local do_hdd = (now - hdd_last) >= HDD_INTERVAL
	if do_hdd then hdd_last = now end

	for key, dir in pairs(dirs) do
		if do_hdd or not SPINNING[key] then sample(key, dir) end
	end

	sample_usage()
	sample_zpool()
	sample_fs()
	sample_diskio()
	sample_events()
	sample_conns()
	sample_pool_state()
	sample_datasets()
	sample_maint_scrub()
	sample_maint_dskchk()
	sample_backup_last()
	sample_maint_next()
	sample_drive_health()

	poll_json_tick = poll_json_tick - 1
	if poll_json_tick <= 0 then
		poll_json_tick = POLL_JSON_EVERY
		write_poll_json(now)
	end

	-- Last in the tick and guarded: a fault here must never stop the
	-- samplers above or the panel. A changed message is printed once, as
	-- the draw dispatcher does.
	local ok, err = pcall(write_live_json, now)
	if ok then
		live_last_err = nil
	else
		err = tostring(err)
		if live_last_err ~= err then
			live_last_err = err
			print('conky poll.lua: live record failed: ' .. err)
		end
	end
	return ''
end

-- Which set of thresholds a key belongs to.
local function class_of(name)
	if     SPINNING[name]         then return 'hdd'
	elseif name:match('^nvm')     then return 'nvme'
	elseif name:match('^usage')   then return 'usage'
	elseif name:match('^fs')      then return 'fs'
	else                               return 'cputemp'
	end
end

-- Zone of a reading: -1 stale, 0 normal, 1 high, 2 dangerous, 3 exceeded.
-- Conky cannot substitute a variable inside ${color ...} -- it silently renders
-- red instead -- so the config selects the colour with an ${if_match} chain on
-- this number rather than having Lua hand back a hex string.
function conky_zone(name)
	if stale[name] then return -1 end
	local t = vals[name]
	if not t then return 0 end
	local z = ZONES[class_of(name)]
	if t >= z[3] then return 3 end
	if t >= z[2] then return 2 end
	if t >= z[1] then return 1 end
	return 0
end

-- conky's lua_bar needs a number in 0..100.  degC lands on that scale directly,
-- which is what the old `cut -c 2-3` pipelines produced too.
function conky_temp(name)
	return vals[name] or 0
end

function conky_temp_text(name)
	local t = vals[name]
	return t and tostring(t) or '--'
end

-- 1 when the last read failed, i.e. the drive did not answer -- which after
-- spin-down is enabled will mean "asleep".  Feed conky's ${if_match} to dim it.
function conky_temp_stale(name)
	return stale[name] and 1 or 0
end

function conky_temp_alltime(name)
	local t = alltime[name]
	return t and tostring(t) or '--'
end

-- Per-core CPU usage, percent.  Same backing store as the temps, so lua_bar can
-- draw it and conky_zone can colour it from a single source of truth.
function conky_usage(n)
	return vals['usage' .. n] or 0
end

function conky_usage_text(n)
	local v = vals['usage' .. n]
	return v and tostring(v) or '--'
end

-- Percent-full for a filesystem key (fsboot/fsroot/fshome/fsvirt). Same 0..100
-- scale lua_bar expects, same idiom as conky_usage.
function conky_fs_pct(key)
	return vals[key] or 0
end

-- "12.34%" -- Use%, computed from raw 1024-block counts to two decimal places
-- (df's own Capacity column is pre-rounded to a whole percent). "--" if never read.
function conky_fs_pctf(key)
	local r = fsinfo[key]
	if not r or not r.pctf then return '--' end
	return tostring(r.pctf) .. '%'
end

function conky_temp_hottest()
	local hi = 0
	for key in pairs(SPINNING) do
		local t = vals[key]
		if t and t > hi then hi = t end
	end
	return hi
end

function conky_zpool(field)
	return zpool[field] or ''
end

function conky_zpool_bar()
	return zpool.pct
end

-- Zone for the pool-capacity bar (ZONES.pool -- see that entry for the
-- thresholds and the raw-vs-usable denominator note). Drives the conf's
-- ${if_match} chain in the BAR colour vocabulary (grey / default yellow /
-- orange / red / violet), not the counters' text one -- the `Total Pool Usage`
-- string sits ON the bar in green and is deliberately left uncoloured, so the
-- bar itself is the whole indicator.
--
-- Returns a NUMBER on every path, error paths included: an empty or nil return
-- silently takes an ${if_match} chain's first branch, which here is the grey
-- arm, making a broken getter pixel-identical to a stale pool.
function conky_zpool_zone()
	if not zpool.seen or zpool.stale then return -1 end
	local p = zpool.pct
	if type(p) ~= 'number' then return -1 end
	local z = ZONES.pool
	if p >= z[3] then return 3 end
	if p >= z[2] then return 2 end
	if p >= z[1] then return 1 end
	return 0
end

-- Pool aggregate throughput, bytes/s. Drives lua_graph -- same scrolling-
-- history widget as conky's built-in diskiograph_read/write, but fed a sum
-- across all pool disks instead of one block device. Raw bytes (not KB) so
-- the graph's -t autoscale has full resolution from idle up through scrub.
function conky_pool_read_bps()
	return pool_read_bps
end

function conky_pool_write_bps()
	return pool_write_bps
end

-- Same two counters as text, for the yellow labels overlaid on the graphs.
-- Deliberately short (<= 9 chars) -- each shares its graph's 195 px width with
-- a "Read "/"Write " label. Binary units, matching conky's own ${downspeed}
-- convention, abbreviated to one letter for width. Sub-KB stays whole bytes
-- so an idle pool reads 0B/s rather than a misleading 0.0K/s.
local function fmt_rate(bps)
	if bps < 1024 then
		return string.format('%dB/s', bps)
	elseif bps < 1024 * 1024 then
		return string.format('%.1fK/s', bps / 1024)
	elseif bps < 1024 * 1024 * 1024 then
		return string.format('%.1fM/s', bps / (1024 * 1024))
	end
	return string.format('%.2fG/s', bps / (1024 * 1024 * 1024))
end

function conky_pool_read_rate()  return fmt_rate(pool_read_bps)  end
function conky_pool_write_rate() return fmt_rate(pool_write_bps) end

-- Health-events counter getters. Zone/count are resolved in sample_events
-- (precedence B); these are plain reads of that resolved state.
function conky_events_count()  return events_unacked end
function conky_events_zone()   return events_zone end   -- resolved in sample_events (precedence B)
function conky_events_text()   -- display clamp: keep width bounded
	if events_unacked > EVENTS_DISPLAY_CAP then return EVENTS_DISPLAY_CAP .. '+' end
	return tostring(events_unacked)
end

-- Connections list getters. dir is 'in' or 'out'. conky's lua args always
-- arrive as strings, hence tonumber(i) in conn_line.
local function conn_list(dir) return (dir == 'in') and conn_in or conn_out end

function conky_conn_count(dir)
	return (dir == 'in') and conn_in_count or conn_out_count
end

function conky_conn_line(dir, i)
	local e = conn_list(dir)[tonumber(i)]
	if not e then return '' end
	-- A v6 remote address contains ':', so "addr:port" would be ambiguous --
	-- bracket it ([addr]:port) the way a URL authority does. A v4 (or
	-- v4-mapped, rendered dotted-quad) address has no ':' and stays bare.
	local raddr = e.raddr:find(':', 1, true) and ('[' .. e.raddr .. ']') or e.raddr
	return string.format('%s :%-5d %s:%d', e.proto, e.lport, raddr, e.rport)
end

function conky_conn_more(dir)
	local count = (dir == 'in') and conn_in_count or conn_out_count
	if count > CONN_MAX_ROWS then return string.format('+%d more', count - CONN_MAX_ROWS) end
	return ''
end

-- Category id of a row (0 unknown / 1 trusted / 2 mine / 3 internet), for the
-- conf's ${if_match} color chain. 0 for a non-existent row, same as unknown --
-- harmless, that row renders no text anyway.
function conky_conn_cat(dir, i)
	local e = conn_list(dir)[tonumber(i)]
	return e and e.cat or 0
end

-- Pool-state annunciator getters. Resolved in sample_pool_state(); these are
-- plain reads of that resolved state. pool_state_zone must NEVER return ''
-- or nil -- an empty/non-numeric return breaks conky's ${if_match} compare
-- (logs "compare failed", silently takes the if-true branch) which would be
-- indistinguishable from a genuinely stale feeder. Returning a Lua number is
-- correct and is what conky_events_zone already does; conky coerces it.
function conky_pool_state()      return pool_state_word end
function conky_pool_state_sub()  return pool_state_sub  end
function conky_pool_state_zone() return pool_state_zone end

-- Maintenance scrub counter getters (Phase 1). Resolved in
-- sample_maint_scrub(); plain reads of that resolved state.
-- maint_scrub_zone must NEVER return '' or nil -- same contract as
-- conky_pool_state_zone/conky_events_zone: an empty/non-numeric return
-- breaks conky's ${if_match} compare and silently takes the IF-TRUE branch
-- (grey), indistinguishable from a legitimately unknown value
-- (MAINT_COUNTER_PLAN.md "Phase 1 verification", row R9). Returning a Lua
-- number is correct; conky coerces it.
function conky_maint_scrub()      return maint_scrub_text end
function conky_maint_scrub_zone() return maint_scrub_zone end

-- Maintenance dskchk counter getters (Phase 2, checklist #8). Resolved in
-- sample_maint_dskchk(); plain reads of that resolved state. Same
-- never-nil/never-'' contract as conky_maint_scrub_zone above -- an
-- empty/non-numeric return breaks conky's ${if_match} compare and silently
-- takes the IF-TRUE branch (grey), indistinguishable from a legitimately
-- unknown value.
function conky_maint_dskchk()      return maint_dskchk_text end
function conky_maint_dskchk_zone() return maint_dskchk_zone end

-- Last-Bckup counter getters (BACKUP_PLAN.md item 6). Resolved in
-- sample_backup_last(); plain reads of that resolved state. Same
-- never-nil/never-'' contract as the two pairs above.
function conky_backup_last()      return backup_last_text end
function conky_backup_last_zone() return backup_last_zone end

-- Dataset fill getters. `key` is a DATASETS 3-letter key, arriving from conky
-- as a string. All three are pre-padded to a fixed 4 characters in
-- sample_datasets so the row's columns line up in this monospace font
-- regardless of whether a value reads 1%, 61% or 100% -- do NOT trim them.
-- An unknown key returns the same safe unknown values as an unsampled one.
function conky_ds_pct(key)   return ds_pct[key]   or '--  ' end
function conky_ds_alloc(key) return ds_alloc[key] or '  --' end
function conky_ds_zone(key)  return ds_zone[key]  or -1     end

-- Maintenance timer getters (TIMER_PLAN.md). Resolved in
-- sample_maint_next(); plain reads of that resolved state. No zone getter
-- -- see the fields' own declaration comment (neutral-facts-only widget).
function conky_maint_next_label() return maint_next_label end
function conky_maint_next_body()  return maint_next_body  end

-- ===========================================================================
-- Fan indicator (FAN_CONTROL_PLAN.md artifact 4 -- the READER half, shape T7)
--
-- Draws a 5-blade swept-aerofoil axial fan with cairo in the free space below
-- the maintenance timer, coloured by the zone nas-fanctl publishes.
--
-- nas-fanctl DOES NOT EXIST YET, so this renders GREY (service down) and
-- will keep doing so until the daemon lands. That is the correct reading, not
-- a bug -- nothing is controlling pwm7, so nothing should claim to be. This
-- half is read-only: it reads one file under /run and writes nothing, touches
-- no hardware and no state directory.
--
-- Geometry is variant T7 of a set of rendered candidates, then tuned by eye.
-- Placement: move FAN_X / FAN_Y, resize with FAN_SIZE -- but note
-- FAN_Y + FAN_SIZE == 480 == the panel height, so there is no bottom margin
-- and enlarging clips instead of shifting.
-- ===========================================================================
local FAN_X, FAN_Y, FAN_SIZE = 5, 360, 120

local FAN = {
  blades = 5, sweep = 0.85, hmax = 0.40, taper = 0.0,
  ri = 0.20, ro = 0.97, hub = 0.22, curve = 1.6, steps = 40,
}

-- Status file published by nas-fanctl. NAS_RUN_DIR mirrors the seam
-- nas-maint already uses, so a test can point this at a fixture directory
-- without touching /run.
local FAN_STATUS_PATH = (os.getenv('NAS_RUN_DIR') or '/run') .. '/nas-fanctl/status'

-- Grey after 120 s = four missed 30 s fanctl ticks. This constant is
-- poll.lua's OWN -- it is not fanctl's input-staleness (900 s) and not
-- EXPECTED_FEEDERS.smart (1800 s). Three staleness values, three owners, three
-- different questions; see FAN_CONTROL_PLAN.md "Cadence and the status file"
-- before "simplifying" any of them to match another.
local FAN_STALE = 120

-- Zone -> colour. Same ladder as every other element (-1 grey / 0 green /
-- 1 yellow / 2 orange / 3 red), but selected HERE rather than by an
-- ${if_match} chain in the conf: cairo paints, and the conf cannot reach
-- inside a draw hook. Hexes match the conf's color7/color2/color3/color4/color5
-- so this element cannot drift from the rest of the panel's palette.
-- Written as n/255 deliberately: cairo TRUNCATES the float to 8 bits, so a
-- hand-rounded decimal lands a channel short. 0.039 for FF000A's blue gave
-- 0.039*255 = 9.945 -> 9, i.e. the fan painted FF0009 and a --find on the
-- documented hex found nothing. Keep these exact.
local FAN_COLOURS = {
  [-1] = { 153/255, 153/255, 153/255 },   -- 999999  service down
  [0]  = {   0/255, 255/255,   0/255 },   -- 00FF00  floor, 119
  [1]  = { 255/255, 242/255,   0/255 },   -- FFF200  180
  [2]  = { 255/255, 127/255,  39/255 },   -- FF7F27  255
  [3]  = { 255/255,   0/255,  10/255 },   -- FF000A  fault: stall, or blind-at-maximum
}

-- Resolve the zone to paint. NEVER returns nil, never errors out, and never
-- declines to answer: a missing, stale or unparseable status file is -1, which
-- means "the service is down" and is itself a state the operator needs to see.
-- Drawing NOTHING is not an option here -- an absent fan reads as a missing
-- element, not as a down service, so the two states would collapse
-- (FAN_CONTROL_PLAN.md, "Panel visibility").
--
-- Contract, first line: "<epoch> <zone> [anything else]". The epoch is carried
-- INSIDE the file because poll.lua cannot stat -- every staleness check in this
-- file compares an epoch a writer put there (same as the feeder heartbeats).
-- Trailing fields are ignored on purpose, so fanctl can publish pwm/rpm/reason
-- later without breaking this reader.
local function fan_zone()
  local line = read_line(FAN_STATUS_PATH)
  if not line then return -1 end                      -- absent = stopped: RuntimeDirectory went with it

  local epoch, zone = line:match('^%s*(-?%d+)%s+(-?%d+)')
  epoch, zone = tonumber(epoch), tonumber(zone)
  if not epoch or not zone then return -1 end         -- garbage
  if poll_now() - epoch > FAN_STALE then return -1 end -- alive but wedged

  zone = math.floor(zone)                             -- integer levels only
  if zone < -1 then return -1 end
  if zone > 3 then return 3 end
  return zone
end

-- Lazy, guarded require: poll.lua is also loaded in console mode and by
-- console-check.sh, where the cairo bindings may not resolve. A bare
-- top-level require that fails would take the WHOLE file down and blank the
-- panel, so failure here must degrade to "no fan drawn".
local cairo_ok  -- nil = not tried, false = unavailable
local function fan_cairo_ready()
  if cairo_ok ~= nil then return cairo_ok end
  cairo_ok = pcall(require, 'cairo')
  if cairo_ok then pcall(require, 'cairo_xlib') end  -- separate module in conky >= 1.12
  return cairo_ok
end

local function fan_draw(cr, x, y, size, phase)
  local c      = size / 2.0
  local R      = size / 2.0 - 0.5
  local r0, r1 = R * FAN.ri, R * FAN.ro
  local n      = FAN.steps
  local cx, cy = x + c, y + c

  for b = 0, FAN.blades - 1 do
    local a0 = phase + b * 2 * math.pi / FAN.blades
    local function ang(t)  return a0 + FAN.sweep * (t ^ FAN.curve) end
    local function half(t)
      return FAN.hmax * (0.55 + 0.45 * math.sin(math.pi * t)) * (1.0 - FAN.taper * t)
    end

    cairo_new_path(cr)
    for k = 0, n do                       -- leading edge, root -> tip
      local t = k / n
      local r = r0 + (r1 - r0) * t
      local a = ang(t) + half(t)
      local px, py = cx + r * math.cos(a), cy + r * math.sin(a)
      if k == 0 then cairo_move_to(cr, px, py) else cairo_line_to(cr, px, py) end
    end
    -- Rounded tip. MUST be arc_negative: cairo_arc sweeps increasing angle, so
    -- from +half to -half it takes the long way round the circle and every
    -- blade fills the whole disc (seen for real during the render tests).
    cairo_arc_negative(cr, cx, cy, r1, ang(1) + half(1), ang(1) - half(1))
    for k = n, 0, -1 do                   -- trailing edge, tip -> root
      local t = k / n
      local r = r0 + (r1 - r0) * t
      local a = ang(t) - half(t)
      cairo_line_to(cr, cx + r * math.cos(a), cy + r * math.sin(a))
    end
    cairo_close_path(cr)
    cairo_fill(cr)
  end

  cairo_arc(cr, cx, cy, R * FAN.hub, 0, 2 * math.pi)
  cairo_fill(cr)
end

-- Draw ELEMENT: the fan. Takes a context, paints, and owns no lifecycle --
-- surface/context creation and destruction belong to conky_draw_panel at the
-- end of this file (DRIVE_HEALTH_PLAN.md D4).
local function fan_element(cr)
  local c = FAN_COLOURS[fan_zone()] or FAN_COLOURS[-1]
  cairo_set_source_rgba(cr, c[1], c[2], c[3], 1)
  fan_draw(cr, FAN_X, FAN_Y, FAN_SIZE, 0)
end

-- ===========================================================================
-- Drive-health icon array -- the DRAW half (DRIVE_HEALTH_PLAN.md).
--
-- Paints eight slots from the drv_zones cache and nothing else: no file reads,
-- no parsing, no state. sample_drive_health() above conky_poll fills that cache;
-- see its header for the slot model. To revert the whole element: delete this
-- block, the reader block, the sample_drive_health() call in conky_poll, and
-- drop drives_element from DRAW_ELEMENTS at the end of the file.
--
-- GEOMETRY IS FINAL. Confirmed on hardware 2026-07-28: this placement was
-- accepted with no tweaks, which is unusual for this panel and happened
-- only because the free region was MEASURED off the framebuffer rather than
-- derived from the conf. Measured free region was x[120,360) y[346,480); the
-- values below inset from that so the grid also clears the fan's NOMINAL box
-- (FAN_X 5 + FAN_SIZE 120 = 125) rather than only its drawn extent (x=117),
-- and leaves 8 px to the INBOUND column at x=374. Do not "tidy" these numbers
-- toward the raw measured bounds -- the insets are the point.
-- ===========================================================================
local DRV_X, DRV_Y        = 130, 348   -- top-left of the grid
local DRV_COLS, DRV_ROWS  = 4, 2
local DRV_PITCH_X         = 59         -- (366 - 130) / 4
local DRV_PITCH_Y         = 65         -- (478 - 348) / 2
local DRV_ICON            = 50
local DRV_LABEL_SIZE      = 11         -- cairo px em; conky size 8 is ~10.7 px
local DRV_LABEL_GAP       = 1          -- px between icon bottom and text top
-- Per-character advance in PIXELS, used to centre the label without calling
-- cairo_text_extents (whose tolua++ binding is fiddly and was not worth the
-- risk on a live push). Iosevka Term Slab is monospace, so one number covers
-- every string.
--
-- MEASURED, not derived: pycairo, same toy API, same family, size 11 -> every
-- 7-character string advances exactly 42.00 px. An earlier version computed
-- this from a remembered conky-Xft figure (5 px advance / 10.7 px em = 0.467)
-- and was WRONG BY 6 px on a 7-character label, drawing every label ~3 px right
-- of centre. Xft at "size 8" and cairo at "size 11" are different paths and the
-- ratio does not transfer between them.
--
-- COUPLED TO DRV_LABEL_SIZE. FreeType hints the advance to whole pixels, so it
-- is not a clean fraction of the em (6.0 at em 11 is 0.545, not the 0.5 the
-- half-width design implies). Change the size and this must be RE-MEASURED, not
-- rescaled.
local DRV_LABEL_ADVANCE   = 6
local DRV_FONT            = 'Iosevka Term Slab'

-- Zones come from sample_drive_health() (the reader, above conky_poll), never
-- from a table here. DRV_DEMO was the hardcoded stand-in used to tune geometry
-- before the reader existed; it is gone deliberately, so there is no second
-- source of truth to drift.
--
-- FIRST-FRAME NOTE: conky_poll runs from the top of conky.text and the draw hook
-- runs after it, so the cache is populated before the first paint. If that order
-- ever changed, every slot would read -1 (grey) for one frame and self-correct
-- on the next -- degraded, not wrong.
-- DRIVE_HEALTH_PLAN.md D1. Zone 1 is "has remapped sectors, stable"; zone 2 is
-- "unresolved bad sectors, or actively remapping, or 187 nonzero" -- i.e. data
-- at risk, NOT gradual aging, which is why zone 2 is not called WEAR. Words are
-- STATES, matching the panel register (ONLINE/DEGRADED/...), and deliberately
-- avoid ZFS's own vocabulary so one word never means two things on one panel.
local DRV_WORDS = { [-1] = 'ERROR', [0] = 'GOOD', [1] = 'WORN',
                    [2] = 'RISK',   [3] = 'FAIL' }

-- The label painted under slot i; the live record carries the same string.
local function drv_label(i, zone)
  return i .. ' ' .. (DRV_WORDS[zone] or '?')
end

-- combo_e, ported from testrender/icons_combo.py: filled platter, one bold
-- groove, actuator arm. Gaps are painted BLACK rather than cut with
-- CAIRO_OPERATOR_CLEAR -- on a 24-bit xlib surface CLEAR writes zeros anyway,
-- so the result is identical over the panel's black background, but an explicit
-- fill cannot erase a neighbouring element if the grid is ever moved onto one.
local function drv_icon(cr, x, y, s)
  local cx, cy = x + s / 2, y + s / 2

  cairo_new_path(cr)
  cairo_arc(cr, cx, cy, s * 0.44, 0, 2 * math.pi)
  cairo_new_sub_path(cr)
  cairo_arc_negative(cr, cx, cy, s * 0.12, 2 * math.pi, 0)
  cairo_set_fill_rule(cr, CAIRO_FILL_RULE_EVEN_ODD)
  cairo_fill(cr)
  cairo_set_fill_rule(cr, CAIRO_FILL_RULE_WINDING)

  local px, py     = x + s * 0.88, y + s * 0.14
  local tipx, tipy = cx + s * 0.06, cy + s * 0.04

  cairo_save(cr)
  cairo_set_source_rgba(cr, 0, 0, 0, 1)
  cairo_set_line_width(cr, s * 0.055)
  cairo_new_path(cr)
  cairo_arc(cr, cx, cy, s * 0.30, 0, 2 * math.pi)
  cairo_stroke(cr)
  cairo_set_line_width(cr, s * 0.13)
  cairo_move_to(cr, px, py)
  cairo_line_to(cr, tipx, tipy)
  cairo_stroke(cr)
  cairo_new_path(cr)
  cairo_arc(cr, px, py, s * 0.115, 0, 2 * math.pi)
  cairo_fill(cr)
  cairo_restore(cr)

  cairo_set_line_width(cr, s * 0.07)
  cairo_move_to(cr, px, py)
  cairo_line_to(cr, tipx, tipy)
  cairo_stroke(cr)
  cairo_new_path(cr)
  cairo_arc(cr, px, py, s * 0.075, 0, 2 * math.pi)
  cairo_fill(cr)
end

local function drives_draw(cr)
  cairo_select_font_face(cr, DRV_FONT, CAIRO_FONT_SLANT_NORMAL,
                         CAIRO_FONT_WEIGHT_BOLD)
  cairo_set_font_size(cr, DRV_LABEL_SIZE)

  for i = 1, DRV_COLS * DRV_ROWS do
    local zone = drv_zones[i]
    if zone == nil then zone = -1 end
    local c = FAN_COLOURS[zone] or FAN_COLOURS[-1]

    local col = (i - 1) % DRV_COLS
    local row = math.floor((i - 1) / DRV_COLS)
    local cx  = DRV_X + col * DRV_PITCH_X + DRV_PITCH_X / 2
    local iy  = DRV_Y + row * DRV_PITCH_Y

    cairo_set_source_rgba(cr, c[1], c[2], c[3], 1)
    drv_icon(cr, cx - DRV_ICON / 2, iy, DRV_ICON)

    local text = drv_label(i, zone)
    local w    = #text * DRV_LABEL_ADVANCE
    cairo_set_source_rgba(cr, c[1], c[2], c[3], 1)
    cairo_move_to(cr, cx - w / 2, iy + DRV_ICON + DRV_LABEL_GAP + DRV_LABEL_SIZE)
    cairo_show_text(cr, text)
    cairo_new_path(cr)
  end
end

-- How many of the 8 slots joined BOTH state files this cycle. Exposed so a
-- join-key mismatch (every slot grey because the feeders disagree on naming) is
-- distinguishable from a feeder outage (every slot grey because nothing beat).
-- DRIVE_HEALTH_PLAN.md section 3.3 / test T7.
function conky_drives_joined() return drv_joined end

-- Per-slot zone, for diagnosis and for the fixture harness. The conf does not
-- use this (cairo paints the element), but it makes the element's resolved state
-- inspectable without reading pixels off the framebuffer -- which is the only
-- other way to see what it decided.
function conky_drive_zone(n)
	n = tonumber(n)
	if not n or not drv_zones[n] then return -1 end
	return drv_zones[n]
end

-- Draw ELEMENT: the drive-health icon array. Same contract as fan_element.
local function drives_element(cr)
  drives_draw(cr)
end

-- ===========================================================================
-- Live record (LIVE_PANEL_PLAN.md): what the panel shows, for the GUI's
-- Panel tab to draw in the page. Written every tick to /run/nas-live/
-- live.json (tmpfiles: root 0755; the file lands 0644 under conky's umask).
-- It holds only what the panel shows, which the exported panel image already
-- shows. nas-export's allowlist (section `live`) filters it before nas-web
-- or the nas-remote gate sends any of it.
--
-- Every value comes from the panel's own getters, called here exactly as
-- the conf calls them: lua.<getter> is the value (no arguments), or
-- lua.<getter>.<arg> (one), or lua.<getter>.<dir>[i] (conn rows). conky
-- built-ins come through conky_parse, under the names in LIVE_CONKY. The
-- page maps zone numbers to colours and holds no threshold. LIVE_TESTS.sh
-- parses nas-panel.conf and fails when a conf call has no field here.
--
-- In a test (NAS_STATE_DIR set) the default directory is under that
-- scratch tree, so a headless suite never writes the live file.
--
-- Built inside a factory function: this file's main chunk sits near Lua's
-- 200-local limit, and the factory's locals live in its own frame.
-- ===========================================================================
write_live_json = (function()
local LIVE_DIR = os.getenv('NAS_LIVE_DIR')
	or (os.getenv('NAS_STATE_DIR') and os.getenv('NAS_STATE_DIR') .. '/live')
	or '/run/nas-live'

local function live_seq(prefix, n, out)
	out = out or {}
	for i = 1, n do out[#out + 1] = prefix .. i end
	return out
end
local LIVE_CORES = live_seq('', USAGE_CPUS)
local LIVE_TEMPS = live_seq('nvm', 2, live_seq('hdd', DRV_SLOTS, live_seq('cpu', USAGE_CPUS)))
local LIVE_FS = json_keys(FS_MOUNTS)
local LIVE_ZONES = live_seq('usage', USAGE_CPUS, {})
for _, k in ipairs(LIVE_TEMPS) do LIVE_ZONES[#LIVE_ZONES + 1] = k end
for _, k in ipairs(LIVE_FS) do LIVE_ZONES[#LIVE_ZONES + 1] = k end
local LIVE_DS = {}
for i, d in ipairs(DATASETS) do LIVE_DS[i] = d.key end
local LIVE_DIRS = { 'in', 'out' }

-- { getter, argument set, rows per argument }
local LIVE_GETTERS = {
	{ 'pool_state' }, { 'pool_state_sub' }, { 'pool_state_zone' },
	{ 'zone', LIVE_ZONES },
	{ 'usage', LIVE_CORES }, { 'usage_text', LIVE_CORES },
	{ 'temp', LIVE_TEMPS }, { 'temp_text', LIVE_TEMPS },
	{ 'fs_pct', LIVE_FS }, { 'fs_pctf', LIVE_FS },
	{ 'events_zone' }, { 'events_text' },
	{ 'maint_scrub' }, { 'maint_scrub_zone' },
	{ 'maint_dskchk' }, { 'maint_dskchk_zone' },
	{ 'backup_last' }, { 'backup_last_zone' },
	{ 'zpool_zone' }, { 'zpool_bar' }, { 'zpool', { 'capacity', 'alloc', 'size' } },
	{ 'ds_zone', LIVE_DS }, { 'ds_pct', LIVE_DS }, { 'ds_alloc', LIVE_DS },
	{ 'pool_read_bps' }, { 'pool_write_bps' },
	{ 'pool_read_rate' }, { 'pool_write_rate' },
	{ 'conn_count', LIVE_DIRS }, { 'conn_more', LIVE_DIRS },
	{ 'conn_line', LIVE_DIRS, CONN_MAX_ROWS }, { 'conn_cat', LIVE_DIRS, CONN_MAX_ROWS },
	{ 'maint_next_label' }, { 'maint_next_body' },
}

-- conky built-ins the conf shows: { record key, the conf's own text }.
-- Each key is named in the allowlist's live section.
local LIVE_CONKY = {
	{ 'cpu', '${cpu}' }, { 'mem', '${mem}' }, { 'memmax', '${memmax}' },
	{ 'memperc', '${memperc}' }, { 'swap', '${swap}' }, { 'swapmax', '${swapmax}' },
	{ 'swapperc', '${swapperc}' },
	{ 'downspeed', '${downspeed enp3s0}' }, { 'upspeed', '${upspeed enp3s0}' },
	{ 'downspeedf', '${downspeedf enp3s0}' }, { 'upspeedf', '${upspeedf enp3s0}' },
	{ 'time_hm', '${time %H:%M}' }, { 'time_month', '${time %B}' },
	{ 'time_day', '${time %d}' }, { 'time_year', '${time %Y}' },
}

-- Graph history, one column per tick: the ring length is the graph's width
-- in the conf (memgraph/cpugraph/down/upspeedgraph 50,150; lua_graph 40,195).
-- Every record carries the rings, so a page opened mid-session draws full
-- graphs at once.
local LIVE_RING = { cpu = 150, mem = 150, down = 150, up = 150,
                    pool_read = 195, pool_write = 195 }
local live_rings = {}
for k in pairs(LIVE_RING) do live_rings[k] = {} end
local live_seq_no = 0

local function live_push(name, v)
	local r = live_rings[name]
	r[#r + 1] = math.floor((tonumber(v) or 0) + 0.5)
	while #r > LIVE_RING[name] do table.remove(r, 1) end
end

local function live_json(v)
	local t = type(v)
	if t == 'number' then return json_num(v) end
	if t == 'string' then return json_str(v) end
	if t == 'boolean' then return tostring(v) end
	if t ~= 'table' then return 'null' end
	local parts = {}
	if v[1] ~= nil or next(v) == nil then
		for i = 1, #v do parts[i] = live_json(v[i]) end
		return '[' .. table.concat(parts, ',') .. ']'
	end
	for _, k in ipairs(json_keys(v)) do
		parts[#parts + 1] = json_str(k) .. ':' .. live_json(v[k])
	end
	return '{' .. table.concat(parts, ',') .. '}'
end

return function(now)
	live_seq_no = live_seq_no + 1
	local lua = {}
	for _, g in ipairs(LIVE_GETTERS) do
		local fn = _G['conky_' .. g[1]]
		if not g[2] then
			lua[g[1]] = fn()
		else
			local m = {}
			for _, a in ipairs(g[2]) do
				if g[3] then
					local rows = {}
					for i = 1, g[3] do rows[i] = fn(a, tostring(i)) end
					m[a] = rows
				else
					m[a] = fn(a)
				end
			end
			lua[g[1]] = m
		end
	end

	-- conky_parse exists only inside conky; a headless load has none.
	local conky = {}
	if type(conky_parse) == 'function' then
		for _, s in ipairs(LIVE_CONKY) do conky[s[1]] = conky_parse(s[2]) end
	end
	live_push('cpu', conky.cpu)
	live_push('mem', conky.memperc)
	live_push('down', (tonumber(conky.downspeedf) or 0) * 1024)
	live_push('up', (tonumber(conky.upspeedf) or 0) * 1024)
	live_push('pool_read', pool_read_bps)
	live_push('pool_write', pool_write_bps)

	local drives = {}
	for i = 1, DRV_SLOTS do
		local z = drv_zones[i] or -1
		drives[i] = { zone = z, label = drv_label(i, z) }
	end

	local data = live_json({ ts = now, seq = live_seq_no, lua = lua, conky = conky,
	                         rings = live_rings, fan = fan_zone(), drives = drives }) .. '\n'
	local path = LIVE_DIR .. '/live.json'
	local tmp = path .. '.tmp'
	local f = io.open(tmp, 'w')
	if not f then return end   -- dir missing: no live view, nothing to report
	local ok = f:write(data)
	f:close()
	if ok then os.rename(tmp, path) else os.remove(tmp) end
end
end)()

-- ===========================================================================
-- Draw dispatcher -- the single registered lua_draw_hook_post.
-- (DRIVE_HEALTH_PLAN.md decision D4, closed 2026-07-28.)
--
-- Runs ~43k times a day at update_interval 2. Two rules, both load-bearing:
--
-- 1. A FRESH CONTEXT PER ELEMENT, not one shared context. Elements are not
--    required to leave cairo state as they found it, and they do not: the
--    drives element leaves a line width, a bold Iosevka face and a source
--    colour behind, while fan_draw leaves only a path. Sharing a context makes
--    every element depend on the cleanup habits of the ones before it in the
--    table -- a bug that appears only when someone appends element three and
--    is invisible until then. A fresh context makes contamination structurally
--    impossible for one extra create/destroy pair per frame.
--
-- 2. pcall AROUND EACH ELEMENT, DESTROYS OUTSIDE IT. This is not about one
--    element blanking another; that is the lesser symptom. Lua propagates an
--    error straight out of the enclosing function, so an unguarded throw skips
--    cairo_destroy AND cairo_surface_destroy -- abandoning a context and a
--    surface on EVERY frame, 30 a minute, until the code is fixed. Observed
--    live on 2026-07-28 when a half-finished rename left a nil global. Keep
--    the loop body minimal so nothing outside the pcall can raise.
-- ===========================================================================
local DRAW_ELEMENTS = { fan_element, drives_element }

-- Last error seen per element, so a failing element is REPORTED but does not
-- spam. pcall on its own makes a fault silent -- proven by provoking one: the
-- element vanished from the panel with nothing in the journal, which is a worse
-- diagnostic position than the unguarded crash it replaced. Printing only on a
-- CHANGED message gives one line when it breaks and one when it changes, rather
-- than 30 a minute.
local draw_last_err = {}

function conky_draw_panel()
  if conky_window == nil then return end
  if not fan_cairo_ready() then return end

  local cs = cairo_xlib_surface_create(conky_window.display, conky_window.drawable,
                                       conky_window.visual, conky_window.width,
                                       conky_window.height)
  for i = 1, #DRAW_ELEMENTS do
    local cr = cairo_create(cs)
    local ok, err = pcall(DRAW_ELEMENTS[i], cr)
    cairo_destroy(cr)
    if ok then
      draw_last_err[i] = nil
    else
      err = tostring(err)
      if draw_last_err[i] ~= err then
        draw_last_err[i] = err
        print('conky poll.lua: draw element ' .. i .. ' failed: ' .. err)
      end
    end
  end
  cairo_surface_destroy(cs)
end

-- Cache reload marker: conky watches poll.lua by CONTENT, not mtime -- a bare
-- `touch` does NOT trigger a reload, so it cannot be used to force init()/
-- load_state() to re-read hddtemps. A real edit is required.
