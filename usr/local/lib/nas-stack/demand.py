"""demand -- tell nas-export that a GUI reader is open.

Each reader owns one directory under /run/nas-demand (tmpfiles:
nas-gui.conf): nas-web owns web/, nas-remote-gate owns remote/. A reader
calls record() on every request it serves. It touches <dir>/seen; when
seen was absent or older than WINDOW before that touch (the GUI was
idle), it also creates <dir>/wake, which nas-export-wake.path turns into
an immediate fast export. nas-export removes wake files and reads seen
ages; WINDOW matches its DEMAND_WINDOW.

Wall clock only (file mtimes against time.time()): nas-export compares
them with its own wall clock.
"""

import os
import time

WINDOW = 180


def _create(path):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o644)
    os.close(fd)


def record(directory, now=None):
    """Touch directory/seen, and create directory/wake when the reader was
    idle. Returns True when it created wake. Raises OSError (a missing
    directory, a regular file in its place, no permission)."""
    now = time.time() if now is None else now
    seen = directory + "/seen"
    try:
        idle = now - os.stat(seen).st_mtime > WINDOW
    except FileNotFoundError:
        idle = True
    _create(seen)
    os.utime(seen, (now, now))
    if idle:
        _create(directory + "/wake")
    return idle


class Recorder:
    """record() for a long-lived process: a failure is reported once per
    process through log(), then ignored, so a GUI request never fails
    because its demand marker could not be written."""

    def __init__(self, directory, log):
        self.directory = directory
        self.log = log
        self.warned = False

    def __call__(self):
        try:
            return record(self.directory)
        except OSError as e:
            if not self.warned:
                self.warned = True
                self.log("cannot record GUI demand in %s: %s"
                         % (self.directory, e))
            return False
