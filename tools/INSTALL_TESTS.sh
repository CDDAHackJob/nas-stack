#!/bin/bash
# INSTALL_TESTS.sh -- tools/install into a scratch root (NAS_ROOT) with a
# scratch site directory: where it keeps the file it replaces. Needs root
# (install sets owner root) and logrotate.
# Run from anywhere: bash tools/INSTALL_TESTS.sh
# INSTALL=<path> tests another copy; it must sit in a checkout's tools/
# (install copies the tree above its own directory). The control is HEAD's
# install from before the .disabled rule: I1, I3 and I4 must FAIL there.
set -u
here=$(cd "$(dirname "$0")" && pwd)
INSTALL=${INSTALL:-$here/install}
R=$(mktemp -d)
trap 'rm -rf "$R"' EXIT
PASS=0; FAIL=0
check() { # id expected actual what
	if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
	else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s (got %s, wanted %s)\n' "$1" "$4" "$3" "$2"; fi
}

# Every site file install requires, and a dummy for every template value
# (install checks them all before copying anything).
mkdir -p "$R/site"
for f in conn-whitelist.conf nvme-disks admin-user doctor-manifest; do echo x > "$R/site/$f"; done
cat > "$R/site/values" <<'EOF'
F2B_JAILS=sshd
LAN_NET=192.0.2.0/24
NAS_WEB_PORT=8080
UPS_CAP_FILE=/run/test-cap
UPS_MODE_FILE=/run/test-mode
UPS_NAME=testups
WG_IF=wg9
WG_NET=198.51.100.0/24
EOF

# A scratch root holding older copies of one logrotate file and one script.
root=$R/root
mkdir -p "$root/etc/logrotate.d" "$root/usr/local/bin"
cp "$here/../etc/logrotate.d/nas-remote" "$root/etc/logrotate.d/nas-remote"
echo '# older copy' >> "$root/etc/logrotate.d/nas-remote"
printf '#!/bin/sh\n# older copy\n' > "$root/usr/local/bin/nas-doctor"

out=$(NAS_ROOT=$root NAS_SITE=$R/site sh "$INSTALL" 2>&1); rc=$?
check I0 0 "$rc" "install into the scratch root exits 0"
[ "$rc" = 0 ] || printf '%s\n' "$out" | tail -n 5

count() { find "$1" -maxdepth 1 -regex ".*/$2" | wc -l; }
n_dis=$(count "$root/etc/logrotate.d" 'nas-remote\.bak\.[0-9TZ]*\.disabled')
n_bare=$(count "$root/etc/logrotate.d" 'nas-remote\.bak\.[0-9TZ]*')
check I1 "1 0" "$n_dis $n_bare" "logrotate.d backup kept as <file>.bak.<UTC>.disabled, none bare"
n_bin=$(count "$root/usr/local/bin" 'nas-doctor\.bak\.[0-9TZ]*')
check I2 1 "$n_bin" "a backup outside logrotate.d keeps <file>.bak.<UTC>"

# logrotate reads the directory as installed: no second config for the
# same log. -d is a dry run (nothing rotated), state in the scratch dir.
printf 'include %s/etc/logrotate.d\n' "$root" > "$R/lr.conf"
dup=$(logrotate -d -s "$R/lr.state" "$R/lr.conf" 2>&1 | grep -c 'duplicate log entry')
check I3 0 "$dup" "logrotate -d reports no duplicate log entry"
skip=$(logrotate -d -s "$R/lr.state" "$R/lr.conf" 2>&1 | grep -c 'Ignoring nas-remote\.bak\..*\.disabled')
check I4 1 "$skip" "logrotate names the backup as ignored (taboo extension)"

echo
echo "INSTALL_TESTS: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
