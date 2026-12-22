#!/bin/sh
# GATE_TESTS.sh -- fixture suite for nas-remote-gate and nas-remote-summary
# (GUI plan Part 4).
#
#   sh GATE_TESTS.sh
#   GATE=/path/to/gate SUMMARY=/path/to/summary sh GATE_TESTS.sh
#
# Scratch test roots only; the live spool, export tree and audit log are
# never touched.
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -I - "$here" <<'PY'
import json, os, shutil, subprocess, sys, tempfile, time

here = sys.argv[1]
top = os.path.normpath(os.path.join(here, "..", ".."))
GATE = os.environ.get("GATE") or os.path.join(top, "usr/local/sbin/nas-remote-gate")
SUMMARY = os.environ.get("SUMMARY") or os.path.join(top, "usr/local/bin/nas-remote-summary")

passed = failed = 0


def ok(cond, name):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("FAIL: " + name)


def setup():
    r = tempfile.mkdtemp(prefix="gate-tests.")
    for d in ("var/lib/nas-conky/export", "run/nas-remote", "var/log/nas-remote",
              "run/nas-demand/remote"):
        os.makedirs(os.path.join(r, d))
    for d in ("remote", "remote-tmp"):
        os.makedirs(os.path.join(r, "run/nas-spool", d), 0o700)
    ex = os.path.join(r, "var/lib/nas-conky/export")
    open(os.path.join(ex, "export.json"), "w").write('{"written":1}')
    open(os.path.join(ex, "panel.png"), "wb").write(b"\x89PNG\x00\x01binary")
    open(os.path.join(ex, "last-action.json"), "w").write('{"refused":{}}')
    return r


def gate(r, word, clock=1000.0):
    env = {"NAS_GATE_TEST_ROOT": r, "NAS_GATE_TEST_CLOCK": str(clock), "PATH": "/usr/bin:/bin"}
    if word is not None:
        env["SSH_ORIGINAL_COMMAND"] = word
    res = subprocess.run([sys.executable, "-I", GATE], env=env, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, timeout=30)
    return res.returncode, res.stdout, res.stderr


def state(r):
    try:
        return json.load(open(os.path.join(r, "run/nas-spool/remote-tmp/gate-state")))
    except OSError:
        return {}


def spool(r):
    return os.listdir(os.path.join(r, "run/nas-spool/remote"))


def summary(r):
    env = dict(os.environ, NAS_REMOTE_TEST_ROOT=r, NAS_REMOTE_TEST_UID_NAS_REMOTE="0")
    subprocess.run([sys.executable, "-I", SUMMARY], env=env, timeout=30)
    try:
        return open(os.path.join(r, "var/log/nas-remote/audit.log")).read().splitlines()
    except OSError:
        return []


# ---- allowed words
r = setup()
rc, o, e = gate(r, "get-all")
want = b"".join(b"%s %d\n%s" % (n.encode(), len(d), d) for n, d in (
    ("export.json", b'{"written":1}'), ("panel.png", b"\x89PNG\x00\x01binary"),
    ("last-action.json", b'{"refused":{}}')))
head, _, rest = o.partition(want)
clk = rest.split(b"\n", 1)
ok(rc == 0 and head == b"" and clk[0].startswith(b"clock ") and e == b""
   and len(clk) == 2 and len(clk[1]) == int(clk[0][6:])
   and abs(float(clk[1]) - time.time()) < 5, "get-all stream, then a clock frame")
ok(gate(r, "get-export", 1001)[1] == b'{"written":1}', "get-export")
ok(gate(r, "get-panel", 1002)[1] == b"\x89PNG\x00\x01binary", "get-panel")
ok(gate(r, "get-last-action", 1003)[1] == b'{"refused":{}}', "get-last-action")
os.remove(os.path.join(r, "var/lib/nas-conky/export/last-action.json"))
ok(b"last-action.json 0\nclock " in gate(r, "get-all", 1004)[1], "get-all with no last action")
rc, o, e = gate(r, "short-queue", 1005)
ok(o == b"queued\n" and len(spool(r)) == 1, "button queued")
ent = spool(r)[0]
ok(open(os.path.join(r, "run/nas-spool/remote", ent)).read() == "short-queue", "spool entry is the word")
ok(oct(os.stat(os.path.join(r, "run/nas-spool/remote", ent)).st_mode & 0o777) == "0o600", "entry 0600")
ok(gate(r, "scrub-now", 1006)[1] == b"busy\n" and len(spool(r)) == 1, "one pending: busy")
ok(os.listdir(os.path.join(r, "run/nas-spool/remote-tmp")) == ["gate.lock", "gate-state"] or
   sorted(os.listdir(os.path.join(r, "run/nas-spool/remote-tmp"))) == ["gate-state", "gate.lock"],
   "remote-tmp holds only the gate's files")
shutil.rmtree(r)

# ---- refusals: argument, long string, metacharacter, unknown, none
r = setup()
for i, (word, reason) in enumerate((("get-all x", "unknown"), ("a" * 40, "oversize"),
                                    ("get-all;id", "unknown"), ("$(id)", "unknown"),
                                    ("bogus", "unknown"), ("ack", "unknown"), ("suspend", "unknown"),
                                    ("skip", "unknown"), ("SCRUB-NOW", "unknown"),
                                    ("short-queue\n", "unknown"), (None, "unknown"))):
    rc, o, e = gate(r, word, 2000 + i)
    ok(rc == 1 and o == b"refused\n" and spool(r) == [], "refused: %r" % word)
ok(state(r).get("counts") == {"unknown": 10, "oversize": 1}, "refusal counts: %s" % state(r).get("counts"))
shutil.rmtree(r)

# ---- token bucket: 10 at once, then busy, refill 1 per second
r = setup()
res = [gate(r, "get-export", 5000.0)[1] for _ in range(12)]
ok(res[:10] == [b'{"written":1}'] * 10 and res[10:] == [b"busy\n"] * 2, "burst of 10 then busy")
ok(gate(r, "short-queue", 5000.5)[1] == b"busy\n" and spool(r) == [], "busy touches no spool")
ok(gate(r, "get-export", 5001.6)[1] == b'{"written":1}', "refilled after 1 s")
ok(gate(r, "get-export", 5001.7)[1] == b"busy\n", "only one token refilled")
ok(state(r)["counts"].get("rate") == 4, "rate counted: %s" % state(r)["counts"])
# sustained 60 per minute passes
r2 = setup()
res = [gate(r2, "get-export", 9000.0 + i)[1] for i in range(60)]
ok(all(x == b'{"written":1}' for x in res), "60 per minute at 1/s all served")
shutil.rmtree(r)
shutil.rmtree(r2)

# ---- summary: one line per minute, zeroed after, nothing when zero
r = setup()
for i in range(25):
    gate(r, "bogus", 3000 + i)
lines = summary(r)
ok(len(lines) == 1 and "gate refused in the last minute: unknown=25" in lines[0], "gate summary: %s" % lines)
ok(state(r).get("counts") == {}, "gate counts zeroed")
ok(summary(r) == lines, "no line when counts are zero")
open(os.path.join(r, "run/nas-remote/handler-counts"), "w").write('{"counter": 3, "night": 1}')
open(os.path.join(r, "run/nas-remote/handler-counts.lock"), "w").close()
lines = summary(r)
ok(len(lines) == 2 and lines[1].endswith("handler refused in the last minute: counter=3 night=1"),
   "handler summary: %s" % lines[-1:])
ok(json.load(open(os.path.join(r, "run/nas-remote/handler-counts"))) == {}, "handler counts zeroed")
shutil.rmtree(r)

# ---- summary leaves a symlinked or foreign-owned counter file alone
for label in ("symlink", "other owner"):
    r = setup()
    gate(r, "bogus")
    st = os.path.join(r, "run/nas-spool/remote-tmp/gate-state")
    victim = os.path.join(r, "victim")
    open(victim, "w").write('{"counts": {"unknown": 7}}')
    os.remove(st)
    if label == "symlink":
        os.symlink(victim, st)
    else:
        shutil.copy(victim, st)
        os.chown(st, 65534, 65534)
    before = open(victim).read()
    lines = summary(r)
    ok(open(victim).read() == before, "%s: target unchanged" % label)
    if label == "other owner":
        ok(json.load(open(st)) == {"counts": {"unknown": 7}}, "%s: file unchanged" % label)
    ok(len(lines) == 1 and "left alone" in lines[0], "%s: logged once: %s" % (label, lines))
    shutil.rmtree(r)

# ================================================================ watch
import threading, time

LIVE_FIX = json.load(open(os.path.join(here, "fixtures/live/live.json")))


def live_setup(r, seq=1):
    os.makedirs(os.path.join(r, "run/nas-live"), exist_ok=True)
    os.makedirs(os.path.join(r, "opt/nas-gui"), exist_ok=True)
    shutil.copy(os.path.join(here, "export-allowlist"), os.path.join(r, "opt/nas-gui/"))
    put_live(r, seq)


def put_live(r, seq, extra=None):
    rec = dict(LIVE_FIX, seq=seq, planted_unknown="x")
    rec.update(extra or {})
    tmp = os.path.join(r, "run/nas-live/live.json.tmp")
    json.dump(rec, open(tmp, "w"))
    os.rename(tmp, os.path.join(r, "run/nas-live/live.json"))


def gate_copy(edit):
    """A scratch copy of the gate with one edit, beside links to the
    repo's shared modules (the gate loads ../lib/nas-stack/*.py)."""
    t = tempfile.mkdtemp(prefix="gate-copy.")
    os.makedirs(os.path.join(t, "usr/local/sbin"))
    os.makedirs(os.path.join(t, "usr/local/lib/nas-stack"))
    for mod in ("allowlist.py", "demand.py"):
        os.symlink(os.path.join(top, "usr/local/lib/nas-stack", mod),
                   os.path.join(t, "usr/local/lib/nas-stack", mod))
    src = open(GATE).read()
    old, new = edit
    ok(src.count(old) == 1, "planted edit anchor: %r" % old)
    open(os.path.join(t, "usr/local/sbin/gate"), "w").write(src.replace(old, new))
    return t, os.path.join(t, "usr/local/sbin/gate")


class Watch:
    def __init__(self, r, second, gate_path=GATE, clock=7000.0, extra=None):
        env = {"NAS_GATE_TEST_ROOT": r, "NAS_GATE_TEST_CLOCK": str(clock),
               "NAS_GATE_TEST_SECOND": str(second), "SSH_ORIGINAL_COMMAND": "watch",
               "PATH": "/usr/bin:/bin"}
        env.update(extra or {})
        self.p = subprocess.Popen([sys.executable, "-I", gate_path], env=env, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE)
        self.frames, self.raw, self.done = [], b"", False
        self.t = threading.Thread(target=self.read, daemon=True)
        self.t.start()

    def read(self):
        f = self.p.stdout
        try:
            while True:
                head = f.readline()
                if not head:
                    break
                if head == b"busy\n":
                    self.raw = head
                    break
                name, n = head.decode().split(" ")
                data = f.read(int(n))
                self.frames.append((time.monotonic(), name, data))
        except (OSError, ValueError):
            pass                # the test closed the pipe (client gone)
        self.done = True

    def names(self):
        return [f[1] for f in self.frames]

    def wait(self, secs):
        end = time.monotonic() + secs
        while time.monotonic() < end and not self.done:
            time.sleep(0.01)
        return self.done

    def stop(self):
        if self.p.poll() is None:
            self.p.kill()
        self.p.wait()


# ---- framing, filtering, change-only sends, keepalive
r = setup()
live_setup(r)
w = Watch(r, 0.01)
time.sleep(0.6)                 # 60 gate seconds, nothing changes
names = w.names()
ok(names[:5] == ["export.json", "panel.png", "last-action.json", "clock", "live.json"],
   "first frames: %s" % names[:5])
ok(w.frames[0][2] == b'{"written":1}' and w.frames[1][2] == b"\x89PNG\x00\x01binary", "export files as get-all")
rec = json.loads(w.frames[4][2])
ok(rec.get("seq") == 1 and "planted_unknown" not in rec and rec["lua"] == LIVE_FIX["lua"],
   "live frame filtered by the live section")
ok(names.count("live.json") == 1, "unchanged seq: no further live frame: %d" % names.count("live.json"))
alone = names[5:]
ok(3 <= len(alone) <= 7 and set(alone) == {"clock"}, "keepalive clock about every 10 gate s: %s" % alone)
put_live(r, 2)
time.sleep(0.1)
ok(w.names()[len(names):][:2] == ["clock", "live.json"] and json.loads(w.frames[-1][2])["seq"] == 2,
   "changed seq: clock then live: %s" % w.names()[len(names):])
os.utime(os.path.join(r, "var/lib/nas-conky/export/panel.png"), ns=(1, 1))
time.sleep(0.1)
ok("panel.png" in w.names()[len(names) + 2:], "changed mtime: file resent")
w.stop()
ok(state(r).get("streams") == {"start": 1}, "stream start counted apart: %s" % state(r).get("streams"))
ok(not state(r).get("counts"), "a stream is not a refusal: %s" % state(r).get("counts"))
shutil.rmtree(r)

# ---- client gone: a write error ends the gate
r = setup()
live_setup(r)
w = Watch(r, 0.01)
time.sleep(0.2)
w.p.stdout.close()
put_live(r, 5)                  # next live frame hits the closed pipe
try:
    rc = w.p.wait(timeout=5)
except subprocess.TimeoutExpired:
    rc = None
ok(rc is not None, "EPIPE ends the stream (rc %s)" % rc)
ok(w.p.stderr.read() == b"", "no traceback on EPIPE")
w.stop()
shutil.rmtree(r)

# ---- cap: ends at 900 gate seconds
r = setup()
live_setup(r)
w = Watch(r, 0.001)
ok(w.wait(5) and w.p.wait(timeout=5) == 0, "cap ends the stream at 900 gate s")
el = w.frames[-1][0] - w.frames[0][0] if w.frames else 0
ok(0.7 <= el <= 3, "cap after about 900 x 0.001 s: %.2f" % el)
ok(state(r).get("streams") == {"start": 1, "cap": 1}, "cap counted: %s" % state(r).get("streams"))
w.stop()
shutil.rmtree(r)

# ---- two streams at most; the third gets busy
r = setup()
live_setup(r)
a, b = Watch(r, 0.01, clock=7000.0), Watch(r, 0.01, clock=7001.0)
time.sleep(0.3)
c = Watch(r, 0.01, clock=7002.0)
c.wait(3)
ok(c.raw == b"busy\n" and c.p.wait(timeout=5) == 1, "third stream busy: %r" % c.raw)
ok(not a.done and not b.done, "first two still streaming")
ok(state(r).get("streams") == {"start": 2, "busy": 1}, "busy counted: %s" % state(r).get("streams"))
a.stop()
b.stop()
c.stop()
d = Watch(r, 0.01, clock=7003.0)
time.sleep(0.2)
ok("live.json" in d.names(), "slot frees when a stream ends")
d.stop()
lines = summary(r)
ok(len(lines) == 1 and "gate streams in the last minute: busy=1 start=3" in lines[0]
   and "refused" not in lines[0], "summary streams line: %s" % lines)
ok(state(r).get("streams") == {}, "stream counts zeroed")
shutil.rmtree(r)

# ---- controls: each check fails on a gate with its code path removed
r = setup()
live_setup(r)
t, g = gate_copy(("WATCH_KEEPALIVE = 10 ", "WATCH_KEEPALIVE = 10 ** 9 "))
w = Watch(r, 0.01, gate_path=g)
time.sleep(0.6)
ok(w.names()[5:] == [], "control: keepalive removed, no lone clock frame: %s" % w.names()[5:])
w.stop()
shutil.rmtree(t)
t, g = gate_copy(("WATCH_CAP = 900 ", "WATCH_CAP = 900 ** 3 "))
w = Watch(r, 0.001, gate_path=g)
ok(not w.wait(3), "control: cap removed, stream still open after 3 s")
w.stop()
shutil.rmtree(t)
t, g = gate_copy(("fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)", "pass"))
ws = [Watch(r, 0.01, gate_path=g, clock=8000.0 + i) for i in range(3)]
time.sleep(0.4)
ok(ws[2].raw == b"" and "live.json" in ws[2].names(), "control: slot lock removed, third streams")
for x in ws:
    x.stop()
shutil.rmtree(t)
shutil.rmtree(r)

# ---- GUI demand: get-* words touch run/nas-demand/remote/seen, and create
# wake when seen was absent or over 180 s old by the WALL clock (the fake
# gate clock must not matter); watch touches once per 10 gate seconds
r = setup()
dem = os.path.join(r, "run/nas-demand/remote")
seen, wake = os.path.join(dem, "seen"), os.path.join(dem, "wake")


def rm(path):
    """Remove if present (a control run against old code made nothing)."""
    if os.path.exists(path):
        os.remove(path)


def age(path, at):
    """Set path's mtime, creating it first if absent."""
    open(path, "a").close()
    os.utime(path, (at, at))


gate(r, "get-export", 2000)
ok(os.path.exists(seen) and os.path.exists(wake), "get-export: seen and wake created")
rm(wake)
now = time.time()
age(seen, now - 60)
gate(r, "get-all", 9e9)
ok(time.time() - os.stat(seen).st_mtime < 5 and not os.path.exists(wake),
   "get-all 60 s after seen (fake clock far ahead): seen touched, no wake")
age(seen, now - 200)
gate(r, "get-panel", 2001)
ok(os.path.exists(wake), "get-panel 200 s after seen (fake clock barely moved): wake")
rm(wake)
age(seen, now - 200)
gate(r, "scrub-queue", 2003)
ok(not os.path.exists(wake), "a button word records no demand")
shutil.rmtree(dem)
ok(gate(r, "get-export", 2004)[1] == b'{"written":1}', "demand dir missing: get-export still answers")
ok(state(r).get("faults") == {"demand": 1}, "failed record counted once: %s" % state(r).get("faults"))
lines = summary(r)
ok(any("gate faults in the last minute: demand=1" in l for l in lines), "summary faults line: %s" % lines)
shutil.rmtree(r)


def watch_touches(gate_path=GATE):
    r = setup()
    live_setup(r)
    log = os.path.join(r, "touch.log")
    w = Watch(r, 0.02, gate_path=gate_path, extra={"NAS_GATE_TEST_TOUCHLOG": log})
    time.sleep(25 * 0.02 + 0.1)
    w.stop()
    n = len(open(log).read().splitlines()) if os.path.exists(log) else 0
    shutil.rmtree(r)
    return n


n = watch_touches()
ok(2 <= n <= 3, "watch of 25 gate seconds: %d demand records (2-3)" % n)
t, g = gate_copy(("DEMAND_TOUCH = 10 ", "DEMAND_TOUCH = 10 ** 9 "))
n = watch_touches(g)
ok(n == 1, "control: stream touch interval removed, only the start records: %d" % n)
shutil.rmtree(t)

print("GATE_TESTS: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY
