#!/bin/sh
# WEB_TESTS.sh -- HTTP-level suite for nas-web and the device helper
# (GUI plan Parts 3 and 4, device side).
#
#   sh WEB_TESTS.sh
#   WEB=/path/to/nas-web HELPER=/path/to/nas-remote-helper sh WEB_TESTS.sh
#
# Both servers run on 127.0.0.1 ephemeral ports under scratch test roots;
# the helper runs no ssh (test mode logs the argv it would run).
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -I - "$here" <<'PY'
import base64, http.client, json, os, shutil, socket, subprocess, sys, tempfile, threading, time

here = sys.argv[1]
top = os.path.normpath(os.path.join(here, "..", ".."))
WEB = os.environ.get("WEB") or os.path.join(top, "usr/local/bin/nas-web")
HELPER = os.environ.get("HELPER") or os.path.join(top, "device/nas-remote-helper")
WWW = os.path.join(here, "www")

passed = failed = 0


def ok(cond, name):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("FAIL: " + name)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def wait_port(port):
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", port), 0.2).close()
            return True
        except OSError:
            time.sleep(0.05)
    return False


def req(port, method, path, headers=None, host=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    h = {"Host": host or "127.0.0.1:%d" % port}
    h.update(headers or {})
    c.putrequest(method, path, skip_host=True)
    for k, v in h.items():
        c.putheader(k, v)
    c.endheaders()
    r = c.getresponse()
    body = r.read()
    c.close()
    return r.status, dict(r.getheaders()), body


SECRET = "s" * 40
PNG = b"\x89PNG\r\n\x1a\nweb-tests"

# ============================================================ nas-web
r = tempfile.mkdtemp(prefix="web-tests.")
for d in ("etc/nas-stack", "opt/nas-gui", "var/lib/nas-conky/export", "run/nas-spool/web",
          "run/nas-spool/web-tmp", "cred"):
    os.makedirs(os.path.join(r, d))
shutil.copytree(WWW, os.path.join(r, "opt/nas-gui/www"))
port = free_port()
open(os.path.join(r, "etc/nas-stack/gui.conf"), "w").write("NAS_WEB_PORT=%d\n" % port)
open(os.path.join(r, "cred/secret"), "w").write(SECRET + "\n")
ex = os.path.join(r, "var/lib/nas-conky/export")
open(os.path.join(ex, "export.json"), "w").write('{"written": 5}')
open(os.path.join(ex, "panel.png"), "wb").write(PNG)
env = dict(os.environ, NAS_WEB_TEST_ROOT=r, CREDENTIALS_DIRECTORY=os.path.join(r, "cred"))
srv = subprocess.Popen([sys.executable, "-I", WEB], env=env)
try:
    ok(wait_port(port), "nas-web listens")
    tok = {"X-Nas-Token": SECRET}
    org = {"Origin": "http://127.0.0.1:%d" % port}
    st, h, b = req(port, "GET", "/")
    ok(st == 200 and b"<html" in b, "static index without token")
    ok(h.get("X-Frame-Options") == "DENY" and "frame-ancestors 'none'" in h.get("Content-Security-Policy", ""),
       "anti-framing headers")
    ok("default-src 'self'" in h.get("Content-Security-Policy", ""), "CSP default-src self")
    ok(req(port, "GET", "/app.js")[0] == 200 and req(port, "GET", "/app.css")[0] == 200, "bundle served")
    st, h, b = req(port, "GET", "/api/snapshot", tok)
    snap = json.loads(b) if st == 200 else {}
    ok(st == 200 and snap.get("export") == {"written": 5} and base64.b64decode(snap.get("panel") or "") == PNG
       and snap.get("last_action") is None, "snapshot with token")
    ok(req(port, "GET", "/api/snapshot")[0] == 403, "snapshot: missing token refused")
    ok(req(port, "GET", "/api/snapshot", {"X-Nas-Token": "x" * 40})[0] == 403, "snapshot: wrong token refused")
    ok(req(port, "GET", "/api/snapshot", tok, host="evil.example:%d" % port)[0] == 403, "wrong Host refused")
    ok(req(port, "GET", "/", None, host="127.0.0.1")[0] == 403, "Host without port refused")
    ok(req(port, "GET", "/api/snapshot", tok, host="localhost:%d" % port)[0] == 200, "localhost Host accepted")
    ok(req(port, "GET", "/../etc/passwd")[0] == 404 and req(port, "GET", "/export.json")[0] == 404,
       "no other paths")
    ok(req(port, "POST", "/api/press/short-queue", tok)[0] == 403, "POST without Origin refused")
    ok(req(port, "POST", "/api/press/short-queue", dict(tok, Origin="http://evil.example"))[0] == 403,
       "POST wrong Origin refused")
    ok(req(port, "POST", "/api/press/short-queue", org)[0] == 403, "POST without token refused")
    ok(os.listdir(os.path.join(r, "run/nas-spool/web")) == [], "refused POSTs wrote nothing")
    ok(req(port, "POST", "/api/press/ack", dict(tok, **org))[0] == 404, "ack is not a button")
    ok(req(port, "POST", "/api/press/short-queue%20x", dict(tok, **org))[0] == 404, "button with text refused")
    st, h, b = req(port, "POST", "/api/press/short-queue", dict(tok, **org))
    sp = os.listdir(os.path.join(r, "run/nas-spool/web"))
    ok(st == 200 and json.loads(b) == {"reply": "queued"} and len(sp) == 1, "press queued")
    ok(open(os.path.join(r, "run/nas-spool/web", sp[0])).read() == "short-queue", "spool entry is the word")
    ok(os.listdir(os.path.join(r, "run/nas-spool/web-tmp")) == [], "web-tmp empty after rename")
    st, h, b = req(port, "POST", "/api/press/scrub-now", dict(tok, **org))
    ok(json.loads(b) == {"reply": "busy"} and len(os.listdir(os.path.join(r, "run/nas-spool/web"))) == 1,
       "one pending: busy")
    ok(req(port, "HEAD", "/")[0] == 405 and req(port, "PUT", "/")[0] == 405, "other methods refused")
    ok(SECRET.encode() not in req(port, "GET", "/")[2] + req(port, "GET", "/app.js")[2], "secret never served")
    # ---- fonts and their licence
    for path, ctype in (("/iosevka-nas-regular.woff2", "font/woff2"), ("/iosevka-nas-bold.woff2", "font/woff2"),
                        ("/OFL.txt", "text/plain; charset=utf-8")):
        st, h, b = req(port, "GET", path)
        ok(st == 200 and h.get("Content-Type") == ctype and len(b) > 1000, "%s served as %s" % (path, ctype))
    ok(req(port, "GET", "/iosevka-nas-regular.woff2")[2][:4] == b"wOF2", "woff2 signature")
    # ---- /api/live
    ok(req(port, "GET", "/api/live")[0] == 403, "live: missing token refused")
    st, h, b = req(port, "GET", "/api/live", tok)
    ok(st == 503 and json.loads(b) == {"state": "no data"}, "live: no file gives 503 no data: %s %s" % (st, b[:60]))
    rec = json.load(open(os.path.join(here, "fixtures/live/live.json")))
    os.makedirs(os.path.join(r, "run/nas-live"))
    os.makedirs(os.path.join(r, "opt/nas-gui"), exist_ok=True)
    shutil.copy(os.path.join(here, "export-allowlist"), os.path.join(r, "opt/nas-gui/"))
    planted = dict(rec, ts=int(time.time()) - 4, planted_unknown="x")
    json.dump(planted, open(os.path.join(r, "run/nas-live/live.json"), "w"))
    st, h, b = req(port, "GET", "/api/live", tok)
    j = json.loads(b) if st == 200 else {}
    ok(st == 200 and j.get("record", {}).get("lua") == rec["lua"], "live: record served")
    ok("planted_unknown" not in j.get("record", {}), "live: planted unknown key absent")
    ok(3.5 <= j.get("age", -1) <= 6, "live: age by the box clock: %s" % j.get("age"))
    ok(h.get("Cache-Control") == "no-store", "live: no-store")
    json.dump(dict(rec, ts=int(time.time()) - 600), open(os.path.join(r, "run/nas-live/live.json"), "w"))
    ok(json.loads(req(port, "GET", "/api/live", tok)[2]).get("age", 0) >= 599, "live: old file keeps its age")
    open(os.path.join(r, "run/nas-live/live.json"), "w").write("{trunc")
    ok(req(port, "GET", "/api/live", tok)[0] == 503, "live: unparseable file is no data")
finally:
    srv.terminate()
    srv.wait()
shutil.rmtree(r)

# ============================================================ nas-web demand
# /api/snapshot and /api/live touch run/nas-demand/web/seen; the first
# request after 180 s idle also creates wake; a missing demand dir (or a
# file in its place) never fails a request and is logged once.
def rm(path):
    """Remove if present (a control run against old code made nothing)."""
    if os.path.exists(path):
        os.remove(path)


def age(path, at):
    """Set path's mtime, creating it first if absent."""
    open(path, "a").close()
    os.utime(path, (at, at))


def web_root():
    r = tempfile.mkdtemp(prefix="web-demand.")
    for d in ("etc/nas-stack", "opt/nas-gui", "var/lib/nas-conky/export", "run/nas-spool/web",
              "run/nas-spool/web-tmp", "cred", "run/nas-demand/web"):
        os.makedirs(os.path.join(r, d))
    shutil.copytree(WWW, os.path.join(r, "opt/nas-gui/www"))
    open(os.path.join(r, "cred/secret"), "w").write(SECRET + "\n")
    open(os.path.join(r, "var/lib/nas-conky/export/export.json"), "w").write('{"written": 5}')
    return r


def web_start(r, web=WEB):
    port = free_port()
    open(os.path.join(r, "etc/nas-stack/gui.conf"), "w").write("NAS_WEB_PORT=%d\n" % port)
    err = open(os.path.join(r, "stderr"), "w")
    env = dict(os.environ, NAS_WEB_TEST_ROOT=r, CREDENTIALS_DIRECTORY=os.path.join(r, "cred"))
    p = subprocess.Popen([sys.executable, "-I", web], env=env, stderr=err)
    ok(wait_port(port), "nas-web listens (demand)")
    return p, port


tok = {"X-Nas-Token": SECRET}
r = web_root()
dem = os.path.join(r, "run/nas-demand/web")
srv, port = web_start(r)
try:
    t0 = time.time()
    st, h, b = req(port, "GET", "/api/snapshot", tok)
    snap = json.loads(b) if st == 200 else {}
    ok(isinstance(snap.get("served_at"), (int, float)) and abs(snap["served_at"] - t0) < 5,
       "snapshot carries served_at by the box clock: %s" % snap.get("served_at"))
    ok(os.path.exists(os.path.join(dem, "seen")) and os.path.exists(os.path.join(dem, "wake")),
       "first snapshot: seen and wake created")
    rm(os.path.join(dem, "wake"))
    age(os.path.join(dem, "seen"), t0 - 60)
    req(port, "GET", "/api/live", tok)
    ok(time.time() - os.stat(os.path.join(dem, "seen")).st_mtime < 5
       and not os.path.exists(os.path.join(dem, "wake")),
       "live within 180 s: seen touched, no wake")
    age(os.path.join(dem, "seen"), t0 - 200)
    req(port, "GET", "/api/snapshot", tok)
    ok(os.path.exists(os.path.join(dem, "wake")), "snapshot after 200 s idle: wake created")
    shutil.rmtree(dem)
    ok(req(port, "GET", "/api/snapshot", tok)[0] == 200 and req(port, "GET", "/api/live", tok)[0] == 503,
       "demand dir missing: snapshot 200, live answers as before")
    open(dem, "w").close()
    ok(req(port, "GET", "/api/snapshot", tok)[0] == 200, "a file in place of the dir: snapshot 200")
finally:
    srv.terminate()
    srv.wait()
msgs = [l for l in open(os.path.join(r, "stderr")) if "cannot record GUI demand" in l]
ok(len(msgs) == 1, "failed record logged once: %d" % len(msgs))
shutil.rmtree(r)

# control: a nas-web that records without the catch fails the request
r = web_root()
t = tempfile.mkdtemp(prefix="web-copy.")
os.makedirs(os.path.join(t, "usr/local/bin"))
os.symlink(os.path.join(top, "usr/local/lib"), os.path.join(t, "usr/local/lib"))
src = open(WEB).read()
anchor = "            self.server.demand()\n            return self.reply(200, json.dumps(snapshot())"
ok(src.count(anchor) == 1, "demand call anchor")
open(os.path.join(t, "usr/local/bin/nas-web"), "w").write(src.replace(
    anchor, "            DEMAND_MOD.record(p(DEMAND))\n"
    "            return self.reply(200, json.dumps(snapshot())"))
shutil.rmtree(os.path.join(r, "run/nas-demand/web"))
srv, port = web_start(r, os.path.join(t, "usr/local/bin/nas-web"))
try:
    try:
        st = req(port, "GET", "/api/snapshot", tok)[0]
    except Exception:
        st = None
    ok(st != 200, "control: uncaught record with no dir fails the snapshot (%s)" % st)
finally:
    srv.terminate()
    srv.wait()
shutil.rmtree(r)
shutil.rmtree(t)

# ============================================================ helper
r = tempfile.mkdtemp(prefix="helper-tests.")
gdir = os.path.join(r, "gui")
os.makedirs(os.path.join(r, "cmd"))
shutil.copytree(WWW, os.path.join(gdir, "www"))
open(os.path.join(gdir, "ssh_config"), "w").write(
    "Host nas-lan\n\tHostName 192.0.2.2\n\tConnectTimeout 2\n\nHost nas-wg\n\tHostName 198.51.100.2\n")
stream = b"".join(b"%s %d\n%s" % (n, len(d), d) for n, d in (
    (b"export.json", b'{"written": 7}'), (b"panel.png", PNG), (b"last-action.json", b"")))
for alias in ("nas-lan", "nas-wg"):
    open(os.path.join(r, "cmd", alias + "_get-all"), "wb").write(stream)
    open(os.path.join(r, "cmd", alias + "_short-queue"), "wb").write(b"queued\n")
    open(os.path.join(r, "cmd", alias + "_scrub-now"), "wb").write(b"busy\n")


def helper(lan):
    port = free_port()
    env = dict(os.environ, NAS_HELPER_TEST_ROOT=r, NAS_GUI_DIR=gdir, NAS_HELPER_TEST_LAN=lan,
               NAS_HELPER_TEST_SECRET=SECRET)
    p = subprocess.Popen([sys.executable, "-I", HELPER, "--port", str(port), "--no-browser"], env=env,
                         stdout=subprocess.DEVNULL)
    ok(wait_port(port), "helper listens")
    return p, port


def argv():
    try:
        return [json.loads(l) for l in open(os.path.join(r, "argv.log"))]
    except OSError:
        return []


def clear():
    if os.path.exists(os.path.join(r, "argv.log")):
        os.remove(os.path.join(r, "argv.log"))


p, port = helper("up")
try:
    tok = {"X-Nas-Token": SECRET}
    org = {"Origin": "http://127.0.0.1:%d" % port}
    ok(req(port, "GET", "/")[0] == 200, "helper: static without token")
    ok(req(port, "GET", "/api/snapshot")[0] == 403, "helper: missing token refused")
    ok(req(port, "GET", "/api/snapshot", tok, host="localhost:%d" % port)[0] == 403,
       "helper: Host must be exactly 127.0.0.1:port")
    ok(argv() == [], "refusals ran no ssh")
    st, h, b = req(port, "GET", "/api/snapshot", tok)
    snap = json.loads(b) if st == 200 else {}
    ok(snap.get("export") == {"written": 7} and base64.b64decode(snap.get("panel") or "") == PNG,
       "helper snapshot parsed from get-all")
    ok(argv() == [["ssh", "-F", os.path.join(gdir, "ssh_config"), "nas-lan", "get-all"]],
       "LAN up: one ssh via nas-lan: %s" % argv())
    ok("served_at" not in snap, "get-all without a clock frame: no served_at")
    open(os.path.join(r, "cmd", "nas-lan_get-all"), "wb").write(stream + b"clock 14\n1700000000.250")
    snap = json.loads(req(port, "GET", "/api/snapshot", tok)[2])
    ok(snap.get("served_at") == 1700000000.25 and snap.get("export") == {"written": 7},
       "get-all with a clock frame: served_at from it: %s" % snap.get("served_at"))
    open(os.path.join(r, "cmd", "nas-lan_get-all"), "wb").write(stream[:-20])
    ok(req(port, "GET", "/api/snapshot", tok)[0] == 502, "get-all missing a frame: 502")
    open(os.path.join(r, "cmd", "nas-lan_get-all"), "wb").write(stream)
    clear()
    for bad in ("/api/press/ack", "/api/press/-oProxyCommand=x", "/api/press/short-queue%20-o",
                "/api/press/snapshot", "/api/press/"):
        ok(req(port, "POST", bad, dict(tok, **org))[0] == 404, "unknown ID refused: " + bad)
    ok(req(port, "POST", "/api/press/short-queue", dict(tok, Origin="http://localhost:%d" % port))[0] == 403,
       "helper: wrong Origin refused")
    ok(req(port, "POST", "/api/press/short-queue", tok)[0] == 403, "helper: missing Origin refused")
    ok(req(port, "POST", "/api/press/short-queue", org)[0] == 403, "helper: POST missing token refused")
    ok(argv() == [], "refused presses ran no ssh: %s" % argv())
    st, h, b = req(port, "POST", "/api/press/short-queue", dict(tok, **org))
    ok(json.loads(b) == {"reply": "queued"}, "press queued")
    ok(json.loads(req(port, "POST", "/api/press/scrub-now", dict(tok, **org))[2]) == {"reply": "busy"},
       "press busy")
    ok(argv() == [["ssh", "-F", os.path.join(gdir, "ssh_config"), "nas-lan", "short-queue"],
                  ["ssh", "-F", os.path.join(gdir, "ssh_config"), "nas-lan", "scrub-now"]],
       "argv matches the table: %s" % argv())
    # LAN reachable but the login refused (ssh exits 255): one nas-lan call, no retry, no nas-wg
    clear()
    open(os.path.join(r, "cmd", "nas-lan_short-queue.255"), "w").close()
    st, h, b = req(port, "POST", "/api/press/short-queue", dict(tok, **org))
    ok(json.loads(b) == {"reply": "error"}, "exit 255 reported as error")
    ok([a[3] for a in argv()] == ["nas-lan"], "one nas-lan call, no nas-wg: %s" % argv())
    os.remove(os.path.join(r, "cmd", "nas-lan_short-queue.255"))
finally:
    p.terminate()
    p.wait()

clear()
p, port = helper("down")
try:
    tok = {"X-Nas-Token": SECRET}
    org = {"Origin": "http://127.0.0.1:%d" % port}
    req(port, "POST", "/api/press/short-queue", dict(tok, **org))
    ok([a[3] for a in argv()] == ["nas-wg"], "LAN unreachable: via nas-wg: %s" % argv())
finally:
    p.terminate()
    p.wait()
shutil.rmtree(r)

# ============================================================ helper live stream
# watch-cmd stands in for `ssh ... watch`. ROOT/watch-mode picks its
# behaviour: stream (frames, then clock + live every 0.2 s), stall (first
# frames, then silence), busy, exit (first frames, then exit). Each run
# appends its pid to ROOT/watch-pids. NAS_HELPER_TEST_SECOND=0.1: idle 2 s,
# deadline 2.5 s, backoff 0.5 s.
WATCH_CMD = r'''#!/usr/bin/python3 -I
import json, os, sys, time
root = os.environ["NAS_HELPER_TEST_ROOT"]
open(os.path.join(root, "watch-pids"), "a").write("%d %.3f\n" % (os.getpid(), time.time()))
mode = open(os.path.join(root, "watch-mode")).read().strip()
rec = json.load(open(os.path.join(root, "live.json")))
out = sys.stdout.buffer
def frame(n, d):
    out.write(b"%s %d\n" % (n, len(d)) + d); out.flush()
if mode == "busy":
    out.write(b"busy\n"); out.flush(); sys.exit(1)
E = 1800000000.0
frame(b"export.json", b'{"written": 9}'); frame(b"panel.png", b"PNGDATA"); frame(b"last-action.json", b"")
seq = 1
frame(b"clock", b"%.3f" % E); frame(b"live.json", json.dumps(dict(rec, ts=E - 3, seq=seq)).encode())
if mode == "exit":
    sys.exit(0)
while True:
    time.sleep(0.2)
    if mode == "stream":
        seq += 1
        E += 0.2
        frame(b"clock", b"%.3f" % E); frame(b"live.json", json.dumps(dict(rec, ts=E - 3, seq=seq)).encode())
'''


def alive(pid):
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    try:
        return open("/proc/%d/stat" % pid).read().split()[2] != "Z"
    except OSError:
        return False


class LiveHelper:
    def __init__(self, mode, helper=HELPER):
        self.r = tempfile.mkdtemp(prefix="helper-live.")
        self.gdir = os.path.join(self.r, "gui")
        os.makedirs(os.path.join(self.r, "cmd"))
        os.makedirs(self.gdir)
        open(os.path.join(self.gdir, "ssh_config"), "w").write("Host nas-lan\n\tHostName 192.0.2.2\n")
        open(os.path.join(self.r, "cmd", "nas-lan_get-all"), "wb").write(stream)
        open(os.path.join(self.r, "cmd", "nas-lan_short-queue"), "wb").write(b"queued\n")
        shutil.copy(os.path.join(here, "fixtures/live/live.json"), os.path.join(self.r, "live.json"))
        open(os.path.join(self.r, "watch-cmd"), "w").write(WATCH_CMD)
        os.chmod(os.path.join(self.r, "watch-cmd"), 0o755)
        self.mode(mode)
        self.port = free_port()
        env = dict(os.environ, NAS_HELPER_TEST_ROOT=self.r, NAS_GUI_DIR=self.gdir, NAS_HELPER_TEST_LAN="up",
                   NAS_HELPER_TEST_SECRET=SECRET, NAS_HELPER_TEST_SECOND="0.1")
        self.p = subprocess.Popen([sys.executable, "-I", helper, "--port", str(self.port), "--no-browser"],
                                  env=env, stdout=subprocess.DEVNULL)
        wait_port(self.port)
        self.tok = {"X-Nas-Token": SECRET}

    def mode(self, m):
        open(os.path.join(self.r, "watch-mode"), "w").write(m)

    def live(self):
        st, h, b = req(self.port, "GET", "/api/live", self.tok)
        return st, json.loads(b)

    def starts(self):
        try:
            return len(open(os.path.join(self.r, "watch-argv.log")).readlines())
        except OSError:
            return 0

    def runs(self):
        """(pid, start time) of each watch-cmd run."""
        try:
            return [(int(a), float(b)) for a, b in
                    (l.split() for l in open(os.path.join(self.r, "watch-pids")) if l.strip())]
        except OSError:
            return []

    def pids(self):
        return [p for p, _ in self.runs()]

    def gaps(self):
        t = [s for _, s in self.runs()]
        return [b - a for a, b in zip(t, t[1:])]

    def poll_for(self, secs, every=0.3):
        """Call /api/live every `every` s for `secs` s; the replies."""
        out, end = [], time.monotonic() + secs
        while time.monotonic() < end:
            out.append(self.live())
            time.sleep(every)
        return out

    def stop(self):
        for pid in self.pids():
            if alive(pid):
                os.kill(pid, 9)
        self.p.terminate()
        self.p.wait()
        shutil.rmtree(self.r)


def helper_copy(old, new):
    src = open(HELPER).read()
    ok(src.count(old) == 1, "planted edit anchor: %r" % old)
    t = tempfile.mkdtemp(prefix="helper-copy.")
    path = os.path.join(t, "nas-remote-helper")
    open(path, "w").write(src.replace(old, new))
    return t, path


# ---- starts only on /api/live; first answer connecting; then record and age
h = LiveHelper("stream")
try:
    time.sleep(0.4)
    req(h.port, "GET", "/api/snapshot", h.tok)
    ok(h.starts() == 0, "no stream before /api/live (snapshot does not start one)")
    t0 = time.monotonic()
    st, j = h.live()
    ok(st == 503 and j == {"state": "connecting"} and time.monotonic() - t0 < 0.5,
       "first /api/live answers connecting at once: %s %s" % (st, j))
    time.sleep(0.5)
    st, j = h.live()
    ok(st == 200 and j["record"]["lua"] == json.load(open(os.path.join(h.r, "live.json")))["lua"],
       "record from the stream")
    ok(2.9 <= j.get("age", 0) <= 3.6, "age = box send epoch - ts + local wait: %s" % j.get("age"))
    ok(json.loads(open(os.path.join(h.r, "watch-argv.log")).readline()) ==
       ["ssh", "-F", os.path.join(h.gdir, "ssh_config"), "nas-lan", "watch"], "watch argv via nas-lan")
    h.poll_for(1.0)
    ok(h.starts() == 1 and sum(alive(x) for x in h.pids()) == 1, "one stream at most: %d starts" % h.starts())
    a0 = len(open(os.path.join(h.r, "argv.log")).readlines()) if os.path.exists(os.path.join(h.r, "argv.log")) else 0
    st, hd, b = req(h.port, "GET", "/api/snapshot", h.tok)
    a1 = len(open(os.path.join(h.r, "argv.log")).readlines()) if os.path.exists(os.path.join(h.r, "argv.log")) else 0
    ok(st == 200 and json.loads(b)["export"] == {"written": 9} and a1 == a0,
       "snapshot from the stream's memory, no get-all")
    t0 = time.monotonic()
    st, hd, b = req(h.port, "POST", "/api/press/short-queue",
                    dict(h.tok, Origin="http://127.0.0.1:%d" % h.port))
    ok(json.loads(b) == {"reply": "queued"} and time.monotonic() - t0 < 1, "press completes while a stream runs")
    # idle: no /api/live for 2 s ends it
    pid = h.pids()[0]
    time.sleep(3.0)
    ok(not alive(pid), "stream stopped after the idle time")
finally:
    h.stop()

# control: idle stop disabled keeps the stream
t, path = helper_copy("self.idle, self.deadline, self.backoff = 20 * sec, 25 * sec, 5 * sec",
                      "self.idle, self.deadline, self.backoff = 1e6 * sec, 25 * sec, 5 * sec")
h = LiveHelper("stream", helper=path)
try:
    h.poll_for(0.8)
    time.sleep(3.0)
    ok(h.pids() and alive(h.pids()[0]), "control: idle stop removed, stream still up")
finally:
    h.stop()
    shutil.rmtree(t)

# ---- stalled stream: age rises, killed at the deadline, restarted after backoff, record kept
h = LiveHelper("stall")
try:
    replies = h.poll_for(2.0)
    ages = [j["age"] for st, j in replies if st == 200]
    ok(len(ages) >= 3 and ages[-1] - ages[0] >= 1.0, "age rises while stalled: %s" % (ages[:2] + ages[-1:]))
    pid = h.pids()[0]
    replies = h.poll_for(2.5)
    ok(not alive(pid), "stalled stream killed at the deadline")
    ok(h.starts() == 2, "restarted after the deadline kill: %d starts" % h.starts())
    ok(all(st == 200 for st, j in replies), "record kept across the restart: %s"
       % [st for st, j in replies])
finally:
    h.stop()

# control: deadline disabled leaves the stalled stream alone
t, path = helper_copy("self.idle, self.deadline, self.backoff = 20 * sec, 25 * sec, 5 * sec",
                      "self.idle, self.deadline, self.backoff = 20 * sec, 1e6 * sec, 5 * sec")
h = LiveHelper("stall", helper=path)
try:
    h.poll_for(3.5)
    ok(alive(h.pids()[0]) and h.starts() == 1, "control: deadline removed, stall not killed")
finally:
    h.stop()
    shutil.rmtree(t)

# ---- stream exits (cap): record kept, age rises, restart
h = LiveHelper("exit")
try:
    replies = h.poll_for(1.5)
    ok(all(st == 200 for st, j in replies[2:]) and h.starts() >= 2, "after an exit: record kept, restarted: %d"
       % h.starts())
    ages = [j["age"] for st, j in replies if st == 200]
    ok(ages and ages[-1] > ages[0], "age keeps rising across the restart")
    g = h.gaps()
    ok(g and min(g) >= 0.45, "restarts at least the 0.5 s backoff apart: %s" % [round(x, 2) for x in g])
finally:
    h.stop()
# control: backoff removed, restarts follow every poll (0.3 s apart)
t, path = helper_copy("self.idle, self.deadline, self.backoff = 20 * sec, 25 * sec, 5 * sec",
                      "self.idle, self.deadline, self.backoff = 20 * sec, 25 * sec, 0 * sec")
h = LiveHelper("exit", helper=path)
try:
    h.poll_for(1.5)
    g = h.gaps()
    ok(g and min(g) < 0.45, "control: backoff removed, gap %s" % [round(x, 2) for x in g])
finally:
    h.stop()
    shutil.rmtree(t)

# controls for the first block: each check fails with its code path broken
# (a) snapshot starting the stream
t, path = helper_copy("def snapshot():\n    got = STREAM.files()",
                      "def snapshot():\n    STREAM.touch()\n    got = STREAM.files()")
h = LiveHelper("stream", helper=path)
try:
    req(h.port, "GET", "/api/snapshot", h.tok)
    time.sleep(0.4)
    ok(h.starts() > 0, "control: snapshot starting a stream is seen")
finally:
    h.stop()
    shutil.rmtree(t)
# (b) the stream holding SSH_LOCK blocks a press
t, path = helper_copy("        pump.start()\n", "        SSH_LOCK.acquire()\n        pump.start()\n")
h = LiveHelper("stream", helper=path)
try:
    h.poll_for(0.8)
    box = {}

    def press_once():
        try:
            box["r"] = req(h.port, "POST", "/api/press/short-queue",
                           dict(h.tok, Origin="http://127.0.0.1:%d" % h.port))
        except OSError:
            pass                # the helper is stopped under the blocked request
    th = threading.Thread(target=press_once, daemon=True)
    th.start()
    th.join(1.5)
    ok("r" not in box, "control: a stream holding SSH_LOCK blocks the press")
finally:
    h.stop()
    shutil.rmtree(t)
# (c) age without the local wait does not rise while stalled
t, path = helper_copy("+ (time.monotonic() - recv)", "+ 0")
h = LiveHelper("stall", helper=path)
try:
    ages = [j["age"] for st, j in h.poll_for(2.0) if st == 200]
    ok(ages and ages[-1] - ages[0] < 1.0, "control: local wait removed, age flat: %s" % ages[-1:])
finally:
    h.stop()
    shutil.rmtree(t)

# portability: select() takes no pipes on Windows; the reader must not use it
ok("select." not in open(HELPER).read(), "helper uses no select() on its ssh pipe")

# ---- busy
h = LiveHelper("busy")
try:
    replies = h.poll_for(0.8)
    ok(replies[-1] == (503, {"state": "busy"}), "gate busy gives 503 busy: %s" % (replies[-1],))
finally:
    h.stop()
t, path = helper_copy("                        self.busy = True\n", "                        pass\n")
h = LiveHelper("busy", helper=path)
try:
    ok(h.poll_for(0.8)[-1] != (503, {"state": "busy"}), "control: busy handling removed, no busy state")
finally:
    h.stop()
    shutil.rmtree(t)

# control: the one-stream guard removed starts a second stream
t, path = helper_copy("            if self.running or now - self.ended < self.backoff:",
                      "            if now - self.ended < self.backoff:")
h = LiveHelper("stream", helper=path)
try:
    h.poll_for(1.0)
    ok(h.starts() > 1, "control: one-stream guard removed, %d starts" % h.starts())
finally:
    h.stop()
    shutil.rmtree(t)

print("WEB_TESTS: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY
