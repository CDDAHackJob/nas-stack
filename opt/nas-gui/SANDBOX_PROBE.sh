#!/bin/sh
# SANDBOX_PROBE.sh -- live check of nas-web's sandbox (GUI plan Verify).
# Root only, with the operator's go (it starts transient units).
#
# The probes run as nas-web inside a transient unit that takes EXACTLY the
# directives of /etc/systemd/system/nas-web.service.d/sandbox.conf (read
# here line by line, so the probe and the service cannot drift):
#   - reading /var/lib/nas-conky outside export/ fails
#   - opening /dev/zfs fails
#   - an outbound connection to the LAN fails
#   - /run/nas-live/live.json reads; writing in /run/nas-live fails (that
#     one is plain permissions, root 0755, sandbox or not: no control)
#   - writing in /run/nas-demand/web succeeds, and in
#     /run/nas-demand/remote fails (plain permissions). No control: under
#     systemd 252, ProtectKernelTunables= or ProtectControlGroups= beside
#     ProtectSystem=strict leaves /run read-write (measured 2026-12-21),
#     so the sandbox's ReadWritePaths line is not what allows the write.
# Control: the first three probes as nas-web OUTSIDE any unit (runuser)
# succeed, so each of those failures is the sandbox's doing.
#
#   sh SANDBOX_PROBE.sh LAN_HOST:PORT     a LAN listener, e.g. the box's
#                                         own LAN address and port 445
set -u
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 2; }
target=${1:?usage: SANDBOX_PROBE.sh LAN_HOST:PORT}
conf=${SANDBOX_CONF:-/etc/systemd/system/nas-web.service.d/sandbox.conf}
# One `-p <line>` pair per directive, kept whole: a value with a space
# (RestrictAddressFamilies=AF_INET AF_UNIX) must stay one argument.
set --
while IFS= read -r l; do
	case $l in [A-Za-z]*=*) set -- "$@" -p "$l" ;; esac
done < "$conf"
[ "$#" -gt 0 ] || { echo "no directives in $conf" >&2; exit 2; }

probe='
import socket, sys
host, port = sys.argv[2].rsplit(":", 1)
def t(name, fn):
    try:
        fn(); print(name, "ok")
    except Exception:
        print(name, "denied")
t("state", lambda: open("/var/lib/nas-conky/hddtemps").read())
t("zfs", lambda: open("/dev/zfs", "rb").close())
t("lan", lambda: socket.create_connection((host, int(port)), 3).close())
t("liveread", lambda: open("/run/nas-live/live.json").read())
t("livewrite", lambda: open("/run/nas-live/probe", "w").close())
def w(path):
    open(path, "w").close()
    import os; os.unlink(path)
t("demandweb", lambda: w("/run/nas-demand/web/probe"))
t("demandremote", lambda: w("/run/nas-demand/remote/probe"))
'
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok    $1"; else fail=$((fail + 1)); echo "  FAIL  $1 (want '$2', got '$3')"; fi; }

inside=$(systemd-run --quiet --wait --pipe --collect --uid=nas-web --gid=nas-web "$@" \
	python3 -I -c "$probe" x "$target")
outside=$(runuser -u nas-web -- python3 -I -c "$probe" x "$target")
for n in state zfs lan; do
	check "$n inside the sandbox" "$n denied" "$(printf '%s\n' "$inside" | grep "^$n ")"
	check "$n outside (control)" "$n ok" "$(printf '%s\n' "$outside" | grep "^$n ")"
done
# /api/live: the live record is readable inside the sandbox, never writable.
check "liveread inside the sandbox" "liveread ok" "$(printf '%s\n' "$inside" | grep "^liveread ")"
check "livewrite inside the sandbox" "livewrite denied" "$(printf '%s\n' "$inside" | grep "^livewrite ")"
# Demand markers: nas-web may write its own dir, never the gate's.
check "demandweb inside the sandbox" "demandweb ok" "$(printf '%s\n' "$inside" | grep "^demandweb ")"
check "demandremote inside the sandbox" "demandremote denied" "$(printf '%s\n' "$inside" | grep "^demandremote ")"
echo "SANDBOX_PROBE: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
