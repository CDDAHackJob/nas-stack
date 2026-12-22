#!/bin/sh
# FBCOPY_TESTS.sh -- headless suite for nas-fbcopy's write-failure path:
# back-off on a repeated failed write, one log line per failure spell, and
# no overflow on a very long spell.
#
#   sh FBCOPY_TESTS.sh
#   FBCOPY=/path/to/nas-fbcopy sh FBCOPY_TESTS.sh
#
# nas-fbcopy is loaded as a module; its panel opener returns a fake writer,
# its source opener a fake frame, and time.sleep is recorded instead of
# slept. A sentinel exception from the fake writer or the fake sleep ends
# main()'s endless loop, and the run is under `timeout 60`, so a build that
# spins without sleeping still finishes and FAILs. Never opens a real fbdev.
here=$(cd "$(dirname "$0")" && pwd)
FBCOPY=${FBCOPY:-$here/../../usr/local/bin/nas-fbcopy}
timeout 60 python3 -I - "$FBCOPY" <<'PY'
import importlib.machinery, importlib.util, io, os, sys, tempfile, contextlib

path = sys.argv[1]
passed = failed = 0


def ok(cond, name):
    global passed, failed
    if cond:
        passed += 1
        print("  PASS  " + name)
    else:
        failed += 1
        print("  FAIL  " + name)


class Stop(Exception):
    pass


def load():
    loader = importlib.machinery.SourceFileLoader("fbcopy", path)
    spec = importlib.util.spec_from_loader("fbcopy", loader)
    m = importlib.util.module_from_spec(spec)
    loader.exec_module(m)
    return m


def scenario(short_writes, max_writes=5000):
    """short_writes failed writes, then good ones. Returns (sleeps, log)."""
    m = load()
    src = tempfile.NamedTemporaryFile()
    src.write(b"x" * 64)
    src.flush()
    st = os.stat(src.name)
    m.XVFB_FB = src.name
    sleeps, writes = [], [0]

    class Writer:
        def seek(self, n):
            pass

        def write(self, b):
            writes[0] += 1
            if writes[0] > max_writes:
                raise Stop()
            return len(b) // 2 if writes[0] <= short_writes else len(b)

        def close(self):
            pass

    def fake_sleep(s):
        sleeps.append(s)
        if s == m.POLL_INTERVAL:       # the idle sleep after a good write
            raise Stop()

    m.wait_for = lambda *a: None
    m.resolve_fbdev = lambda: None
    m.wait_and_open_panel = lambda: ("/dev/fake-fb", Writer())
    m.open_source = lambda: (None, b"frame" * 8, 0, 40, st.st_ino, st.st_size)
    m.close_source = lambda *a: None
    m.time.sleep = fake_sleep
    out = io.StringIO()
    try:
        with contextlib.redirect_stdout(out):
            m.main()
    except Stop:
        pass
    finally:
        m.time.sleep = __import__("time").sleep
    return sleeps, out.getvalue()


sleeps, log = scenario(5)
backoff = [s for s in sleeps if s != 0.25]
ok(backoff[:5] == [0.5, 1, 2, 4, 8], "B1: 5 failed writes back off 0.5,1,2,4,8 s (%s)" % backoff[:6])
ok(log.count("waiting for reconnect") == 1,
   "B1a: one 'waiting' line per spell (%d)" % log.count("waiting for reconnect"))
ok(log.count("reconnected") == 1, "B1b: one 'reconnected' line per spell (%d)" % log.count("reconnected"))
ok("recovered after 5 failed writes" in log, "B1c: one 'recovered after 5' line")

sleeps, log = scenario(1100, max_writes=1101)
backoff = [s for s in sleeps if s != 0.25]
ok(len(backoff) >= 1100 and max(backoff) == 30.0,
   "B2: 1100-write spell: no overflow, back-off capped at 30 s (%d sleeps)" % len(backoff))

print("FBCOPY_TESTS: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY
rc=$?
[ "$rc" -eq 124 ] && echo "FBCOPY_TESTS: FAIL -- timed out (spin without sleep?)"
exit $rc
