#!/bin/sh
# HANDLER_TESTS.sh -- fixture suite for nas-remote-request (GUI plan Part 2).
#
#   sh HANDLER_TESTS.sh            tests the checkout's (or installed) copy
#   SCRIPT=/path/to/copy sh HANDLER_TESTS.sh
#
# Runs entirely under a scratch NAS_REMOTE_TEST_ROOT with a faked clock:
# no live pool, clock, unit or spool is touched, nothing is executed.
# Fixture text in fixtures/live/ was captured from the live commands and
# scrubbed (same shape and length placeholders).
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -I - "$here" <<'PY'
import json, os, shutil, stat, subprocess, sys, tempfile, time

here = sys.argv[1]
top = os.path.normpath(os.path.join(here, "..", ".."))
SCRIPT = os.environ.get("SCRIPT") or os.path.join(top, "usr/local/bin/nas-remote-request")
FIX = os.path.join(here, "fixtures/live")
TZ = "America/Los_Angeles"
os.environ["TZ"] = TZ
time.tzset()

passed = failed = 0


def ok(cond, name):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("FAIL: " + name)


def at(y, mo, d, h, mi):
    return int(time.mktime((y, mo, d, h, mi, 0, 0, 0, -1)))


MON = at(2027, 1, 11, 10, 0)      # Monday 10:00: inside every button's window


def fix(name):
    return open(os.path.join(FIX, name), encoding="utf-8").read()


def setup():
    r = tempfile.mkdtemp(prefix="handler-tests.")
    for d in ("cmd", "var/lib/nas-remote", "var/lib/nas-maint", "proc", "run/nas-spool",
              "var/log/nas-remote", "var/lib/nas-conky/export", "run/nas-remote"):
        os.makedirs(os.path.join(r, d))
    for name, f in (("maint", "maint-status.txt"), ("backup", "backup-status.txt"),
                    ("scan", "zpool-status.txt"), ("health", "health.txt"),
                    ("snapshots", "snaps-osroot.txt"), ("ntp", "ntp.txt")):
        shutil.copy(os.path.join(FIX, f), os.path.join(r, "cmd", name))
    inactive = fix("active.txt").splitlines()[0] + "\n"
    for u in ("unit_maint", "unit_backup"):
        put(r, "cmd/" + u, inactive)
    put(r, "var/lib/nas-remote/last-accepted", "0\n")
    put(r, "var/lib/nas-maint/.run.lock", "")
    shutil.copy(os.path.join(FIX, "proc-locks.txt"), os.path.join(r, "proc/locks"))
    for d in ("web", "web-tmp", "remote", "remote-tmp"):
        os.mkdir(os.path.join(r, "run/nas-spool", d), 0o700)
    return r


def put(r, rel, text):
    with open(os.path.join(r, rel), "w", encoding="utf-8") as f:
        f.write(text)


def env(r, now):
    e = dict(os.environ, NAS_REMOTE_TEST_ROOT=r, NAS_REMOTE_NOW=str(now), TZ=TZ,
             NAS_REMOTE_TEST_UID_NAS_WEB="0", NAS_REMOTE_TEST_UID_NAS_REMOTE="0")
    return e


def preview(r, now):
    out = subprocess.run([sys.executable, "-I", SCRIPT, "--preview"], env=env(r, now),
                         stdout=subprocess.PIPE, timeout=30)
    return json.loads(out.stdout)


def argv_log(r):
    try:
        return [json.loads(l) for l in open(os.path.join(r, "argv.log"), encoding="utf-8")]
    except OSError:
        return []


def drain(r, now):
    return subprocess.run([sys.executable, "-I", SCRIPT], env=env(r, now),
                          timeout=30).returncode


def press(r, button, now, spool="remote"):
    put(r, "run/nas-spool/%s/req" % spool, button)
    drain(r, now)
    try:
        return json.load(open(os.path.join(r, "var/lib/nas-conky/export/last-action.json")))
    except OSError:
        return {}


def last_code(la):
    if "refused" in la and ("handed_off" not in la or la["refused"]["time"] >= la["handed_off"]["time"]):
        return la["refused"]["code"]
    return "allowed" if "handed_off" in la else None


BUTTONS = ["scrub-queue", "short-queue", "scrub-now", "short-now", "backup-now"]
MAINT = BUTTONS[:4]


def case(name, mutate, expect, buttons=BUTTONS, now=MON):
    """Preview and handler must both give `expect` for every button."""
    for b in buttons:
        r = setup()
        mutate(r)
        before = readf(r, "var/lib/nas-remote/last-accepted")
        pv = preview(r, now)
        ok(pv.get(b) == expect, "%s: preview %s gave %s, want %s" % (name, b, pv.get(b), expect))
        la = press(r, b, now)
        got = last_code(la)
        ok(got == expect, "%s: press %s gave %s, want %s" % (name, b, got, expect))
        if expect != "allowed":
            ok(not any(a[0].endswith("systemd-run") for a in argv_log(r)),
               "%s: %s refused but systemd-run was called" % (name, b))
            ok(readf(r, "var/lib/nas-remote/last-accepted") == before,
               "%s: %s refused but last-accepted changed" % (name, b))
        shutil.rmtree(r)


def readf(r, rel):
    try:
        return open(os.path.join(r, rel), encoding="utf-8").read()
    except OSError:
        return None


def nop(r):
    pass


def rm(rel):
    return lambda r: os.remove(os.path.join(r, rel))


def text(rel, t):
    return lambda r: put(r, rel, t)


def timeout(name):
    return lambda r: put(r, "cmd/%s.timeout" % name, "")


def sub(rel, old, new):
    def f(r):
        t = open(os.path.join(r, rel), encoding="utf-8").read()
        assert old in t, (rel, old)
        put(r, rel, t.replace(old, new))
    return f


def scanline(line):
    def f(r):
        t = open(os.path.join(r, "cmd/scan"), encoding="utf-8").read().splitlines()
        t = [("  " + line) if l.strip().startswith("scan:") else l for l in t]
        put(r, "cmd/scan", "\n".join(t) + "\n")
    return f


# ---- all-pass: each button accepted, exact command, counter spent
for b, cmd in (("scrub-queue", ["/usr/local/bin/nas-maint", "run", "scrub"]),
               ("short-queue", ["/usr/local/bin/nas-maint", "run", "short"]),
               ("scrub-now", ["/usr/local/bin/nas-maint", "run", "scrub", "--force"]),
               ("short-now", ["/usr/local/bin/nas-maint", "run", "short", "--force"]),
               ("backup-now", ["/usr/local/bin/nas-backup", "run", "--force"])):
    r = setup()
    ok(preview(r, MON)[b] == "allowed", "all-pass preview %s" % b)
    ok(not any(a[0].endswith("systemd-run") for a in argv_log(r)), "preview ran a command")
    ok(open(os.path.join(r, "var/lib/nas-remote/last-accepted")).read() == "0\n",
       "preview wrote last-accepted")
    la = press(r, b, MON)
    ok(last_code(la) == "allowed", "all-pass press %s" % b)
    runs = [a for a in argv_log(r) if a[0].endswith("systemd-run")]
    ok(len(runs) == 1 and runs[0][-len(cmd):] == cmd and runs[0][-len(cmd) - 1] == "--",
       "%s command: %s" % (b, runs))
    ok(any(a.startswith("--unit=remote-press-%s-" % b) for a in runs[0]) if runs else False,
       "%s unit name" % b)
    ok(open(os.path.join(r, "var/lib/nas-remote/last-accepted")).read() == "%d\n" % MON,
       "%s last-accepted" % b)
    aud = open(os.path.join(r, "var/log/nas-remote/audit.log")).read()
    ok(aud.count("\n") == 1 and ("handed off %s:" % b) in aud and "spool remote" in aud,
       "%s audit line" % b)
    # a second press inside 24 h: counter, and no source command forked
    open(os.path.join(r, "argv.log"), "w").close()
    la = press(r, b, MON + 3600)
    ok(la.get("refused", {}).get("code") == "counter"
       and la.get("handed_off", {}).get("button") == b,
       "%s: second press keeps the handed-off record and refuses counter" % b)
    ok(argv_log(r) == [], "%s: counter refusal forked %s" % (b, argv_log(r)))
    shutil.rmtree(r)

# ---- one known-bad case per guard row (missing, unparseable, timeout)
case("counter recent", text("var/lib/nas-remote/last-accepted", "%d\n" % (MON - 100)), "counter")
case("counter missing", rm("var/lib/nas-remote/last-accepted"), "counter")
case("counter garbage", text("var/lib/nas-remote/last-accepted", "x\n"), "counter")


# The repo's tmpfiles lines for /var/lib/nas-remote seed a missing counter
# file that the handler accepts. Only those lines go in the scratch conf:
# the full nas-gui.conf names users the scratch root has no passwd for.
def tmpfiles_seed(r):
    os.remove(os.path.join(r, "var/lib/nas-remote/last-accepted"))
    conf = os.path.join(r, "seed.conf")
    lines = [l for l in open(os.path.join(top, "etc/tmpfiles.d/nas-gui.conf"), encoding="utf-8")
             if l.split()[1:2] and l.split()[1].startswith("/var/lib/nas-remote")]
    put(r, "seed.conf", "".join(lines))
    subprocess.run(["systemd-tmpfiles", "--create", "--root=" + r, conf],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)


r = setup()
tmpfiles_seed(r)
ok(readf(r, "var/lib/nas-remote/last-accepted") == "0", "tmpfiles seeds last-accepted as 0: %r"
   % readf(r, "var/lib/nas-remote/last-accepted"))
shutil.rmtree(r)
case("counter seeded by tmpfiles", tmpfiles_seed, "allowed")
case("ntp no", text("cmd/ntp", "no\n"), "ntp")
case("ntp missing", rm("cmd/ntp"), "ntp")
case("ntp timeout", timeout("ntp"), "ntp")
case("ntp no newline", text("cmd/ntp", "yes"), "ntp")
# synchronized once this boot (timesyncd's file) passes, without timedatectl
r = setup()
text("cmd/ntp", "no\n")(r)
os.makedirs(os.path.join(r, "run/systemd/timesync"))
text("run/systemd/timesync/synchronized", "")(r)
ok(preview(r, MON)["scrub-queue"] == "allowed", "ntp no, but synchronized this boot: allowed")
ok(not any("timedatectl" in a[0] for a in argv_log(r)),
   "synchronized file present: timedatectl not run: %s" % argv_log(r))
shutil.rmtree(r)
case("running sentinel", text("run/nas-maint.running", ""), "in-progress")
def held(r):
    s = os.stat(os.path.join(r, "var/lib/nas-maint/.run.lock"))
    with open(os.path.join(r, "proc/locks"), "a") as f:
        f.write("9: FLOCK  ADVISORY  WRITE 4242 %02x:%02x:%d 0 EOF\n"
                % (os.major(s.st_dev), os.minor(s.st_dev), s.st_ino))
case("run lock held", held, "in-progress")
case("run lock file missing", rm("var/lib/nas-maint/.run.lock"), "in-progress")
case("proc locks unreadable", rm("proc/locks"), "in-progress")
case("maint unit activating", lambda r: shutil.copy(os.path.join(FIX, "active-activating.txt"),
                                                    os.path.join(r, "cmd/unit_maint")), "in-progress")
case("backup unit active", text("cmd/unit_backup", "active\n"), "in-progress")
case("unit source missing", rm("cmd/unit_backup"), "in-progress")
case("unit source timeout", timeout("unit_maint"), "in-progress")
case("maint unit failed", text("cmd/unit_maint", "failed\n"), "unit-failed")
case("failed + activating", lambda r: (put(r, "cmd/unit_maint", "failed\n"),
                                       put(r, "cmd/unit_backup", "activating\n")), "in-progress")
case("scrub in progress", scanline("scan: scrub in progress since Mon Jan 11 09:00:00 2027"), "scan")
case("resilver in progress", scanline("scan: resilver in progress since Mon Jan 11 09:00:00 2027"), "scan")
case("blocked line", sub("cmd/maint", "owed tonight: nothing", "owed tonight: nothing\nblocked: resilver in progress"), "scan")
case("note line", sub("cmd/maint", "owed tonight: nothing", "owed tonight: nothing\nnote: pool status unavailable (a resilver cannot be ruled out)"), "scan")
case("scan missing", rm("cmd/scan"), "scan")
case("scan no line", text("cmd/scan", "  pool: vault\n state: ONLINE\n"), "scan")
case("maint missing", rm("cmd/maint"), "scan")
case("scrub suspended", sub("cmd/maint", "scrub: next due 2027-01-03 03:00",
                            "scrub: next due 2027-01-03 03:00 -- suspended until 2027-01-20 03:00"),
     "suspended", ["scrub-queue", "scrub-now"])
case("other task suspended (queue)", sub("cmd/maint", "scrub: next due 2027-01-03 03:00",
                                         "scrub: next due 2027-01-03 03:00 -- suspended until 2027-01-20 03:00"),
     "maint-suspended", ["short-queue"])
case("short skipped", sub("cmd/maint", "short: next due 2026-12-20 03:00",
                          "short: next due 2026-12-20 03:00 -- last cycle skipped (2026-12-20 03:00)"),
     "suspended", ["short-queue", "short-now"])
case("maint unparseable", text("cmd/maint", "schedule not initialised -- no run has happened yet\n"),
     "suspended", MAINT)
case("backup suspended", sub("cmd/backup", "status              : not suspended",
                             "status              : suspended until 2027-01-20 03:00"),
     "suspended", ["backup-now"])
case("backup skipped", sub("cmd/backup", "(satisfied)", "(skipped)"), "suspended", ["backup-now"])
case("backup status missing", rm("cmd/backup"), "suspended", ["backup-now"])
case("backup status timeout", timeout("backup"), "suspended", ["backup-now"])
QUEUE = ["scrub-queue", "short-queue"]
NOW = ["scrub-now", "short-now"]
case("owed forced", sub("cmd/maint", "owed tonight: nothing\nowed now: nothing",
                        "owed tonight: short (short forced by operator)\n"
                        "owed now: short (short forced by operator)"), "owed", MAINT)
# Saturday: Sunday's short is owed at the next window but not now. Queue
# buttons read the window line, now buttons the now line.
case("owed tonight only, queue", sub("cmd/maint", "owed tonight: nothing", "owed tonight: short"),
     "owed", QUEUE)
case("owed tonight only, now", sub("cmd/maint", "owed tonight: nothing", "owed tonight: short"),
     "allowed", NOW)
case("owed now only, now", sub("cmd/maint", "owed now: nothing", "owed now: scrub"), "owed", NOW)
case("owed now only, queue", sub("cmd/maint", "owed now: nothing", "owed now: scrub"),
     "allowed", QUEUE)
case("owed tonight line missing", sub("cmd/maint", "owed tonight: nothing\n", ""), "owed", QUEUE)
case("owed now line missing", sub("cmd/maint", "owed now: nothing\n", ""), "owed", NOW)
case("pool degraded", text("cmd/health", "DEGRADED\n"), "pool", MAINT)
case("pool missing", rm("cmd/health"), "pool", MAINT)
case("pool timeout", timeout("health"), "pool", MAINT)
case("scrub recent", scanline("scan: scrub repaired 0B in 00:01:25 with 0 errors on Sat Jan  9 00:25:27 2027"),
     "scrub-recent", ["scrub-queue", "scrub-now"])
case("scrub line resilvered", scanline("scan: resilvered 1.2T in 10:00:00 with 0 errors on Sun Dec 13 00:25:27 2026"),
     "scrub-recent", ["scrub-queue", "scrub-now"])
case("scrub line days", scanline("scan: scrub repaired 0B in 1 days 02:00:00 with 0 errors on Sun Dec 13 00:25:27 2026"),
     "scrub-recent", ["scrub-queue", "scrub-now"])
case("scrub took 4 h", scanline("scan: scrub repaired 0B in 04:00:00 with 0 errors on Sun Dec 13 00:25:27 2026"),
     "scrub-duration", ["scrub-queue", "scrub-now"])
case("scrub took 3:59:59", scanline("scan: scrub repaired 0B in 03:59:59 with 0 errors on Sun Dec 13 00:25:27 2026"),
     "allowed", ["scrub-queue", "scrub-now"])
case("backup recent", text("cmd/snapshots", "vault/os-backups/os-root@2027-01-08T030000\n"),
     "backup-recent", ["backup-now"])
case("backup no tags", text("cmd/snapshots", "vault/os-backups/os-root@manual-1\n"),
     "backup-recent", ["backup-now"])
case("backup snaps missing", rm("cmd/snapshots"), "backup-recent", ["backup-now"])

# ---- clock windows (faked local time, incl. the 2027-03-14 DST week)
for label, t, b, want in (
        ("backup Mon 05:59", at(2027, 1, 11, 5, 59), "backup-now", "night"),
        ("backup Mon 06:00", at(2027, 1, 11, 6, 0), "backup-now", "allowed"),
        ("backup Mon 23:59", at(2027, 1, 11, 23, 59), "backup-now", "allowed"),
        ("backup Tue 00:00", at(2027, 1, 12, 0, 0), "backup-now", "night"),
        ("backup Tue 06:00", at(2027, 1, 12, 6, 0), "backup-now", "backup-window"),
        ("backup DST Mon 06:00", at(2027, 3, 15, 6, 0), "backup-now", "allowed"),
        ("backup DST Mon 05:59", at(2027, 3, 15, 5, 59), "backup-now", "night"),
        ("now 05:59", at(2027, 1, 11, 5, 59), "short-now", "night"),
        ("now 06:00", at(2027, 1, 11, 6, 0), "short-now", "allowed"),
        ("now 17:59", at(2027, 1, 11, 17, 59), "short-now", "allowed"),
        ("now 18:00", at(2027, 1, 11, 18, 0), "short-now", "now-window"),
        ("now Thu 11:59", at(2027, 1, 14, 11, 59), "short-now", "allowed"),
        ("now Thu 12:00", at(2027, 1, 14, 12, 0), "short-now", "thu-fri"),
        ("now Fri 05:59", at(2027, 1, 15, 5, 59), "short-now", "night"),
        ("now Fri 06:00", at(2027, 1, 15, 6, 0), "short-now", "allowed"),
        ("now DST Sun 06:00", at(2027, 3, 14, 6, 0), "short-now", "allowed"),
        ("queue Mon 05:59", at(2027, 1, 11, 5, 59), "short-queue", "night"),
        ("queue Mon 06:00", at(2027, 1, 11, 6, 0), "short-queue", "allowed"),
        ("queue Wed 23:59", at(2027, 1, 13, 23, 59), "short-queue", "allowed"),
        ("queue Thu 06:00", at(2027, 1, 14, 6, 0), "short-queue", "queue-night"),
        ("queue Sun 23:59", at(2027, 1, 10, 23, 59), "short-queue", "queue-night"),
        ("queue next Fri", at(2027, 1, 14, 10, 0), "short-queue", "queue-night"),
        ("queue next Sat", at(2027, 1, 15, 10, 0), "short-queue", "queue-night"),
        ("queue next Sun", at(2027, 1, 9, 10, 0), "short-queue", "queue-night"),
        ("queue next Mon", at(2027, 1, 10, 10, 0), "short-queue", "queue-night"),
        ("queue Sat before long anchor", at(2027, 1, 16, 10, 0), "short-queue", "queue-night"),
        ("queue DST Mon", at(2027, 3, 15, 10, 0), "short-queue", "allowed")):
    case(label, nop, want, [b], t)

# ---- spool: hostile entries are dropped without being followed
def spool_run(make, now=MON):
    r = setup()
    sp = os.path.join(r, "run/nas-spool/remote")
    make(r, sp)
    drain(r, now)
    la = {}
    p = os.path.join(r, "var/lib/nas-conky/export/last-action.json")
    if os.path.exists(p):
        la = json.load(open(p))
    return r, sp, la


def target(r):
    t = os.path.join(r, "target")
    put(r, "target", "short-queue")
    return t


r, sp, la = spool_run(lambda r, sp: os.symlink(target(r), os.path.join(sp, "x")))
ok(os.listdir(sp) == [] and la == {} and open(os.path.join(r, "target")).read() == "short-queue",
   "symlink dropped, target untouched")
shutil.rmtree(r)
r, sp, la = spool_run(lambda r, sp: os.mkfifo(os.path.join(sp, "x")))
ok(os.listdir(sp) == [] and la == {}, "FIFO dropped")
shutil.rmtree(r)
def wrong_owner(r, sp):
    put(r, "run/nas-spool/remote/x", "short-queue")
    os.chown(os.path.join(sp, "x"), 65534, 65534)
r, sp, la = spool_run(wrong_owner)
ok(os.listdir(sp) == [] and la == {}, "wrong-owner file dropped")
shutil.rmtree(r)
r, sp, la = spool_run(lambda r, sp: put(r, "run/nas-spool/remote/x", "short-queue" + " " * 30))
ok(os.listdir(sp) == [] and la == {}, "oversized file dropped")
# Dropped by the size gate, never read: a 31-byte wrong word would be read
# and counted `unknown` (the inexact-word case below).
c = readf(r, "run/nas-remote/handler-counts")
ok(c is None or "unknown" not in json.loads(c), "oversized file never read: %s" % c)
shutil.rmtree(r)
r, sp, la = spool_run(lambda r, sp: put(r, "run/nas-spool/remote/x", "short-queue "))
ok(os.listdir(sp) == [] and la == {}, "inexact word dropped")
c = json.load(open(os.path.join(r, "run/nas-remote/handler-counts")))
ok(c == {"unknown": 1}, "inexact word counted unknown: %s" % c)
shutil.rmtree(r)
def nested(r, sp):
    os.makedirs(os.path.join(sp, "d/e"))
    put(r, "run/nas-spool/remote/d/e/f", "short-queue")
r, sp, la = spool_run(nested)
ok(os.listdir(sp) == [] and la == {}, "directory removed")
shutil.rmtree(r)
r, sp, la = spool_run(lambda r, sp: put(r, "run/nas-spool/remote/x", "short-queue\n"))
ok(os.listdir(sp) == [] and last_code(la) == "allowed", "word + newline accepted")
shutil.rmtree(r)
r, sp, la = spool_run(lambda r, sp: put(r, "run/nas-spool/web/x", "short-queue"))
ok(last_code(la) == "allowed" and "spool web" in open(os.path.join(r, "var/log/nas-remote/audit.log")).read(),
   "web spool drained and audited")
shutil.rmtree(r)
def bad_owner(r, sp):
    put(r, "run/nas-spool/remote/x", "short-queue")
    os.chown(sp, 65534, 65534)


def bad_mode(r, sp):
    put(r, "run/nas-spool/remote/x", "short-queue")
    os.chmod(sp, 0o755)


def dir_link(r, sp):
    os.rmdir(sp)
    os.makedirs(os.path.join(r, "elsewhere"), 0o700)
    put(r, "elsewhere/x", "short-queue")
    os.symlink(os.path.join(r, "elsewhere"), sp)


for label, make in (("wrong-owner spool dir", bad_owner), ("spool dir mode 0755", bad_mode),
                    ("spool dir symlink", dir_link)):
    r, sp, la = spool_run(make)
    q = [n for n in os.listdir(os.path.join(r, "run/nas-spool")) if n.startswith("quarantine-remote-")]
    ok(len(q) == 1 and not os.path.lexists(sp), "%s quarantined" % label)
    ok(stat.S_IMODE(os.stat(os.path.join(r, "run/nas-spool", q[0])).st_mode) == 0o700 if q else False,
       "%s quarantine dir 0700" % label)
    ok(any(a[:2] == ["/usr/bin/systemd-tmpfiles", "--create"] for a in argv_log(r)),
       "%s: tmpfiles recreate called" % label)
    ok(la == {}, "%s: nothing pressed" % label)
    shutil.rmtree(r)

# ---- last-action keeps both records; a refusal never hides a press
r = setup()
press(r, "short-queue", MON)
la = press(r, "backup-now", MON + 60)
ok(la.get("handed_off", {}).get("button") == "short-queue" and la["refused"]["code"] == "counter",
   "last-action two records: %s" % la)
shutil.rmtree(r)

# ---- a start that fails or times out is recorded as failed
for marker in ("systemd-run.fail", "systemd-run.timeout"):
    r = setup()
    put(r, "cmd/" + marker, "")
    la = press(r, "short-queue", MON)
    aud = open(os.path.join(r, "var/log/nas-remote/audit.log")).read()
    ok(la.get("handed_off", {}).get("failed") is True and "start FAILED" in aud,
       "%s: handed_off.failed and audit 'start FAILED' (%s)" % (marker, la))
    shutil.rmtree(r)
r = setup()
la = press(r, "short-queue", MON)
ok(la.get("handed_off", {}).get("button") == "short-queue" and "failed" not in la["handed_off"],
   "clean start: no failed flag (%s)" % la)
shutil.rmtree(r)

# ---- test pause: <pause>.reached appears only after the last scan, and
# nothing is scanned while it holds. A FIFO at the counts lock blocks the
# handler inside pass 1 (count_refusal opens it for the inexact word), so
# a marker created before the scan is caught, not raced.
def wait_for(cond, secs):
    end = time.time() + secs
    while time.time() < end:
        if cond():
            return True
        time.sleep(0.05)
    return cond()


r = setup()
pause = os.path.join(r, "pause")
reached = pause + ".reached"
spool = os.path.join(r, "run/nas-spool/remote")
os.mkfifo(os.path.join(r, "run/nas-remote/handler-counts.lock"))
put(r, "run/nas-spool/remote/a", "probe")
put(r, "pause", "")
e = dict(env(r, MON), NAS_REMOTE_TEST_PAUSE=pause)
proc = subprocess.Popen([sys.executable, "-I", SCRIPT], env=e)
rd = None
try:
    time.sleep(1)
    ok(proc.poll() is None and not os.path.exists(reached),
       "pause: blocked in pass 1, no marker yet (%s, %s)" % (proc.poll(), os.path.exists(reached)))
    rd = os.open(os.path.join(r, "run/nas-remote/handler-counts.lock"), os.O_RDONLY | os.O_NONBLOCK)
    got = wait_for(lambda: os.path.exists(reached), 10)
    ok(got and os.listdir(spool) == [], "pause: marker after the last scan, spool drained (%s)" % got)
    put(r, "run/nas-spool/remote/b", "probe")
    os.remove(pause)
    try:
        rc = proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        rc = None
    ok(rc == 0, "pause: released handler exits 0 (%s)" % rc)
    ok(os.listdir(spool) == ["b"], "pause: nothing scanned while held: %s" % os.listdir(spool))
    ok(not os.path.exists(reached), "pause: marker removed on release")
    ok(readf(r, "run/nas-remote/handler-counts") == '{"unknown": 1}',
       "pause: the block was pass 1's refusal count: %r" % readf(r, "run/nas-remote/handler-counts"))
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
    if rd is not None:
        os.close(rd)
    shutil.rmtree(r)

print("HANDLER_TESTS: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY
