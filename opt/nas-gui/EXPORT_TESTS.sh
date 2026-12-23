#!/bin/sh
# EXPORT_TESTS.sh -- fixture suite for nas-export (GUI plan Part 1).
#
#   sh EXPORT_TESTS.sh             tests the checkout's (or installed) copy
#   SCRIPT=/path/to/copy sh EXPORT_TESTS.sh
#
# Runs under a scratch NAS_EXPORT_TEST_ROOT: no command is executed, no live
# file is read or written. Fixtures in fixtures/live/ were captured from the
# live commands and scrubbed.
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -I -B - "$here" <<'PY'
import fcntl, gzip, json, os, shutil, subprocess, sys, tempfile, time

here = sys.argv[1]
top = os.path.normpath(os.path.join(here, "..", ".."))
SCRIPT = os.environ.get("SCRIPT") or os.path.join(top, "usr/local/bin/nas-export")
FIX = os.path.join(here, "fixtures/live")
ALLOW = os.path.join(here, "export-allowlist")
os.environ["TZ"] = "America/Los_Angeles"
time.tzset()

passed = failed = 0


def ok(cond, name):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("FAIL: " + name)


POLL = json.load(open(os.path.join(FIX, "poll.json")))
NOW = POLL["ts"] + 30
SL = "var/lib/nas-conky"


def put(r, rel, data):
    path = os.path.join(r, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb" if isinstance(data, bytes) else "w") as f:
        f.write(data)


def setup():
    r = tempfile.mkdtemp(prefix="export-tests.")
    for d in ("cmd", SL + "/export", SL + "/export-cache", "run/nas-conky",
              "opt/nas-gui", "etc/nas-stack", "etc/nut", "var/lib/nas-remote"):
        os.makedirs(os.path.join(r, d), exist_ok=True)
    shutil.copy(ALLOW, os.path.join(r, "opt/nas-gui/export-allowlist"))
    put(r, "run/nas-conky/poll.json", json.dumps(POLL))
    shutil.copy(os.path.join(FIX, "feed-smart.state"), os.path.join(r, SL, "feed-smart.state"))
    shutil.copy(os.path.join(FIX, "health-events.archive"), os.path.join(r, SL, "health-events.archive"))
    put(r, SL + "/health-events.log", "")
    put(r, SL + "/events-ack", "0\n")
    put(r, "etc/nas-stack/gui.conf", "UPS_NAME=ups1\nUPS_MODE_FILE=/etc/nut/mode\n"
        "UPS_CAP_FILE=/etc/nut/cap\nF2B_JAILS=samba sshd\nWG_IF=wg0\n")
    put(r, "etc/nut/mode", "live\n")
    put(r, "etc/nut/cap", "600\n")
    for name, f in (("maint", "maint-status.txt"), ("backup", "backup-status.txt"),
                    ("scan", "zpool-status.txt"), ("wg", "wg.txt"), ("ups", "upsc.txt"),
                    ("f2b_samba", "f2b-samba.txt"), ("f2b_sshd", "f2b-sshd.txt"),
                    ("zpool_list", "zpool-list.txt"), ("zpool_status", "zpool-status-p.txt"),
                    ("zfs_list", "zfs-list.txt"), ("snapshots", "zfs-snaps.txt"),
                    ("doctor", "doctor.txt")):
        shutil.copy(os.path.join(FIX, f), os.path.join(r, "cmd", name))
    for i in range(1, 9):
        shutil.copy(os.path.join(FIX, "smart1.txt"), os.path.join(r, "cmd", "smartctl_hdd%d" % i))
    put(r, "cmd/preview", json.dumps({"scrub-queue": "allowed", "short-queue": "night",
                                      "scrub-now": "night", "short-now": "night",
                                      "backup-now": "backup-window"}))
    put(r, "cmd/panel", b"\x89PNG\r\n\x1a\nfixture")
    return r


def run(r, job, now=NOW, extra=None, always=True):
    """One job. A fast run gets --always unless always=False: most checks
    test what a run writes, not whether the demand gate lets it run."""
    e = dict(os.environ, NAS_EXPORT_TEST_ROOT=r, NAS_EXPORT_NOW=str(now))
    if extra:
        e.update(extra)
    argv = [sys.executable, "-I", SCRIPT, job]
    if job == "fast" and always:
        argv.append("--always")
    return subprocess.run(argv, env=e, timeout=60,
                          stderr=subprocess.DEVNULL).returncode


def both(r, now=NOW, extra=None):
    run(r, "slow", now, extra)
    run(r, "fast", now, extra)
    return json.load(open(os.path.join(r, SL, "export/export.json")))


def argv(r):
    try:
        return [json.loads(l) for l in open(os.path.join(r, "argv.log"))]
    except OSError:
        return []


def walk(v, path=""):
    if isinstance(v, dict):
        for k, x in v.items():
            yield from walk(x, path + "." + k)
    elif isinstance(v, list):
        for x in v:
            yield from walk(x, path + "[]")
    else:
        yield path, v


# ---- baseline: every section present, nothing unavailable
r = setup()
d = both(r)
ok(set(d) >= {"written", "ts", "events_unacked", "sources", "network", "backups", "maintenance",
              "events", "power", "buttons", "drives", "pool", "health"}, "sections: %s" % sorted(d))
ok(all(v["ok"] for v in d["sources"].values()),
   "baseline sources all ok: %s" % [k for k, v in d["sources"].items() if not v["ok"]])
ok(open(os.path.join(r, SL, "export/panel.png"), "rb").read().startswith(b"\x89PNG"), "panel.png written")
ok(oct(os.stat(os.path.join(r, SL, "export/export.json")).st_mode & 0o777) == "0o644", "export.json 0644")
ok(len(d["drives"]["rows"]) == 8 and d["drives"]["rows"][0]["bay"] == "hdd1", "8 bay rows")
ok(not any(row["bay"].startswith("nvm") for row in d["drives"]["rows"]), "no NVMe rows")
ok(d["maintenance"]["owed"] == "nothing" and d["maintenance"]["window_running"] is False, "maint idle")
ok(d["maintenance"]["next_window"] > NOW and
   time.localtime(d["maintenance"]["next_window"])[3:6] == (3, 0, 0), "next window is a 03:00")
ok(d["health"]["summary"].endswith("rc 0") and d["health"]["rows"][0]["group"] == "zfs substrate",
   "doctor rows carry their group")
ok(not any("wg" in k and isinstance(v, str) and v.endswith("=") for k, v in walk(d)), "no wg keys")
# The fixture's public key text appears in no file the export writes,
# under any key name.
wgkey = open(os.path.join(FIX, "wg.txt"), encoding="utf-8").read().split()[0].encode()
exp = os.path.join(r, SL, "export")
leaks = [n for n in os.listdir(exp) if wgkey in open(os.path.join(exp, n), "rb").read()]
ok(len(wgkey) == 44 and leaks == [], "wg public key text in no export file: %s" % leaks)
names = [a[0] for a in argv(r)]
shutil.rmtree(r)

# ---- argv logs: slow runs smartctl and nas-doctor (the control), fast never
r = setup()
run(r, "slow")
slow_argv = [a[0] for a in argv(r)]
os.remove(os.path.join(r, "argv.log"))
run(r, "fast")
fast_argv = [a[0] for a in argv(r)]
ok("smartctl" in slow_argv and "nas-doctor" in slow_argv, "slow argv has smartctl, nas-doctor")
ok("smartctl" not in fast_argv and "nas-doctor" not in fast_argv, "fast argv has neither: %s" % fast_argv)
shutil.rmtree(r)

# ---- allowlist: unlisted fields absent, out-of-bounds dropped, text cleaned
r = setup()
p = json.loads(json.dumps(POLL))
p["secret_field"] = "leak-me"
p["conn_in"]["rows"][0]["pid"] = 4242
p["conn_in"]["rows"][0]["lport"] = 70000
p["alltime"]["hdd1"] = 999
put(r, "run/nas-conky/poll.json", json.dumps(p))
put(r, SL + "/health-events.log", "%d.5\t2\tsmart\tbad\x1b[31mline\x07%s\n" % (NOW - 10, "y" * 1000))
d = both(r)
raw = open(os.path.join(r, SL, "export/export.json")).read()
ok("secret_field" not in raw and "leak-me" not in raw, "unlisted top-level field absent")
ok("pid" not in d["network"]["conn_in"]["rows"][0], "unlisted row field absent")
ok("lport" not in d["network"]["conn_in"]["rows"][0], "out-of-bounds lport dropped")
ok("alltime" not in d["drives"]["rows"][0], "out-of-bounds alltime dropped")
line = d["events"]["lines"][0]
ok("\x1b" not in line["msg"] and "\x07" not in line["msg"] and len(line["msg"]) == 300,
   "health line stripped and cut: %r" % line["msg"][:20])
ok(line["unacked"] is True, "new line unacked")
shutil.rmtree(r)

# ---- the allowlist is the gate: a field the builder emits goes when its
# line is removed (control: the baseline above exports it)
r = setup()
al = open(os.path.join(r, "opt/nas-gui/export-allowlist")).read()
al2 = "".join(l for l in al.splitlines(True) if "conn_in.rows[].raddr" not in l)
ok(al2 != al, "allowlist line removed")
put(r, "opt/nas-gui/export-allowlist", al2)
d = both(r)
ok(d["network"]["conn_in"]["rows"] and all("raddr" not in x for x in d["network"]["conn_in"]["rows"]),
   "unlisted builder field absent")
ok(all("raddr" in x for x in d["network"]["conn_out"]["rows"]), "control: listed twin present")
shutil.rmtree(r)

# ---- per-source failure: only its fields go
r = setup()
put(r, "cmd/wg.timeout", "")
d = both(r)
ok(d["sources"]["wg"]["ok"] is False and "wg_handshake" not in d["network"], "wg down marks wg only")
ok(len(d["network"]["conn_in"]["rows"]) > 0 and d["network"]["f2b"] == {"samba": 0, "sshd": 0},
   "connections and fail2ban still shown")
shutil.rmtree(r)

r = setup()
both(r, NOW - 120)                                # a good run, then wg fails
put(r, "cmd/wg.timeout", "")
d = both(r)
ok(d["sources"]["wg"]["since"] == NOW - 120, "unavailable since the last good value")
shutil.rmtree(r)

r = setup()
p = json.loads(json.dumps(POLL))
del p["disks"]["hdd3"]
put(r, "run/nas-conky/poll.json", json.dumps(p))
os.remove(os.path.join(r, "cmd/smartctl_hdd2"))
d = both(r)
rows = {x["bay"]: x for x in d["drives"]["rows"]}
ok(rows["hdd3"]["empty"] is True and "model" not in rows["hdd3"], "empty bay row")
ok(rows["hdd2"]["smart_since"] is not None and "poh" not in rows["hdd2"] and "realloc" in rows["hdd2"],
   "one drive's smartctl failing marks only its row")
ok(rows["hdd1"]["smart_since"] is None and "poh" in rows["hdd1"], "other rows unaffected")
shutil.rmtree(r)

for label, mutate in (("missing", lambda r: os.remove(os.path.join(r, "run/nas-conky/poll.json"))),
                      ("4 min old", lambda r: put(r, "run/nas-conky/poll.json",
                                                  json.dumps(dict(POLL, ts=NOW - 240)))),
                      ("unparseable", lambda r: put(r, "run/nas-conky/poll.json", "{"))):
    r = setup()
    mutate(r)
    d = both(r)
    ok(d["sources"]["poll"]["ok"] is False and "conn_in" not in d["network"] and "ts" not in d,
       "poll.json %s: its fields unavailable" % label)
    ok("rows" not in d["drives"] and d["power"].get("status"), "poll.json %s: power unaffected" % label)
    shutil.rmtree(r)

# ---- maintenance: after a short-queue press, and while a window runs
r = setup()
t = open(os.path.join(r, "cmd/maint")).read().replace(
    "owed tonight: nothing", "owed tonight: short (short forced by operator)")
put(r, "cmd/maint", t)
d = both(r)
ok(d["maintenance"]["owed"] == "short (short forced by operator)" and d["maintenance"]["forced"] == ["short"],
   "owed short, forced short")
put(r, "run/nas-maint.running", "")
d = both(r)
ok(d["maintenance"]["window_running"] is True, "window running")
shutil.rmtree(r)

# ---- doctor FAIL (rc 1) and UNKNOWN (rc 3) are rows, not unavailable
for f, st, rc in (("doctor-fail.txt", "FAIL", "rc 1"), ("doctor-unknown.txt", "UNKNOWN", "rc 3")):
    r = setup()
    shutil.copy(os.path.join(FIX, f), os.path.join(r, "cmd/doctor"))
    d = both(r)
    bad = [x for x in d["health"]["rows"] if x["status"] == st]
    ok(d["sources"]["doctor"]["ok"] and d["health"]["summary"].endswith(rc), "%s exported" % f)
    ok(len(bad) == 1 and bad[0]["group"] == "live config", "%s row carries its group: %s" % (f, bad))
    ok(not any(x["item"] == "" for x in d["health"]["rows"]), "%s: note lines dropped" % f)
    shutil.rmtree(r)

# ---- caps: 600 snapshots and 700 connections
r = setup()
snaps = "".join("vault/a@s%04d\t%d\t1\t2\n" % (i, NOW - i) for i in range(600))
put(r, "cmd/snapshots", snaps)
p = json.loads(json.dumps(POLL))
p["conn_in"] = {"rows": [{"proto": "T", "lport": 445, "raddr": "192.0.2.%d" % (i % 250),
                          "rport": 1000 + i, "cat": 1} for i in range(700)], "more": 0}
put(r, "run/nas-conky/poll.json", json.dumps(p))
d = both(r)
n = sum(len(x["snaps"]) for x in d["backups"]["datasets"])
ok(n == 300 and d["backups"]["more"] == 300, "snapshots capped: %d +%d" % (n, d["backups"]["more"]))
ok(d["backups"]["datasets"][0]["snaps"][0]["name"] == "s0000", "newest snapshot first")
ok(len(d["network"]["conn_in"]["rows"]) == 500 and d["network"]["conn_in"]["more"] == 200,
   "connections capped: +%d" % d["network"]["conn_in"]["more"])
# size bound: the same input under a small bound comes out under it
d2 = both(r, extra={"NAS_EXPORT_TEST_MAX": "40000"})
size = os.path.getsize(os.path.join(r, SL, "export/export.json"))
ok(d2["backups"]["more"] > 300 or d2["network"]["conn_in"]["more"] > 200,
   "fit shortened a list into its more count")
ok(size <= 40000, "size %d <= 40000" % size)
shutil.rmtree(r)

# ---- flock: a run that finds its lock held exits without writing
r = setup()
lk = open(os.path.join(r, SL, "export-cache/slow.lock"), "a")
fcntl.flock(lk, fcntl.LOCK_EX)
rc = run(r, "slow")
ok(rc == 0 and not os.path.exists(os.path.join(r, SL, "export-cache/slow.json")) and argv(r) == [],
   "held slow lock: exits, writes nothing")
lk.close()
run(r, "slow")
ok(os.path.exists(os.path.join(r, SL, "export-cache/slow.json")), "control: lock free, slow.json written")
shutil.rmtree(r)

# ---- events: archive / live / rotated .gz, each exactly once
r = setup()
A, B, C, D = NOW - 400, NOW - 300, NOW - 100, NOW - 500
put(r, SL + "/events-ack", "%d.0\n" % (NOW - 200))
put(r, SL + "/health-events.archive", "%d.1\t1\tmaint\tonly-archive\n%d.1\t2\tzpool\tin-both\n" % (A, B))
put(r, SL + "/health-events.log", "%d.1\t2\tzpool\tin-both\n%d.1\t3\tsmart\tonly-live\n" % (B, C))
with gzip.open(os.path.join(r, SL, "health-events.log.2.gz"), "wt") as f:
    f.write("%d.1\t1\tmaint\tonly-gz\n" % D)
d = both(r)
msgs = [x["msg"] for x in d["events"]["lines"]]
ok(sorted(msgs) == ["in-both", "only-archive", "only-gz", "only-live"], "each once: %s" % msgs)
ok(msgs[0] == "only-live", "newest first")
un = {x["msg"]: x["unacked"] for x in d["events"]["lines"]}
ok(un == {"only-live": True, "in-both": False, "only-archive": False, "only-gz": False}, "acked marks: %s" % un)
shutil.rmtree(r)

# ---- events: a corrupt rotated .gz is skipped, not fatal
r = setup()
put(r, SL + "/health-events.archive", "")
put(r, SL + "/health-events.log", "%d.1\t3\tsmart\tonly-live\n" % (NOW - 100))
with open(os.path.join(r, SL, "health-events.log.2.gz"), "wb") as f:
    f.write(b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03" + b"\xff" * 64)
rc_slow, rc_fast = run(r, "slow"), run(r, "fast")
ok(rc_slow == 0 and rc_fast == 0, "corrupt .gz: both jobs exit 0 (%s, %s)" % (rc_slow, rc_fast))
try:
    d = json.load(open(os.path.join(r, SL, "export/export.json")))
except OSError:
    d = {}
ok([x["msg"] for x in d.get("events", {}).get("lines", [])] == ["only-live"]
   and d["sources"]["events"]["ok"],
   "corrupt .gz: events from the readable files, source ok")
GENC = os.path.join(r, SL, "export-cache/events-generations.json")
ok(os.path.exists(GENC) and "health-events.log.2.gz" not in json.load(open(GENC)),
   "corrupt .gz: a generation that fails to read is never cached")
shutil.rmtree(r)

# ---- events: rotated generations are read from the cache while their
# name, size and mtime_ns are unchanged
def msgs_fast(r):
    run(r, "fast")
    return sorted(x["msg"] for x in
                  json.load(open(os.path.join(r, SL, "export/export.json")))["events"]["lines"])


r = setup()
GENC = os.path.join(r, SL, "export-cache/events-generations.json")
gen = os.path.join(r, SL, "health-events.archive.1")
put(r, SL + "/health-events.archive", "")
put(r, SL + "/health-events.log", "%d.1\t3\tsmart\tonly-live\n" % (NOW - 100))
put(r, SL + "/health-events.archive.1", "%d.1\t1\tmaint\tonly-gen1\n" % (NOW - 900))
first = msgs_fast(r)
ok(first == ["only-gen1", "only-live"], "rotated generation read: %s" % first)
def cstat(path):
    try:
        return os.stat(path)
    except OSError:
        return None


ok(cstat(GENC) is not None and oct(cstat(GENC).st_mode & 0o777) == "0o600", "generation cache 0600")
c_ns = cstat(GENC) and cstat(GENC).st_mtime_ns
ok(msgs_fast(r) == first, "second run, logs untouched: same events")
ok(c_ns and cstat(GENC).st_mtime_ns == c_ns, "second run, logs untouched: cache not rewritten")
# Same size and mtime_ns (touch -r from the saved times), garbage bytes.
st = os.stat(gen)
put(r, SL + "/health-events.archive.1", "x" * st.st_size)
os.utime(gen, ns=(st.st_atime_ns, st.st_mtime_ns))
ok(msgs_fast(r) == first, "unchanged key: the generation comes from the cache")
os.utime(gen, ns=(st.st_atime_ns, st.st_mtime_ns + 1000000000))
ok(msgs_fast(r) == ["only-live"], "new mtime: the generation is read again")
put(r, SL + "/export-cache/events-generations.json", "{not json")
put(r, SL + "/health-events.archive.1", "%d.1\t1\tmaint\tonly-gen1\n" % (NOW - 900))
got = msgs_fast(r)
try:
    rebuilt = isinstance(json.load(open(GENC)), dict)
except ValueError:
    rebuilt = False
ok(got == first and rebuilt, "corrupt cache file: rebuilt, events read from the logs")
shutil.rmtree(r)

# ---- a failed slow-job poll read shows on the Drives source, not hidden
r = setup()
os.rename(os.path.join(r, "run/nas-conky/poll.json"), os.path.join(r, "poll.json.away"))
run(r, "slow")
os.rename(os.path.join(r, "poll.json.away"), os.path.join(r, "run/nas-conky/poll.json"))
run(r, "fast")
d = json.load(open(os.path.join(r, SL, "export/export.json")))
ok(d["sources"].get("drives_poll", {}).get("ok") is False and d["sources"]["poll"]["ok"] is True,
   "slow poll failed, fast ok: drives_poll false, poll true (%s)" % d["sources"].get("drives_poll"))
shutil.rmtree(r)

# ---- buttons: preview codes pass the enum; next press time
r = setup()
put(r, "var/lib/nas-remote/last-accepted", "%d\n" % (NOW - 3600))
put(r, "cmd/preview", json.dumps({"scrub-queue": "allowed", "short-queue": "bogus-code"}))
d = both(r)
ok(d["buttons"]["preview"] == {"scrub-queue": "allowed"}, "unknown reason code dropped")
ok(d["buttons"]["next_press"] == NOW - 3600 + 86400, "next press = last-accepted + 24 h")
put(r, "var/lib/nas-remote/last-accepted", "%d\n" % (NOW - 90000))
d = both(r)
ok("next_press" not in d["buttons"], "next press omitted once past")
shutil.rmtree(r)

# ---- the live section (allowlist.py, loaded from beside the script)
import importlib.util
spec = importlib.util.spec_from_file_location("al", os.path.join(
    os.path.dirname(os.path.realpath(SCRIPT)), "..", "lib", "nas-stack", "allowlist.py"))
AL = importlib.util.module_from_spec(spec)
spec.loader.exec_module(AL)
LIVE = json.load(open(os.path.join(FIX, "live.json")))
live_rules = AL.load(ALLOW, live=True)
export_rules = AL.load(ALLOW)
ok(live_rules and all(k.startswith("live") for k in live_rules), "live=True: only the live section")
ok(not any(k.startswith("live") for k in export_rules), "export rules hold no live rule")
ok(AL.filter_tree({"live": LIVE}, "", live_rules) == {"live": LIVE}, "live rules pass the whole record")
planted = json.loads(json.dumps(LIVE))
planted["secret"] = "x"
planted["lua"]["bogus"] = 1
planted["drives"][0]["serial"] = "x"
f = AL.filter_tree({"live": planted}, "", live_rules)["live"]
ok("secret" not in f and "bogus" not in f["lua"] and "serial" not in f["drives"][0],
   "planted unknown keys dropped")
ok(AL.filter_tree({"live": LIVE}, "", export_rules) == {}, "export rules pass no live key")
# nas-export loads the allowlist.py beside its own real path: a copy of the
# script beside a planted module (load() returns no rules) exports nothing
t = tempfile.mkdtemp(prefix="export-copy.")
os.makedirs(os.path.join(t, "usr/local/bin"))
os.makedirs(os.path.join(t, "usr/local/lib/nas-stack"))
shutil.copy(SCRIPT, os.path.join(t, "usr/local/bin/nas-export"))
src = open(os.path.join(os.path.dirname(os.path.realpath(SCRIPT)), "..", "lib", "nas-stack",
                        "allowlist.py")).read()
anchor = "def load(path, live=False):\n"
ok(src.count(anchor) == 1, "allowlist.py load() anchor")
open(os.path.join(t, "usr/local/lib/nas-stack/allowlist.py"), "w").write(
    src.replace(anchor, anchor + "    return {}\n"))
r = setup()
real = SCRIPT
SCRIPT = os.path.join(t, "usr/local/bin/nas-export")
d = both(r)
SCRIPT = real
ok("written" not in d, "a planted allowlist.py beside the script is the one loaded: %s" % sorted(d)[:3])
ok("written" in both(r), "the real one exports again")
shutil.rmtree(r)
shutil.rmtree(t)

# ---- demand gate: a fast run without --always runs its sources only when
# a GUI touched a `seen` within 180 s or export.json is FLOOR (900 s) old;
# it removes both wake files first, lock held or not
DEM = "run/nas-demand"


def demand_root():
    """A root with both demand dirs and a full export written at NOW."""
    r = setup()
    for c in ("web", "remote"):
        os.makedirs(os.path.join(r, DEM, c))
    run(r, "slow")
    run(r, "fast")
    return r


def mark(r, c, name, at):
    path = os.path.join(r, DEM, c, name)
    open(path, "w").close()
    os.utime(path, (at, at))


def gated(r, now, script=None):
    """(sources ran, export.json changed) for one fast run without --always."""
    global SCRIPT
    ex = os.path.join(r, SL, "export/export.json")
    before = open(ex, "rb").read() if os.path.exists(ex) else None
    n = len(argv(r))
    real = SCRIPT
    SCRIPT = script or real
    try:
        rc = run(r, "fast", now, always=False)
    finally:
        SCRIPT = real
    after = open(ex, "rb").read() if os.path.exists(ex) else None
    return rc == 0 and len(argv(r)) > n, before != after


r = demand_root()
ok(gated(r, NOW + 60) == (False, False), "no seen, export 60 s old: skipped, export.json untouched")
mark(r, "web", "seen", NOW + 60)
ok(gated(r, NOW + 120) == (True, True), "web seen 60 s old: runs")
mark(r, "web", "seen", NOW - 80)
ok(gated(r, NOW + 300)[0] is False, "web seen 200 s old, export 180 s old: skipped")
mark(r, "remote", "seen", NOW + 270)
ok(gated(r, NOW + 300)[0] is True, "remote seen 30 s old: runs")
shutil.rmtree(r)

r = demand_root()
ok(gated(r, NOW + 900)[0] is True, "no seen, export at FLOOR: runs")
shutil.rmtree(r)
r = demand_root()
ok(gated(r, NOW + 899)[0] is False, "no seen, export 1 s under FLOOR: skipped")
os.remove(os.path.join(r, SL, "export/export.json"))
ok(gated(r, NOW + 899)[0] is True, "no export.json: runs")
shutil.rmtree(r)

r = demand_root()
n = len(argv(r))
ok(run(r, "fast", NOW + 60) == 0 and len(argv(r)) > n, "--always: runs with no demand")
for c in ("web", "remote"):
    mark(r, c, "wake", NOW)
gated(r, NOW + 70)
ok(not any(os.path.exists(os.path.join(r, DEM, c, "wake")) for c in ("web", "remote")),
   "wake files removed by a skipped run")
for c in ("web", "remote"):
    mark(r, c, "wake", NOW)
mark(r, "web", "seen", NOW + 80)
lk = open(os.path.join(r, SL, "export-cache/fast.lock"), "a")
fcntl.flock(lk, fcntl.LOCK_EX)
ok(gated(r, NOW + 80)[0] is False and not any(
    os.path.exists(os.path.join(r, DEM, c, "wake")) for c in ("web", "remote")),
   "lock held: no run, wake files still removed")
lk.close()
ok(gated(r, NOW + 80)[0] is True, "control: lock free, the same demand runs")
shutil.rmtree(r)

# control: FLOOR raised, the floor run no longer happens
t = tempfile.mkdtemp(prefix="export-copy.")
os.makedirs(os.path.join(t, "usr/local/bin"))
os.symlink(os.path.join(os.path.dirname(os.path.realpath(SCRIPT)), "..", "lib"),
           os.path.join(t, "usr/local/lib"))
src = open(SCRIPT).read()
anchor = "FLOOR = 900 "
ok(src.count(anchor) == 1, "FLOOR anchor")
open(os.path.join(t, "usr/local/bin/nas-export"), "w").write(src.replace(anchor, "FLOOR = 10 ** 9 "))
r = demand_root()
ok(gated(r, NOW + 900, os.path.join(t, "usr/local/bin/nas-export"))[0] is False,
   "control: FLOOR raised, no floor run")
shutil.rmtree(r)
shutil.rmtree(t)

print("EXPORT_TESTS: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY
