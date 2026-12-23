#!/bin/sh
# GUI_TESTS.sh -- browser-level suite for the GUI bundle (GUI plan Part 5:
# layout, tabs, button helpers), in WebKit2GTK on a throwaway Xvfb.
#
#   sh GUI_TESTS.sh [SHOT_DIR]
#   WWW=/path/to/bundle sh GUI_TESTS.sh
#
# Data: the exporter run over the scrubbed live fixtures, served through
# the device helper (test mode: no ssh) and through nas-web (test mode).
# Screenshots of every tab at 800x530 and 800x360, and the portrait
# prompt at 400x800, go to SHOT_DIR (default: a new temp dir) for the
# operator to look at. Never touches display :1 or the live panel.
here=$(cd "$(dirname "$0")" && pwd)
shots=${1:-$(mktemp -d /tmp/gui-shots.XXXXXX)}
mkdir -p "$shots"
d=60
while [ -e "/tmp/.X11-unix/X$d" ] || [ -e "/tmp/.X$d-lock" ]; do d=$((d + 1)); done
Xvfb ":$d" -screen 0 1280x1024x24 -nolisten tcp >/dev/null 2>&1 &
xpid=$!
trap 'kill $xpid 2>/dev/null' EXIT
sleep 1
DISPLAY=":$d" python3 -I -W ignore - "$here" "$shots" <<'PY'
import base64, json, os, shutil, socket, struct, subprocess, sys, tempfile, time, zlib
import gi
gi.require_version("Gtk", "3.0")
gi.require_version("WebKit2", "4.0")
from gi.repository import GLib, Gtk, WebKit2

here, SHOTS = sys.argv[1], sys.argv[2]
top = os.path.normpath(os.path.join(here, "..", ".."))
EXPORT = os.path.join(top, "usr/local/bin/nas-export")
WEB = os.path.join(top, "usr/local/bin/nas-web")
HELPER = os.path.join(top, "device/nas-remote-helper")
FIX = os.path.join(here, "fixtures/live")
WWW = os.environ.get("WWW") or os.path.join(here, "www")
SECRET = "t" * 40
XSS = "<img src=x onerror=alert(1)>"

passed = failed = 0


def ok(cond, name):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("FAIL: " + name)


def png(w, h):
    raw = b"".join(b"\x00" + bytes([20, 40, 60]) * w for _ in range(h))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


PANEL = png(800, 480)


# ---------------------------------------------------------------- data
def build_export():
    """nas-export fast+slow over the scrubbed fixtures."""
    r = tempfile.mkdtemp(prefix="gui-export.")
    SL = "var/lib/nas-conky"
    for d in ("cmd", SL + "/export", SL + "/export-cache", "run/nas-conky", "opt/nas-gui",
              "etc/nas-stack", "etc/nut", "var/lib/nas-remote"):
        os.makedirs(os.path.join(r, d))
    shutil.copy(os.path.join(here, "export-allowlist"), os.path.join(r, "opt/nas-gui/"))
    poll = json.load(open(os.path.join(FIX, "poll.json")))
    json.dump(poll, open(os.path.join(r, "run/nas-conky/poll.json"), "w"))
    for f in ("feed-smart.state", "health-events.archive"):
        shutil.copy(os.path.join(FIX, f), os.path.join(r, SL, f))
    open(os.path.join(r, SL, "events-ack"), "w").write("0\n")
    open(os.path.join(r, "etc/nas-stack/gui.conf"), "w").write(
        "UPS_NAME=ups1\nUPS_MODE_FILE=/etc/nut/mode\nUPS_CAP_FILE=/etc/nut/cap\nF2B_JAILS=samba sshd\nWG_IF=wg0\n")
    open(os.path.join(r, "etc/nut/mode"), "w").write("live\n")
    open(os.path.join(r, "etc/nut/cap"), "w").write("600\n")
    for name, f in (("maint", "maint-status.txt"), ("backup", "backup-status.txt"),
                    ("scan", "zpool-status.txt"), ("wg", "wg.txt"), ("ups", "upsc.txt"),
                    ("f2b_samba", "f2b-samba.txt"), ("f2b_sshd", "f2b-sshd.txt"),
                    ("zpool_list", "zpool-list.txt"), ("zpool_status", "zpool-status-p.txt"),
                    ("zfs_list", "zfs-list.txt"), ("snapshots", "zfs-snaps.txt"), ("doctor", "doctor-fail.txt")):
        shutil.copy(os.path.join(FIX, f), os.path.join(r, "cmd", name))
    for i in range(1, 9):
        shutil.copy(os.path.join(FIX, "smart1.txt"), os.path.join(r, "cmd", "smartctl_hdd%d" % i))
    open(os.path.join(r, "cmd/preview"), "w").write(json.dumps(
        {"scrub-queue": "allowed", "short-queue": "night", "scrub-now": "now-window",
         "short-now": "now-window", "backup-now": "backup-recent"}))
    open(os.path.join(r, "cmd/panel"), "wb").write(PANEL)
    env = dict(os.environ, NAS_EXPORT_TEST_ROOT=r, NAS_EXPORT_NOW=str(poll["ts"] + 30))
    for job in ("slow", "fast"):
        subprocess.run([sys.executable, "-I", EXPORT, job], env=env, check=True, stderr=subprocess.DEVNULL)
    ex = json.load(open(os.path.join(r, SL, "export/export.json")))
    shutil.rmtree(r)
    return ex


BASE = build_export()


def variant(kind):
    ex = json.loads(json.dumps(BASE))
    if kind == "unavailable":
        for k in ex["sources"]:
            ex["sources"][k] = {"ok": False, "since": ex["written"] - 600}
    elif kind == "xss":
        ex["maintenance"]["status"][0] = XSS
        ex["maintenance"]["scan"] = XSS
        ex["backups"]["status"][0] = XSS
        ex["backups"]["datasets"][0]["name"] = XSS
        ex["backups"]["datasets"][0]["snaps"][0]["name"] = XSS
        ex["events"]["lines"][0]["msg"] = XSS
        ex["events"]["lines"][0]["src"] = XSS
        ex["pool"]["vdevs"][0]["name"] = XSS
        ex["pool"]["datasets"][0]["name"] = XSS
        ex["health"]["rows"][0]["item"] = XSS
        ex["health"]["rows"][0]["group"] = XSS
        ex["health"]["summary"] = XSS
        ex["drives"]["rows"][0]["model"] = XSS
        ex["drives"]["rows"][0]["log"][0]["status"] = XSS
        ex["network"]["conn_in"]["rows"][0]["raddr"] = XSS
        ex["network"]["conn_in"]["rows"][0]["cat"] = XSS
        ex["power"]["status"] = XSS
        ex["sources"][XSS] = {"ok": False, "since": 1}
    elif kind == "slow-old":
        ex["drives"]["as_of"] = ex["written"] - 7200
        ex["buttons"]["next_press"] = ex["written"] + 3600
    return ex


def stream(ex, la=b""):
    parts = ((b"export.json", json.dumps(ex).encode()), (b"panel.png", PANEL), (b"last-action.json", la))
    return b"".join(b"%s %d\n%s" % (n, len(d), d) for n, d in parts)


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


class Helper:
    def __init__(self):
        self.r = tempfile.mkdtemp(prefix="gui-helper.")
        self.gdir = os.path.join(self.r, "gui")
        os.makedirs(os.path.join(self.r, "cmd"))
        shutil.copytree(WWW, os.path.join(self.gdir, "www"))
        open(os.path.join(self.gdir, "ssh_config"), "w").write("Host nas-lan\n\tHostName 192.0.2.2\n")
        for w in ("scrub-queue", "short-queue", "scrub-now", "short-now", "backup-now"):
            open(os.path.join(self.r, "cmd", "nas-lan_" + w), "w").write("queued\n")
        self.data(BASE)
        self.port = free_port()
        env = dict(os.environ, NAS_HELPER_TEST_ROOT=self.r, NAS_GUI_DIR=self.gdir, NAS_HELPER_TEST_LAN="up",
                   NAS_HELPER_TEST_SECRET=SECRET)
        self.p = subprocess.Popen([sys.executable, "-I", HELPER, "--port", str(self.port), "--no-browser"],
                                  env=env, stdout=subprocess.DEVNULL)
        assert wait_port(self.port)

    def data(self, ex, la=b"", clock=None):
        """The get-all answer; clock (a box epoch) adds the gate's clock frame."""
        tail = b""
        if clock is not None:
            c = b"%.3f" % clock
            tail = b"clock %d\n%s" % (len(c), c)
        open(os.path.join(self.r, "cmd/nas-lan_get-all"), "wb").write(stream(ex, la) + tail)

    def argv(self):
        try:
            return [json.loads(l)[-1] for l in open(os.path.join(self.r, "argv.log"))]
        except OSError:
            return []

    def clear(self):
        if os.path.exists(os.path.join(self.r, "argv.log")):
            os.remove(os.path.join(self.r, "argv.log"))

    def stop(self):
        self.p.terminate()
        self.p.wait()
        shutil.rmtree(self.r)


class Web:
    def __init__(self, ex, live=None, web=WEB):
        self.r = tempfile.mkdtemp(prefix="gui-web.")
        for d in ("etc/nas-stack", "opt/nas-gui", "var/lib/nas-conky/export", "run/nas-spool/web",
                  "run/nas-spool/web-tmp", "cred", "run/nas-live"):
            os.makedirs(os.path.join(self.r, d))
        shutil.copytree(WWW, os.path.join(self.r, "opt/nas-gui/www"))
        shutil.copy(os.path.join(here, "export-allowlist"), os.path.join(self.r, "opt/nas-gui/"))
        if live is not None:
            self.live(live)
        self.port = free_port()
        open(os.path.join(self.r, "etc/nas-stack/gui.conf"), "w").write("NAS_WEB_PORT=%d\n" % self.port)
        open(os.path.join(self.r, "cred/secret"), "w").write(SECRET)
        e = os.path.join(self.r, "var/lib/nas-conky/export")
        json.dump(ex, open(os.path.join(e, "export.json"), "w"))
        open(os.path.join(e, "panel.png"), "wb").write(PANEL)
        env = dict(os.environ, NAS_WEB_TEST_ROOT=self.r, CREDENTIALS_DIRECTORY=os.path.join(self.r, "cred"))
        self.p = subprocess.Popen([sys.executable, "-I", web], env=env)
        assert wait_port(self.port)

    def live(self, rec):
        path = os.path.join(self.r, "run/nas-live/live.json")
        if rec is None:
            if os.path.exists(path):
                os.remove(path)
            return
        json.dump(rec, open(path + ".tmp", "w"))
        os.rename(path + ".tmp", path)

    def stop(self):
        self.p.terminate()
        self.p.wait()
        shutil.rmtree(self.r)


# ---------------------------------------------------------------- browser
class Browser:
    def __init__(self):
        self.win = Gtk.Window()
        self.view = WebKit2.WebView()
        self.dialogs = []
        self.view.connect("script-dialog", self.on_dialog)
        self.win.add(self.view)
        self.size(800, 530)
        self.win.show_all()

    def on_dialog(self, view, dialog):
        self.dialogs.append(dialog.get_message())
        return True

    def size(self, w, h):
        self.win.resize(w, h)
        self.view.set_size_request(w, h)
        self.pump(0.6)

    def pump(self, secs):
        end = time.time() + secs
        while time.time() < end:
            Gtk.main_iteration_do(False)
            time.sleep(0.01)

    def js(self, script, timeout=10):
        box = {}
        def done(view, task, _):
            try:
                box["v"] = view.run_javascript_finish(task).get_js_value().to_string()
            except GLib.Error as e:
                box["v"] = "ERROR " + e.message
        self.view.run_javascript("JSON.stringify((function(){" + script + "})())", None, done, None)
        end = time.time() + timeout
        while "v" not in box and time.time() < end:
            Gtk.main_iteration_do(False)
            time.sleep(0.005)
        v = box.get("v", "null")
        try:
            return json.loads(v)
        except ValueError:
            return v

    def load(self, port):
        # Mark the old document, so its strip is never taken for the new one's.
        self.js("window.__old = 1; return 1")
        # A unique query makes this a real navigation: a URL that differs
        # only in its fragment would stay on the same document.
        self.loads = getattr(self, "loads", 0) + 1
        self.view.load_uri("http://127.0.0.1:%d/?n=%d#token=%s" % (port, self.loads, SECRET))
        for _ in range(200):
            self.pump(0.05)
            if self.js("return !window.__old && document.getElementById('strip')"
                       ".textContent.indexOf('data as of 2') >= 0") is True:
                return True
        return False

    def shot(self, name):
        box = {}
        def done(view, task, _):
            box["s"] = view.get_snapshot_finish(task)
        self.view.get_snapshot(WebKit2.SnapshotRegion.VISIBLE, WebKit2.SnapshotOptions.NONE, None, done, None)
        end = time.time() + 10
        while "s" not in box and time.time() < end:
            Gtk.main_iteration_do(False)
            time.sleep(0.01)
        if "s" in box:
            box["s"].write_to_png(os.path.join(SHOTS, name + ".png"))

    def tab(self, name):
        self.js("var b=[...document.querySelectorAll('#tabs button')].find(x=>x.textContent===%s);"
                "b.dispatchEvent(new MouseEvent('click',{bubbles:true})); return 1" % json.dumps(name))
        self.pump(0.15)


TABS = ["Panel", "Drives", "Network", "Backups", "Maintenance", "Pool", "Events", "Power", "Box health"]
OVERFLOW = ("var c=document.getElementById('content');"
            "return document.documentElement.scrollWidth<=innerWidth && c.scrollWidth<=c.clientWidth;")
FIXED = ("var c=document.getElementById('content'); c.scrollTop=1e6;"
         "var t=document.getElementById('tabs').getBoundingClientRect().top,"
         "s=document.getElementById('strip').getBoundingClientRect().top; c.scrollTop=0; return [t,s];")

br = Browser()
hp = Helper()
ok(br.load(hp.port), "GUI loads through the helper")

# ---- layout: every tab at 800x530 and 800x360
for w, h in ((800, 530), (800, 360)):
    br.size(w, h)
    for t in TABS:
        br.tab(t)
        ok(br.js(OVERFLOW) is True, "%dx%d %s: no horizontal overflow" % (w, h, t))
        ok(br.js(FIXED) == [0, 28], "%dx%d %s: tab row and strip fixed" % (w, h, t))
        br.shot("%s-%dx%d" % (t.replace(" ", "_").lower(), w, h))
br.size(800, 530)
br.tab("Panel")
br.js("[...document.querySelectorAll('#strip button')].find(x=>x.textContent==='Image')"
      ".dispatchEvent(new MouseEvent('click',{bubbles:true})); return 1")
dims = br.js("var i=document.querySelector('#content img'); var r=i.getBoundingClientRect();"
             "return [i.naturalWidth,i.naturalHeight,r.width,r.height,r.top];")
ok(dims == [800, 480, 800, 480, 50], "Panel at 1:1 below tab row and strip: %s" % dims)
ok(br.js("return document.getElementById('strip').textContent.indexOf('events ')<0") is True,
   "no event count on the Panel tab")
br.tab("Drives")
ok(br.js("return document.getElementById('strip').textContent.indexOf('events ')>=0") is True,
   "event count on detail tabs")
br.size(400, 800)
ok(br.js("return [getComputedStyle(document.getElementById('app')).display,"
         "document.getElementById('rotate').offsetHeight>0]") == ["none", True], "portrait: only the rotate prompt")
br.shot("portrait-400x800")
# control: the rotate rule removed, portrait renders the layout (and the check reports it)
ctl = br.js("for (const s of document.styleSheets) for (let i=s.cssRules.length-1;i>=0;i--)"
            " if (s.cssRules[i].media) s.deleteRule(i);"
            "return getComputedStyle(document.getElementById('app')).display");
ok(ctl != "none", "control: without the rotate rule portrait shows the layout")
br.view.reload()
br.size(800, 530)
ok(br.load(hp.port), "reload")

# control: a planted 900 px row is reported as overflow
br.tab("Pool")
ok(br.js("var d=document.createElement('div'); d.style.width='900px'; d.textContent='x';"
         "document.getElementById('content').appendChild(d);" + OVERFLOW) is False,
   "control: planted 900 px row reported")
br.tab("Pool")

# ---- expansions open on a synthetic tap, with no hover event
TAP = "e.dispatchEvent(new MouseEvent('click',{bubbles:true}));"
br.tab("Drives")
ok(br.js("var n=document.querySelectorAll('.detail').length, e=document.querySelector('#content .row');" + TAP +
         "return document.querySelectorAll('.detail').length>n") is True, "Drives row expands on tap")
ok(br.js("document.body.dispatchEvent(new MouseEvent('click',{bubbles:true}));"
         "return document.querySelectorAll('.detail').length") == 0, "tap outside closes it")
br.tab("Network")
ok(br.js("var e=document.querySelector('#content .row');" + TAP +
         "return document.querySelectorAll('.detail').length>0") is True, "Network group expands on tap")
br.js("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape'})); return 1")
ok(br.js("return document.querySelectorAll('.detail').length") == 0, "Esc closes it")
br.tab("Events")
ok(br.js("var e=document.querySelector('#content .row');" + TAP +
         "return document.querySelector('#content .row').classList.contains('open')") is True, "Event line expands on tap")
br.tab("Box health")
ok(br.js("var n=document.querySelectorAll('#content .row').length, e=[...document.querySelectorAll('#content .row')]"
         ".find(x=>x.textContent.indexOf('+ ')===0);" + TAP +
         "return document.querySelectorAll('#content .row').length>n") is True, "OK group unfolds on tap")
ok(br.js("return [...document.querySelectorAll('#content .row')].some(x=>x.textContent.indexOf('FAIL')===0)") is True,
   "FAIL row shown while its group is folded")
br.tab("Backups")
ok(br.js("var n=document.querySelectorAll('#content .row').length, e=[...document.querySelectorAll('#content .row')]"
         ".find(x=>/^\\+ .*\\((\\d+)\\)$/.test(x.textContent) && +x.textContent.match(/\\((\\d+)\\)$/)[1]>3);" + TAP +
         "return document.querySelectorAll('#content .row').length>n") is True,
   "dataset group with more than 3 snapshots expands on tap")
# control: an expansion bound only to hover does not open on a tap (and the check reports it)
ok(br.js("var e=document.createElement('div'); e.className='row'; e.textContent='hover-only';"
         "e.addEventListener('mouseover',function(){var d=document.createElement('div'); d.className='detail hov';"
         "document.getElementById('content').appendChild(d)});"
         "document.getElementById('content').appendChild(e);" + TAP +
         "return document.querySelectorAll('.hov').length") == 0, "control: hover-only expansion not opened by tap")

# ---- every tab with its sources unavailable
hp.data(variant("unavailable"))
ok(br.load(hp.port), "reload with unavailable sources")
for t in TABS[1:]:
    br.tab(t)
    ok(br.js("return document.getElementById('content').textContent.indexOf('unavailable since')>=0") is True,
       "%s shows unavailable since" % t)
# the Panel tab's image view says when the capture failed
br.tab("Panel")
CLICK_VIEW = ("[...document.querySelectorAll('#strip button')].find(x=>x.textContent===%s)"
              ".dispatchEvent(new MouseEvent('click',{bubbles:true})); return 1")
br.js(CLICK_VIEW % json.dumps("Image"))
br.pump(0.3)
ok(br.js("return document.getElementById('content').textContent.indexOf('panel: unavailable since')>=0")
   is True, "Panel image view shows 'panel: unavailable since'")
br.js(CLICK_VIEW % json.dumps("Live"))
br.pump(0.3)

# ---- a press whose start failed reads 'start FAILED' in the strip
hp.data(BASE, b'{"handed_off":{"button":"scrub-queue","time":%d,"failed":true}}' % BASE["written"])
ok(br.load(hp.port), "reload with a failed start")
br.tab("Drives")
ok(br.js("var s=document.getElementById('strip').textContent;"
         "return s.indexOf('start FAILED scrub-queue')>=0 && s.indexOf('handed off')<0") is True,
   "strip shows 'start FAILED scrub-queue', not 'handed off'")

# ---- injected markup shows as text on every tab, through the helper and nas-web
def xss_check(label, port):
    ok(br.load(port), "%s loads" % label)
    for t in TABS[1:]:
        br.tab(t)
        if t in ("Drives", "Network", "Backups", "Pool", "Box health"):
            br.js("document.querySelectorAll('#content .row').forEach(function(e){"
                  "if(e.textContent.indexOf('+ ')===0||e.parentNode.querySelector('.detail')===null)"
                  "e.dispatchEvent(new MouseEvent('click',{bubbles:true}))}); return 1")
            br.pump(0.1)
        r = br.js("return [document.querySelectorAll('img[src=\"x\"]').length,"
                  "document.body.textContent.indexOf(%s)>=0]" % json.dumps(XSS))
        ok(r == [0, True], "%s %s: markup as text: %s" % (label, t, r))
    ok(br.dialogs == [], "%s: no script dialog ran: %s" % (label, br.dialogs))


hp.data(variant("xss"))
br.manual = 0
xss_check("helper", hp.port)
web = Web(variant("xss"))
xss_check("nas-web", web.port)
web.stop()

# ---- button helpers
hp.data(BASE)
ok(br.load(hp.port), "reload with base data")
hp.clear()
br.tab("Maintenance")
r = br.js("var b=[...document.querySelectorAll('.btn')].find(x=>x.textContent==='Queue short test');"
          "b.dispatchEvent(new MouseEvent('click',{bubbles:true}));"
          "return [b.getAttribute('aria-disabled'), document.getElementById('overlay').hidden,"
          "document.getElementById('content').textContent.indexOf('refused 00:00 to 06:00')>=0]")
ok(r == ["true", True, True], "preview-greyed button ignores the click and shows its reason: %s" % r)
r = br.js("var b=[...document.querySelectorAll('.btn')].find(x=>x.textContent==='Queue scrub');"
          "b.dispatchEvent(new MouseEvent('click',{bubbles:true}));"
          "var ov=document.getElementById('overlay'); var shown=!ov.hidden, txt=ov.textContent;"
          "[...ov.querySelectorAll('button')].find(x=>x.textContent==='Cancel')"
          ".dispatchEvent(new MouseEvent('click',{bubbles:true})); return [shown, txt, ov.hidden]")
ok(r == [True, "scrub-queue: send?nas-maint run scrubCancelSend", True], "confirm dialog, cancel: %s" % r)
br.pump(0.5)
ok(hp.argv() == [], "cancel sent nothing: %s" % hp.argv())
br.js("var b=[...document.querySelectorAll('.btn')].find(x=>x.textContent==='Queue scrub');"
      "b.dispatchEvent(new MouseEvent('click',{bubbles:true}));"
      "[...document.querySelectorAll('#overlay button')].find(x=>x.textContent==='Send')"
      ".dispatchEvent(new MouseEvent('click',{bubbles:true})); return 1")
br.pump(1.0)
ok(hp.argv() == ["scrub-queue"], "send: one press: %s" % hp.argv())
ok(br.js("return [...document.querySelectorAll('.btn')].every(x=>x.getAttribute('aria-disabled')==='true')") is True,
   "every button greyed after a press")
hp.data(BASE, b'{"handed_off":{"button":"scrub-queue","time":%d}}' % BASE["written"])
br.pump(10.5)       # manual refresh is ignored for 10 s after any fetch
br.js("[...document.querySelectorAll('#strip button')].find(x=>x.textContent==='refresh').dispatchEvent(new MouseEvent('click',{bubbles:true})); return 1")
br.pump(1.5)
ok(br.js("var b=[...document.querySelectorAll('.btn')].find(x=>x.textContent==='Queue scrub');"
         "return b.getAttribute('aria-disabled')") == "false", "un-greyed once last-action changes")

# refresh: one click, one fetch; 100 clicks in 10 s, at most 2
br.load(hp.port)
br.pump(11)
hp.clear()
br.js("[...document.querySelectorAll('#strip button')].find(x=>x.textContent==='refresh').dispatchEvent(new MouseEvent('click',{bubbles:true})); return 1")
br.pump(2)
ok(hp.argv().count("get-all") == 1, "one refresh click, one fetch: %s" % hp.argv())
br.pump(9)
hp.clear()
br.js("var n=0, t=setInterval(function(){[...document.querySelectorAll('#strip button')].find(x=>x.textContent==='refresh')"
      ".dispatchEvent(new MouseEvent('click',{bubbles:true})); if(++n>=100) clearInterval(t)}, 100); return 1")
br.pump(10.5)
ok(1 <= hp.argv().count("get-all") <= 2, "100 clicks in 10 s: %d fetches" % hp.argv().count("get-all"))

# a slow section 2 h old is greyed with its time; the next press time shows
hp.data(variant("slow-old"))
br.load(hp.port)
br.tab("Drives")
ok(br.js("return [...document.querySelectorAll('#content .stale')].some(x=>x.textContent.indexOf('over 1 h old')>0)")
   is True, "2 h old slow section greyed")
br.tab("Maintenance")
ok(br.js("return document.getElementById('content').textContent.indexOf('next press possible after')>=0") is True,
   "next press time shown")
ok(br.js("return document.getElementById('content').textContent.indexOf('tonight 03:00: nothing')>=0") is True,
   "tonight line")

# ---- export age: served_at (the box clock when served) against written.
# 10 min old: the strip warns, and a next-press time between written and
# served_at is already past, so it is not shown.
STRIP = "return document.getElementById('strip').textContent"
old = json.loads(json.dumps(BASE))
old["buttons"]["next_press"] = BASE["written"] + 300
hp.data(old, clock=BASE["written"] + 600)
br.load(hp.port)
br.tab("Maintenance")
ok("data from 10 min ago" in br.js(STRIP), "10 min old export: strip banner: %r" % br.js(STRIP))
ok(br.js("return document.getElementById('content').textContent.indexOf('next press possible after')<0") is True,
   "next press measured from served_at: already past, not shown")
hp.clear()
br.pump(6.5)
ok(hp.argv().count("get-all") == 1, "old export: one refetch about 5 s later: %s" % hp.argv())
hp.data(BASE, clock=BASE["written"] + 30)
br.load(hp.port)
ok("min ago" not in br.js(STRIP) and "age unknown" not in br.js(STRIP),
   "30 s old export: no banner: %r" % br.js(STRIP))
hp.clear()
br.pump(6.5)
ok(hp.argv().count("get-all") == 0, "fresh export: no refetch: %s" % hp.argv())
hp.data(BASE)
br.load(hp.port)
ok("age unknown" in br.js(STRIP), "no served_at: strip says age unknown")

# ---- a hidden page does not fetch (each fetch keeps the export running);
# made visible again, it fetches at once.
VIS = ("Object.defineProperty(document, 'visibilityState', {get: function () { return '%s'; },"
       " configurable: true}); %s return 1")
hp.data(BASE, clock=BASE["written"] + 30)
br.load(hp.port)
br.pump(2)
br.js(VIS % ("hidden", "document.dispatchEvent(new Event('visibilitychange'));"))
hp.clear()
br.pump(65)
ok(hp.argv().count("get-all") == 0, "hidden page: no fetch in 65 s: %s" % hp.argv())
hp.clear()
br.js(VIS % ("visible", "document.dispatchEvent(new Event('visibilitychange'));"))
br.pump(5)
ok(hp.argv().count("get-all") == 1, "made visible: one fetch at once: %s" % hp.argv())

hp.stop()

# ================================================================ live view
import re
LIVE = json.load(open(os.path.join(FIX, "live.json")))
CONF = os.path.join(top, "opt/nas-conky/nas-panel.conf")


def fresh(rec=None, **kw):
    r = json.loads(json.dumps(rec or LIVE))
    r["ts"] = int(time.time()) - kw.pop("ago", 1)
    r.update(kw)
    return r


def view(name):
    br.js("[...document.querySelectorAll('#strip button')].find(x=>x.textContent===%s)"
          ".dispatchEvent(new MouseEvent('click',{bubbles:true})); return 1" % json.dumps(name))
    br.pump(0.3)


def live_ready(want, secs=6):
    end = time.time() + secs
    while time.time() < end:
        br.pump(0.2)
        if br.js("var l=document.querySelector('.live'); return !!l && l.textContent.indexOf(%s)>=0"
                 % json.dumps(want)) is True:
            return True
    return False


web = Web(BASE, live=fresh())
ok(br.load(web.port), "nas-web loads with a live record")
br.tab("Panel")
ok(br.js("return [...document.querySelectorAll('#strip button.on')].map(x=>x.textContent)") == ["Live"],
   "Live is the Panel tab's default view")
ok(live_ready("Vault Drive Temps"), "live view drawn")
counts = br.js("var l=document.querySelector('.live'); return [l.querySelectorAll('.b').length,"
               "l.querySelectorAll('canvas').length, l.querySelectorAll('svg').length,"
               "l.querySelectorAll('svg path').length, l.querySelectorAll('svg text').length]")
ok(counts == [40, 6, 2, 5 + 8, 8], "bars, graphs, fan and drive icons: %s" % counts)
txt = br.js("return document.querySelector('.live').textContent")
for want in ("ONLINE", "ALL DRIVES ONLINE", "Events:4", "14:05 December/19/2026", "Swap:0% 0B/8.00GiB",
             "RAM:8% 5.12GiB/62.5GiB", "CPU Graph: 12%", "Dnload: 1.21KiB", "CORE 12", "HDD  8", "NVME 2",
             "Last Scrub: 12d", "Last Bckup: 6d", "Total Pool Usage:", "PUB ", "OSR ", "Read 0B/s",
             "INBOUND 2", "OUTBOUND 14", "T :445   192.0.2.10:54074", "+3 more", "NEXT:", " SCRUB in 2d 3h",
             "2 RISK", "8 GOOD"):
    ok(want in txt, "live view shows %r" % want)
ok(br.js("return document.querySelector('.live').classList.contains('stale')") is False, "fresh record not greyed")
c = br.js("var b=document.querySelectorAll('.live .b')[5]; return [b.style.left, b.style.top,"
          "getComputedStyle(b).borderTopColor, getComputedStyle(b.firstChild).backgroundColor]")
ok(c == ["391px", "3px", "rgb(180, 79, 255)", "rgb(180, 79, 255)"], "zone 3 usage bar in colour 6: %s" % c)
c = br.js("var b=document.querySelectorAll('.live .b')[6]; return getComputedStyle(b).borderTopColor")
ok(c == "rgb(255, 242, 0)", "zone 0 temp bar in the default colour: %s" % c)
br.shot("panel-live-800x530")
ok(br.js(OVERFLOW) is True, "live view: no horizontal overflow")

# fonts: both faces of the bundled family load (status, not fonts.check)
FONTS = ("var o={}; document.fonts.forEach(function(f){ if (f.family.replace(/\"/g,'')==='Iosevka NAS')"
         " o[f.weight]=f.status; }); return o;")
br.pump(1.0)
f = br.js(FONTS)
ok(f.get("400") == "loaded" and (f.get("700") == "loaded" or f.get("bold") == "loaded"),
   "Iosevka NAS regular and bold loaded: %s" % f)

# alignment: fixed labels, fan and a drive icon land within 1 px of where
# the panel draws them (fixtures/live/panel-anchors.json, measured off the
# panel's framebuffer)
import math
from PIL import Image
ANCHORS = json.load(open(os.path.join(FIX, "panel-anchors.json")))["boxes"]
br.shot("live-anchors")
page = Image.open(os.path.join(SHOTS, "live-anchors.png")).convert("RGB").crop((0, 50, 800, 530))
divs = br.js("var o=[], L=document.querySelector('.live').getBoundingClientRect();"
             "document.querySelectorAll('.live .t').forEach(function(d){var b=d.getBoundingClientRect();"
             "o.push({text:d.textContent, x:b.left-L.left, y:b.top-L.top, w:b.width, h:b.height,"
             "col:getComputedStyle(d.firstChild).color})}); return o;")


def ink(x0, y0, x1, y1, col=None):
    px = page.load()
    xs, ys = [], []
    for y in range(max(0, y0), min(480, y1)):
        for x in range(max(0, x0), min(800, x1)):
            p = px[x, y]
            if max(p) < 70:
                continue
            if col:
                n = math.sqrt(sum(a * a for a in p)) * math.sqrt(sum(a * a for a in col))
                if not n or sum(a * b for a, b in zip(p, col)) / n < 0.985:
                    continue
            xs.append(x)
            ys.append(y)
    return [min(xs), max(xs), min(ys), max(ys)] if xs else None


def measured():
    got = {}
    for key, box in ANCHORS.items():
        if "@" in key:
            text, x = key.rsplit("@", 1)
            d = [d for d in divs if d["text"] == text and abs(d["x"] - int(x)) < 10]
            if len(d) != 1:
                got[key] = None
                continue
            d = d[0]
            col = tuple(int(v) for v in d["col"][d["col"].index("(") + 1:-1].split(",")[:3])
            # the anchor's own box +-2 px: the bars beside these labels
            # can share their colour, so a wider region would take them in
            got[key] = ink(box[0] - 2, box[2] - 2, box[1] + 3, box[3] + 3, col)
        else:
            got[key] = ink(box[0] - 4, box[2] - 4, box[1] + 5, box[3] + 5)
    return got


def off(anchors, got):
    return [(k, anchors[k], got.get(k)) for k in anchors
            if not got.get(k) or max(abs(a - b) for a, b in zip(anchors[k], got[k])) > 1]


got = measured()
bad = off(ANCHORS, got)
ok(len(ANCHORS) >= 40 and bad == [], "fixed elements within 1 px of the panel: %s" % bad[:4])
shifted = dict(ANCHORS)
k = [k for k in ANCHORS if k.startswith("Vault")][0]
shifted[k] = [v + 3 if i < 2 else v for i, v in enumerate(ANCHORS[k])]
ok([b[0] for b in off(shifted, got)] == [k], "control: a 3 px shift is reported")

# stale and missing records
web.live(fresh(ago=60))
ok(live_ready("Vault"), "old record still drawn")
br.pump(2.5)
ok(br.js("return document.querySelector('.live').classList.contains('stale')") is True, "60 s old record greyed")
ok(br.js("return document.getElementById('strip').textContent.indexOf('live 6')>=0") is True,
   "strip shows the record's age")
web.live(None)
ok(live_ready("no live data"), "missing file: 'no live data'")
view("Image")
ok(br.js("var i=document.querySelector('#content img'); return !!i && i.naturalWidth===800") is True,
   "Image view still shows panel.png")
view("Live")
# markup in the record shows as text
web.live(fresh(lua=dict(LIVE["lua"], pool_state=XSS,
                        conn_line={"in": [XSS] + [""] * 10, "out": [""] * 11}),
               drives=[{"zone": 0, "label": XSS}] * 8))
ok(live_ready(XSS), "markup record drawn")
ok(br.js("return document.querySelectorAll('img[src=\"x\"]').length") == 0 and br.dialogs == [],
   "live view: markup as text")
web.stop()

# control: the font route removed, the faces do not load
t = tempfile.mkdtemp(prefix="gui-webcopy.")
os.makedirs(os.path.join(t, "usr/local/bin"))
os.makedirs(os.path.join(t, "usr/local/lib/nas-stack"))
for mod in ("allowlist.py", "demand.py"):
    os.symlink(os.path.join(top, "usr/local/lib/nas-stack", mod),
               os.path.join(t, "usr/local/lib/nas-stack", mod))
src = open(WEB).read()
anchor = '          "/iosevka-nas-regular.woff2": ("iosevka-nas-regular.woff2", "font/woff2"),\n'
ok(src.count(anchor) == 1, "font route anchor")
open(os.path.join(t, "usr/local/bin/nas-web"), "w").write(src.replace(anchor, ""))
web = Web(BASE, live=fresh(), web=os.path.join(t, "usr/local/bin/nas-web"))
br.load(web.port)
br.tab("Panel")
live_ready("Vault")
br.pump(1.5)
f = br.js(FONTS)
ok(f.get("400") == "error", "control: font route removed, regular face %s" % f.get("400"))
web.stop()
shutil.rmtree(t)

# D3: every ${if_match} colour ladder in the conf matches the page's table
NAMED = {"green": "#00FF00", "yellow": "#FFFF00", "cyan": "#00FFFF"}


def conf_colours(text):
    cfg = dict(re.findall(r"^\s*(color\d)\s*=\s*'#?([0-9A-Fa-f]{6}|\w+)'", text, re.M))
    default = re.search(r"default_color\s*=\s*'#?(\w+)'", text).group(1)
    def col(tok):
        v = tok.strip()
        if not v:
            return "#" + default.upper()
        if v in cfg:
            c = cfg[v]
            return NAMED.get(c, "#" + c.upper()) if not re.match(r"^[0-9A-Fa-f]{6}$", c) else "#" + c.upper()
        return NAMED.get(v, "#" + v.upper())
    return col


def ladders(path):
    """{getter key: {value: colour}} from every if_match chain in the conf."""
    text = open(path, encoding="utf-8").read()
    col = conf_colours(text)
    body = text.split("conky.text", 1)[1]
    toks = re.findall(r"\$\{if_match \$\{lua ([^}]+)\} (==|<|>) (-?\d+)\}|\$\{(else|endif)\}|\$\{color(\d?)(?: ([^}]*))?\}",
                      body)
    out, i = {}, 0
    while i < len(toks):
        key = toks[i][0]
        if not key:
            i += 1
            continue
        # the chain: from this if_match to the endif that closes it
        depth, j = 0, i
        while j < len(toks):
            if toks[j][0]:
                depth += 1
            elif toks[j][3] == "endif":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        chain = toks[i:j + 1]
        vals = range(0, 7) if key.startswith("conn_cat") else range(-1, 4)
        m = {}
        for v in vals:
            stack, colour = [], None      # stack of (taking, taken)
            for t in chain:
                live = all(s[0] for s in stack)
                if t[0]:
                    n, op = int(t[2]), t[1]
                    cond = v == n if op == "==" else v < n if op == "<" else v > n
                    stack.append([live and cond, cond])
                elif t[3] == "else":
                    top_ = stack[-1]
                    outer = all(s[0] for s in stack[:-1])
                    top_[0] = outer and not top_[1]
                elif t[3] == "endif":
                    stack.pop()
                elif live:
                    colour = col(("color" + t[4]) if t[4] else t[5])
            m[v] = colour
        out.setdefault(key, m)
        if out[key] != m:
            out[key + " (second)"] = m
        i = j + 1
    return out


def compare(path):
    bad = []
    for key, m in ladders(path).items():
        for v, colour in m.items():
            page = br.js("return NASLIVE.colour(%s, %d)" % (json.dumps(key), v))
            if (page or "").upper() != (colour or "").upper():
                bad.append((key, v, colour, page))
    return bad


lad = ladders(CONF)
ok(len(lad) >= 60, "ladders parsed from the conf: %d" % len(lad))
bad = compare(CONF)
ok(bad == [], "page colours match the conf's ladders: %s" % bad[:4])
planted = os.path.join(tempfile.mkdtemp(prefix="gui-conf."), "nas-panel.conf")
txt = open(CONF).read().replace("${if_match ${lua zone hdd3} > 2}${color6}", "${if_match ${lua zone hdd3} > 2}${color8}")
open(planted, "w").write(txt)
ok(any(b[0] == "zone hdd3" for b in compare(planted)), "control: a planted colour change is reported")
shutil.rmtree(os.path.dirname(planted))

print("GUI_TESTS: %d passed, %d failed (screenshots: %s)" % (passed, failed, SHOTS))
sys.exit(1 if failed else 0)
PY
