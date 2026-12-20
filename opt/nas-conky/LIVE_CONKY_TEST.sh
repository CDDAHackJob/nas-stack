#!/bin/sh
# LIVE_CONKY_TEST.sh -- poll.lua's live record under conky itself (Lua 5.4;
# LIVE_TESTS.sh runs lua5.1 with a conky_parse stub and cannot prove this).
#
#   sh LIVE_CONKY_TEST.sh
#   POLL=/path/to/poll.lua CONF=/path/to/nas-panel.conf sh LIVE_CONKY_TEST.sh
#
# conky runs in console mode (no X, no second panel) for a few ticks on a
# copy of the conf whose lua_load names the candidate poll.lua. Every path
# poll.lua writes goes to a scratch tree (NAS_STATE_DIR seeded from a copy
# of /var/lib/nas-conky, NAS_POLL_JSON_DIR, NAS_LIVE_DIR), so the live panel
# and its state are never touched. Cases: a normal run (record each tick,
# conky built-ins equal to what the panel text shows in the same tick), the
# live directory missing (quiet, panel text unchanged), and a planted error()
# in the writer (logged once, the panel text still drawn).
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -I - "$here" <<'PY'
import json, os, re, shutil, subprocess, sys, tempfile

here = sys.argv[1]
POLL = os.environ.get("POLL") or os.path.join(here, "poll.lua")
CONF = os.environ.get("CONF") or os.path.join(here, "nas-panel.conf")
CONKY = "/usr/local/bin/conky"
TICKS = 4

passed = failed = 0


def ok(cond, name):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("FAIL: " + name)


S = tempfile.mkdtemp(prefix="live-conky.")
state = os.path.join(S, "state")
shutil.copytree("/var/lib/nas-conky", state, symlinks=True,
                ignore=shutil.ignore_patterns("export", "export-cache"))
os.makedirs(os.path.join(S, "pj"))


def conf_for(poll):
    text = open(CONF, encoding="utf-8").read()
    new, n = re.subn(r"lua_load = '[^']*'",
                     "out_to_console = true,\n\tout_to_x = false,\n\ttotal_run_times = %d,\n"
                     "\tlua_load = '%s'" % (TICKS, poll), text)
    assert n == 1
    path = os.path.join(S, os.path.basename(poll) + ".conf")
    open(path, "w").write(new)
    return path


def run(poll, live):
    env = dict(os.environ, NAS_STATE_DIR=state, NAS_POLL_JSON_DIR=os.path.join(S, "pj"),
               NAS_LIVE_DIR=live)
    r = subprocess.run([CONKY, "-c", conf_for(poll)], env=env, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, timeout=60)
    return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")


ERR = re.compile(r"llua_do_call|error|compare failed|Bad arguments", re.I)

# ---- normal run
live = os.path.join(S, "live")
os.makedirs(live)
rc, out, err = run(POLL, live)
ok(rc == 0, "conky ran %d ticks: rc %d" % (TICKS, rc))
bad = [l for l in (out + err).splitlines() if ERR.search(l)]
ok(bad == [], "no Lua error under 5.4: %s" % bad[:3])
path = os.path.join(live, "live.json")
rec = json.load(open(path)) if os.path.exists(path) else {}
ok(rec.get("seq") == TICKS, "record written every tick: seq %s" % rec.get("seq"))
ok(oct(os.stat(path).st_mode & 0o777) == "0o644" if rec else False, "live.json 0644")
c = rec.get("conky", {})
empty = [k for k in ("cpu", "mem", "memmax", "memperc", "swap", "swapmax", "swapperc", "downspeed",
                     "upspeed", "downspeedf", "upspeedf", "time_hm", "time_month", "time_day",
                     "time_year") if not str(c.get(k, "")).strip()]
ok(rec and empty == [], "every conky built-in non-empty: missing %s" % empty)
# Same tick, same values: the last text block conky printed shows them.
last = out.rstrip("\n").split("\n")
text = "\n".join(last[-80:])
for want in ("%s %s/%s/%s" % (c.get("time_hm"), c.get("time_month"), c.get("time_day"), c.get("time_year")),
             "Swap:%s%% %s/%s" % (c.get("swapperc"), c.get("swap"), c.get("swapmax")),
             "/%s" % c.get("memmax")):
    ok(want in text, "record matches the panel text: %r" % want)
ok(len(rec.get("rings", {}).get("cpu", [])) == TICKS, "rings grow per tick")
lua = rec.get("lua", {})
ok("Events:%s" % lua.get("events_text") in text, "getter values match the panel text")
panel_lines = len([l for l in last if l.strip()])

# ---- live directory missing: quiet, the panel unchanged
rc, out2, err2 = run(POLL, os.path.join(S, "absent"))
ok(rc == 0 and not os.path.exists(os.path.join(S, "absent")), "dir missing: nothing created")
ok("live record failed" not in out2 + err2, "dir missing: nothing logged")
ok("Events:" in out2, "dir missing: panel text still drawn")

# ---- planted error() in the writer: logged once, the panel goes on
src = open(POLL, encoding="utf-8").read()
anchor = "return function(now)\n\tlive_seq_no = live_seq_no + 1\n"
ok(src.count(anchor) == 1, "planted-error anchor")
planted = os.path.join(S, "poll-err.lua")
open(planted, "w").write(src.replace(anchor, anchor + "\terror('planted live fault')\n"))
live3 = os.path.join(S, "live3")
os.makedirs(live3)
rc, out3, err3 = run(planted, live3)
both = out3 + err3
ok(rc == 0, "planted error: conky ran on")
ok(both.count("live record failed") == 1 and "planted live fault" in both,
   "planted error logged once over %d ticks" % TICKS)
ok(not os.path.exists(os.path.join(live3, "live.json")), "planted error: no record")
ok("Events:" in out3 and len([l for l in out3.split("\n") if l.strip()]) >= panel_lines - 2,
   "planted error: panel text still drawn")

shutil.rmtree(S)
print("LIVE_CONKY_TEST: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY
