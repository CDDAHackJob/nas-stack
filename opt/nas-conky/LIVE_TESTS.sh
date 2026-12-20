#!/bin/sh
# LIVE_TESTS.sh -- headless suite for poll.lua's live record
# (LIVE_PANEL_PLAN.md: the record, conf coverage, size bound, failure).
#
#   sh LIVE_TESTS.sh
#   POLL=/path/to/poll.lua CONF=/path/to/nas-panel.conf sh LIVE_TESTS.sh
#
# poll.lua runs under lua5.1 with NAS_STATE_DIR in a scratch tree, so the
# record goes to <scratch>/live/live.json and the live file is never
# touched. conky_parse exists only inside conky; a stub stands in for it.
# conky itself runs Lua 5.4: the conky-panel render test covers that.
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -I - "$here" <<'PY'
import json, os, re, shutil, subprocess, sys, tempfile

here = sys.argv[1]
POLL = os.environ.get("POLL") or os.path.join(here, "poll.lua")
CONF = os.environ.get("CONF") or os.path.join(here, "nas-panel.conf")

passed = failed = 0


def ok(cond, name):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("FAIL: " + name)


STUB = "function conky_parse(s) return 'P:' .. s end "


def run(state, ticks=2, poll=POLL, pre=STUB, live=True):
    """Load poll.lua headless, run `ticks` ticks; (stdout, record or None)."""
    if live:
        os.makedirs(os.path.join(state, "live"), exist_ok=True)
    os.makedirs(os.path.join(state, "heartbeats"), exist_ok=True)
    os.makedirs(os.path.join(state, "active"), exist_ok=True)
    os.makedirs(os.path.join(state, "run"), exist_ok=True)
    dmap = os.path.join(state, "disk.map")
    open(dmap, "w").close()
    env = dict(os.environ, NAS_STATE_DIR=state, NAS_DISK_MAP=dmap, NAS_SITE=state + "/site",
               NAS_RUN_DIR=state)
    env.pop("NAS_POLL_JSON_DIR", None)   # poll.json must follow NAS_STATE_DIR on its own
    code = pre + "dofile(%s) for i = 1, %d do conky_poll() end" % (json.dumps(poll), ticks)
    r = subprocess.run(["lua5.1", "-e", code], env=env, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, timeout=120)
    path = os.path.join(state, "live", "live.json")
    rec = None
    if os.path.exists(path):
        raw = open(path, "rb").read()
        rec = (json.loads(raw), len(raw))
    return r.stdout.decode("utf-8", "replace"), rec


CONTROL = re.compile(r"^(lua|lua_bar|lua_graph|color\d*|font|goto|voffset|if_match|else|endif)$")
GRAPHS = {"memgraph": "mem", "cpugraph": "cpu", "downspeedgraph": "down", "upspeedgraph": "up"}
BARS = {"swapbar": "swapperc"}
# Record key of each conky built-in the conf shows. The stub returns
# "P:" + the text it was asked for, so the check below also proves each
# key was read with the conf's own text.
BUILTINS = {"${cpu}": "cpu", "${mem}": "mem", "${memmax}": "memmax", "${memperc}": "memperc",
            "${swap}": "swap", "${swapmax}": "swapmax", "${swapperc}": "swapperc",
            "${downspeed enp3s0}": "downspeed", "${upspeed enp3s0}": "upspeed",
            "${time %H:%M}": "time_hm", "${time %B}": "time_month", "${time %d}": "time_day",
            "${time %Y}": "time_year"}


def coverage(conf, rec):
    """Every conf call with no field in the record."""
    text = open(conf, encoding="utf-8").read().split("conky.text", 1)[1]
    missing = []
    lua, conky, rings = rec.get("lua", {}), rec.get("conky", {}), rec.get("rings", {})
    for m in re.finditer(r"\$\{([a-z_]+\d*)((?:[^{}])*)\}", text):
        kind, rest = m.group(1), m.group(2).split()
        if kind in ("lua", "lua_bar", "lua_graph"):
            if kind == "lua_bar":
                rest = rest[1:]                 # size comes before the getter
            name, args = rest[0], ([] if kind == "lua_graph" else rest[1:])
            if name == "poll":
                continue                        # the tick call, not a field
            v = lua.get(name, KeyError)
            try:
                if args:
                    v = v[args[0]]
                if len(args) > 1:
                    v = v[int(args[1]) - 1]
            except (KeyError, IndexError, TypeError):
                v = KeyError
            if v is KeyError:
                missing.append(m.group(0))
        elif CONTROL.match(kind):
            continue
        elif kind in GRAPHS:
            if not rings.get(GRAPHS[kind]):
                missing.append(m.group(0))
        elif kind in BARS:
            if BARS[kind] not in conky:
                missing.append(m.group(0))
        elif conky.get(BUILTINS.get(m.group(0))) != "P:" + m.group(0):
            missing.append(m.group(0))
    return missing


# ---- record written each tick, seq advances, built-ins from conky_parse
st = tempfile.mkdtemp(prefix="live-tests.")
out1, r1 = run(st, 1)
out2, r2 = run(st + "", 3)
ok(r1 is not None and r2 is not None, "record written")
ok(os.path.exists(os.path.join(st, "run", "poll.json")),
   "poll.json goes under NAS_STATE_DIR/run, never the live /run/nas-conky")
rec, size = r2 if r2 else ({}, 0)
ok(r1 and r1[0].get("seq") == 1 and rec.get("seq") == 3, "seq counts ticks: %s %s"
   % (r1 and r1[0].get("seq"), rec.get("seq")))
ok(isinstance(rec.get("ts"), int) and rec["ts"] > 1700000000, "ts is the epoch")
ok(out2 == "", "a healthy tick prints nothing: %r" % out2[:200])
ok(all(rec.get("conky", {}).get(k) == "P:" + t for t, k in BUILTINS.items()), "built-ins via conky_parse")
ok(rec["conky"].get("downspeedf") == "P:${downspeedf enp3s0}", "graph rate read as downspeedf")
ok(len(rec.get("rings", {}).get("cpu", [])) == 3 and len(rec["rings"].get("pool_write", [])) == 3,
   "rings grow one column per tick")
ok(len(rec.get("drives", [])) == 8 and rec["drives"][0] == {"zone": -1, "label": "1 ERROR"},
   "drive icons: zone and painted label: %s" % rec.get("drives", [None])[:1])
ok(rec.get("fan") == -1, "fan zone (no fanctl status: grey)")
sf = tempfile.mkdtemp(prefix="live-tests.")
os.makedirs(os.path.join(sf, "nas-fanctl"))
open(os.path.join(sf, "nas-fanctl", "status"), "w").write("%d 2 pwm\n" % int(__import__("time").time()))
_, rf = run(sf, 1)
ok(rf and rf[0].get("fan") == 2, "fan zone from fanctl's status file: %s" % (rf and rf[0].get("fan")))
shutil.rmtree(sf)
ok(len(rec.get("lua", {}).get("conn_line", {}).get("in", [])) == 11, "11 shown rows per direction")
ok(oct(os.stat(os.path.join(st, "live", "live.json")).st_mode & 0o777) == "0o644",
   "file mode from umask")
ok(not os.path.exists(os.path.join(st, "live", "live.json.tmp")), "no temp file left")

# ---- ring length capped at the graph width
_, rl = run(tempfile.mkdtemp(prefix="live-tests."), 200)
ok(rl and len(rl[0]["rings"]["cpu"]) == 150 and len(rl[0]["rings"]["pool_read"]) == 195,
   "rings capped at 150 / 195: %s" % (rl and {k: len(v) for k, v in rl[0]["rings"].items()}))

# ---- every conf call has its field (conf parsed, not a hand list)
miss = coverage(CONF, rec)
ok(miss == [], "record covers the conf: missing %s" % miss[:5])
bad = os.path.join(st, "bad.conf")
txt = open(CONF, encoding="utf-8").read().replace("${lua conn_more out}",
                                                   "${lua conn_more out}${lua bogus_getter 3}${loadavg}")
open(bad, "w").write(txt)
miss = coverage(bad, rec)
ok("${lua bogus_getter 3}" in miss and "${loadavg}" in miss, "control: planted getter and built-in reported: %s" % miss)

# ---- size bound with 500 connections each way
fix = os.path.join(st, "tcp")
lines = ["  sl  local_address rem_address   st"]
lines.append("   0: 0100007F:0016 00000000:0000 0A")
for i in range(500):
    lines.append("%4d: 0A00000A:0016 0B00000A:%04X 01" % (i + 1, 20000 + i))
    lines.append("%4d: 0A00000A:%04X 0C00000A:01BB 01" % (i + 501, 30000 + i))
open(fix, "w").write("\n".join(lines) + "\n")
pre = STUB + ("local real = io.open "
              "io.open = function(p, m) "
              "if p == '/proc/net/tcp' then return real(%s, m) end "
              "if p:match('^/proc/net/') then return nil end "
              "return real(p, m) end ") % json.dumps(fix)
_, rb = run(tempfile.mkdtemp(prefix="live-tests."), 1, pre=pre)
ok(rb and rb[0]["lua"]["conn_count"] == {"in": 500, "out": 500}, "fixture gives 500 each way: %s"
   % (rb and rb[0]["lua"]["conn_count"]))
ok(rb and rb[1] < 32768, "record under 32 KiB with 500 each way: %s bytes" % (rb and rb[1]))
ok(rb and rb[0]["lua"]["conn_more"]["in"] == "+489 more", "more count as the panel shows it")
# Worst case: full rings of 13-digit rates. conky's rates come from the stub
# for 200 ticks; the pool rings cannot be driven headless (no pool disks),
# so they are filled to full length with the same 13-digit value.
big = pre.replace("function conky_parse(s) return 'P:' .. s end ",
                  "function conky_parse(s) if s:match('speedf') then return '976562500' end "
                  "return 'P:' .. s end ")
ok(big != pre, "worst-case stub planted")
_, rw = run(tempfile.mkdtemp(prefix="live-tests."), 200, pre=big)
w = rw[0] if rw else {"rings": {}}
ok(len(w["rings"].get("down", [])) == 150 and w["rings"]["down"][-1] == 976562500 * 1024,
   "down ring full of 13-digit rates")
w["rings"]["pool_read"] = w["rings"]["pool_write"] = [976562500 * 1024] * 195
n = len(json.dumps(w, separators=(",", ":")))
ok(n < 32768, "worst-case record under 32 KiB: %d bytes" % n)

# ---- directory missing: nothing written, nothing printed
sd = tempfile.mkdtemp(prefix="live-tests.")
out, rm = run(sd, 2, live=False)
ok(rm is None and out == "", "dir missing: quiet, no record: %r" % out[:200])

# ---- a raise inside write_live_json: the tick goes on, logged once
src = open(POLL, encoding="utf-8").read()
anchor = "return function(now)\n\tlive_seq_no = live_seq_no + 1\n"
ok(src.count(anchor) == 1, "anchor for the planted error")
planted = os.path.join(st, "poll-err.lua")
open(planted, "w").write(src.replace(anchor, anchor + "\terror('planted live fault')\n"))
se = tempfile.mkdtemp(prefix="live-tests.")
out, re_ = run(se, 3, poll=planted,
               pre=STUB)
probe = STUB + ("dofile(%s) for i = 1, 3 do assert(conky_poll() == '') end "
                "print('zone=' .. conky_drive_zone(1))") % json.dumps(planted)
env = dict(os.environ, NAS_STATE_DIR=se, NAS_DISK_MAP=os.path.join(se, "disk.map"), NAS_SITE=se + "/site",
           NAS_RUN_DIR=se)
r = subprocess.run(["lua5.1", "-e", probe], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
o = r.stdout.decode()
ok(r.returncode == 0 and "zone=-1" in o, "tick completes past the fault: rc %d %r" % (r.returncode, o[-200:]))
ok(o.count("live record failed") == 1 and "planted live fault" in o, "logged once over 3 ticks: %r" % o[-300:])
ok(re_ is None, "no record from the faulty writer")
# control: the same probe on the real poll.lua logs nothing
probe_ok = probe.replace(json.dumps(planted), json.dumps(POLL))
r = subprocess.run(["lua5.1", "-e", probe_ok], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
ok("live record failed" not in r.stdout.decode(), "control: real poll.lua logs no fault")

for d in (st, sd, se):
    shutil.rmtree(d, ignore_errors=True)
print("LIVE_TESTS: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY
