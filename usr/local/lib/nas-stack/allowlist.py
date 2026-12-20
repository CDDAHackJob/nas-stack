"""allowlist -- the export allowlist, shared by nas-export, nas-web and the
nas-remote gate (one implementation, so the three cannot drift).

Each script loads this file by explicit path, resolved from its own real
path (../lib/nas-stack/allowlist.py from usr/local/bin and usr/local/sbin
alike): `python3 -I` ignores the script's directory, and a suite run in the
repo must load the repo's copy, never the installed one.

The allowlist file (/opt/nas-gui/export-allowlist) has lines
<section> <field path> <source> <type>. Section `live` holds the rules for
poll.lua's live record and nothing else: load(path, live=True) returns only
those, load(path) every other section, so no export rule can pass a live
key and no live rule an export key. The live record is filtered as
{"live": record}.
"""

import re


def load(path, live=False):
    """Paths use '.' for keys, '[]' for list items and '*' for any key of
    a map; '.' alone is the section value itself."""
    allow = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            sec, field, _source, typ = line.split()
            if (sec == "live") != live:
                continue
            key = sec if field == "." else sec + "." + field
            allow[key] = typ
    return allow


CTRL = re.compile(r"[\x00-\x1f\x7f-\x9f]")
DROP = object()


def check(value, typ):
    """The value as exported, or DROP."""
    kind, _, arg = typ.partition(":")
    if kind == "str":
        if not isinstance(value, str):
            return DROP
        return CTRL.sub("", value)[:int(arg)]
    if kind in ("int", "num"):
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            return DROP
        if kind == "int" and value != int(value):
            return DROP
        lo, hi = arg.split("..")
        if not float(lo) <= value <= float(hi):
            return DROP
        return int(value) if kind == "int" else value
    if kind == "intornull":
        if value is None:
            return None
        return check(value, "int:" + arg)
    if kind == "bool":
        return value if isinstance(value, bool) else DROP
    if kind == "enum":
        return value if isinstance(value, str) and value in arg.split("|") else DROP
    return DROP


def _under(child, allow):
    return child in allow or any(a.startswith(child + ".") or a.startswith(child + "[")
                                 for a in allow)


def filter_tree(value, path, allow):
    """Keep only what the allowlist names; DROP everything else."""
    if path in allow and allow[path] not in ("map", "list"):
        return check(value, allow[path])
    if isinstance(value, dict):
        out = {}
        for k, v in value.items():
            if not isinstance(k, str):
                continue
            child = (path + "." if path else "") + k
            if not _under(child, allow):
                child = (path + "." if path else "") + "*"
                if not _under(child, allow):
                    continue
            r = filter_tree(v, child, allow)
            if r is not DROP:
                out[k] = r
        return out
    if isinstance(value, list):
        out = []
        for v in value:
            r = filter_tree(v, path + "[]", allow)
            if r is not DROP:
                out.append(r)
        return out
    return DROP
