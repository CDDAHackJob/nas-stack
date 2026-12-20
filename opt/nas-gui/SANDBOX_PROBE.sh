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
# Control: the first three probes as nas-web OUTSIDE any unit (runuser)
# succeed, so each of those failures is the sandbox's doing.
#
#   sh SANDBOX_PROBE.sh LAN_HOST:PORT     a LAN listener, e.g. the box's
#                                         own LAN address and port 445
set -u
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 2; }
target=${1:?usage: SANDBOX_PROBE.sh LAN_HOST:PORT}
conf=${SANDBOX_CONF:-/etc/systemd/system/nas-web.service.d/sandbox.conf}
props=$(grep -E '^[A-Za-z]+=' "$conf" | sed 's/^/-p /' | tr '\n' ' ')
[ -n "$props" ] || { echo "no directives in $conf" >&2; exit 2; }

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
'
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok    $1"; else fail=$((fail + 1)); echo "  FAIL  $1 (want '$2', got '$3')"; fi; }

# shellcheck disable=SC2086
inside=$(systemd-run --quiet --wait --pipe --collect --uid=nas-web --gid=nas-web $props \
	python3 -I -c "$probe" x "$target")
outside=$(runuser -u nas-web -- python3 -I -c "$probe" x "$target")
for n in state zfs lan; do
	check "$n inside the sandbox" "$n denied" "$(printf '%s\n' "$inside" | grep "^$n ")"
	check "$n outside (control)" "$n ok" "$(printf '%s\n' "$outside" | grep "^$n ")"
done
# /api/live: the live record is readable inside the sandbox, never writable.
check "liveread inside the sandbox" "liveread ok" "$(printf '%s\n' "$inside" | grep "^liveread ")"
check "livewrite inside the sandbox" "livewrite denied" "$(printf '%s\n' "$inside" | grep "^livewrite ")"
echo "SANDBOX_PROBE: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
