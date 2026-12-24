#!/bin/bash
# SCRUB_TESTS.sh -- tools/scrub and the hooks against planted site data.
# Synthetic deny list only (the real one is never in the repo). Needs git.
# Run from anywhere: bash tools/SCRUB_TESTS.sh   (SCRUB= tests another copy)
set -u
here=$(cd "$(dirname "$0")" && pwd)
SCRUB=${SCRUB:-$here/scrub}
HOOKS=${HOOKS:-$here/../hooks}
R=$(mktemp -d)
trap 'rm -rf "$R"' EXIT
PASS=0; FAIL=0
check() { # id expected-rc actual-rc what
	if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  %-4s PASS  %s\n' "$1" "$4"
	else FAIL=$((FAIL+1)); printf '  %-4s FAIL  %s (rc %s, wanted %s)\n' "$1" "$4" "$3" "$2"; fi
}

cat > "$R/deny" <<'EOF'
# synthetic deny list
sub:10.99.0.
sub:ZZTEST01
sub:examplehost
word:ada
EOF
printf 'name=Pub Lic\nemail=pub@example.invalid\n' > "$R/deny.identity"
export NAS_DENY_LIST=$R/deny

base() { rm -rf "$R/t"; mkdir -p "$R/t/usr/local/bin"; printf '#!/bin/sh\necho clean\n' > "$R/t/usr/local/bin/nas-x"; }
run_tree() { "$SCRUB" tree "$R/t" >/dev/null 2>&1; echo $?; }
# listbin PATH: add the tree file's reviewed hash to the tree's own list.
listbin() {
	mkdir -p "$R/t/tools"
	printf '%s  %s\n' "$(sha256sum < "$R/t/$1" | cut -d' ' -f1)" "$1" >> "$R/t/tools/scrub-binaries"
}
# png_ztxt FILE VALUE: a PNG whose zTXt chunk holds VALUE, compressed.
png_ztxt() {
	python3 -I -c '
import struct, sys, zlib
def chunk(t, d):
    return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
ihdr = struct.pack(">IIBBBBB", 1, 1, 8, 0, 0, 0, 0)
z = b"Comment\x00\x00" + zlib.compress(sys.argv[2].encode())
open(sys.argv[1], "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"zTXt", z)
    + chunk(b"IDAT", zlib.compress(b"\x00\x00")) + chunk(b"IEND", b""))' "$1" "$2"
}

echo "tree mode"
base; check S1 0 "$(run_tree)" "clean tree passes"
base; echo 'peer=10.99.0.122' >> "$R/t/usr/local/bin/nas-x"; check S2 1 "$(run_tree)" "planted address reported"
base; echo '# ask Ada first' >> "$R/t/usr/local/bin/nas-x"; check S3 1 "$(run_tree)" "planted name reported, case ignored"
base; echo '# adapter and Canada' >> "$R/t/usr/local/bin/nas-x"; check S4 0 "$(run_tree)" "name inside ordinary words not reported"
base; echo 'ID=ata-MODEL-1ZD101_ZZTEST01' >> "$R/t/usr/local/bin/nas-x"; check S5 1 "$(run_tree)" "serial inside a by-id name reported"
base; echo '# runs on EXAMPLEHOST' >> "$R/t/usr/local/bin/nas-x"; check S6 1 "$(run_tree)" "hostname reported, case ignored"
base; touch "$R/t/usr/local/bin/keys-ada"; check S7 1 "$(run_tree)" "deny value in a path name reported"
# The binary's hash is listed, so only the content grep can make S8 fail.
base; printf '\x89PNG\x00\x01ZZTEST01\x00' > "$R/t/usr/local/bin/img.png"; listbin usr/local/bin/img.png
out=$("$SCRUB" tree "$R/t" 2>&1); case $out in *'entry 2 (sub) in ./usr/local/bin/img.png'*) r=1 ;; *) r=0 ;; esac
check S8 1 "$r" "serial inside a (listed) binary file reported"
base; NAS_DENY_LIST=$R/missing "$SCRUB" tree "$R/t" >/dev/null 2>&1; check S9 2 $? "missing deny list refuses"
base; printf 'bogus:x\n' > "$R/baddeny"; NAS_DENY_LIST=$R/baddeny "$SCRUB" tree "$R/t" >/dev/null 2>&1; check S10 2 $? "unknown entry kind refuses"
base; echo 'peer=10.99.0.1' >> "$R/t/usr/local/bin/nas-x"; out=$("$SCRUB" tree "$R/t" 2>&1)
case $out in *10.99.0.*) r=1 ;; *'entry 1'*) r=0 ;; *) r=2 ;; esac
check S11 0 "$r" "hit names the entry number, never the value"
base; printf 'sub:ZZTEST01\r\n' > "$R/crlf"; echo 'id ZZTEST01' >> "$R/t/usr/local/bin/nas-x"
NAS_DENY_LIST=$R/crlf "$SCRUB" tree "$R/t" >/dev/null 2>&1; check S12 1 $? "CRLF deny list still matches"
base; printf '# only a comment\n\n' > "$R/nodeny"; NAS_DENY_LIST=$R/nodeny "$SCRUB" tree "$R/t" >/dev/null 2>&1
check S13 2 $? "deny list with no entries refuses"
base; ln -s /etc/hostname "$R/t/usr/local/bin/link"; check S14 1 "$(run_tree)" "symlink in the tree reported"
# Every .git is skipped, at any depth: git never tracks a path named .git,
# so none can be committed or mirrored.
base; mkdir -p "$R/t/.git/logs"; echo 'x examplehost' > "$R/t/.git/logs/HEAD"
check S15 0 "$(run_tree)" "a checkout's own .git is skipped"

echo "binaries and unreadable files"
base; printf 'BIN\x00clean\x00' > "$R/t/usr/local/bin/b.dat"; listbin usr/local/bin/b.dat
check B1 0 "$(run_tree)" "a listed binary passes"
printf 'X' >> "$R/t/usr/local/bin/b.dat"; check B2 1 "$(run_tree)" "the same binary with one byte changed refuses"
base; printf 'BIN\x00clean\x00' > "$R/t/usr/local/bin/b.dat"
out=$("$SCRUB" tree "$R/t" 2>&1); case $out in *'binary usr/local/bin/b.dat not reviewed'*) r=1 ;; *) r=0 ;; esac
check B3 1 "$r" "an unlisted binary refuses with the not-reviewed line"
# The known limit: compressed text is invisible to the grep, which is what
# the human review before listing exists for. A listed PNG passes.
base; png_ztxt "$R/t/usr/local/bin/z.png" "id ZZTEST01"; listbin usr/local/bin/z.png
check B4 0 "$(run_tree)" "listed PNG with a deny value in zTXt passes (documented limit)"
base; mkdir -p "$R/t/usr/local/bin/__pycache__"
printf 'PYC\x00\x00' > "$R/t/usr/local/bin/__pycache__/x.cpython-311.pyc"; printf 'PYC\x00' > "$R/t/y.pyc"
check B6 0 "$(run_tree)" "bytecode a test run leaves (never committed) needs no review"
printf 'PYC\x00ZZTEST01\x00' > "$R/t/y.pyc"; check B7 1 "$(run_tree)" "but its contents are still grepped"
# Root reads a mode-000 file, so a plain user runs this case.
base; echo 'x' > "$R/t/usr/local/bin/locked"; chmod 000 "$R/t/usr/local/bin/locked"
cp "$SCRUB" "$R/scrub-copy"   # the checkout may sit under a 0700 home
chmod 755 "$R" "$R/scrub-copy"; chmod -R a+rX "$R/t" "$R/deny" "$R/deny.identity" 2>/dev/null
chmod 000 "$R/t/usr/local/bin/locked"
out=$(setpriv --reuid=65534 --regid=65534 --clear-groups "$R/scrub-copy" tree "$R/t" 2>&1); rc=$?
case $out in *'unreadable ./usr/local/bin/locked'*) ;; *) rc="$rc, no unreadable line" ;; esac
check B5 1 "$rc" "an unreadable file refuses (run as uid 65534)"
chmod 700 "$R"

echo "git modes"
G=$R/g
git init -q "$G"
cd "$G" || exit 1
git config user.name "Pub Lic"; git config user.email pub@example.invalid
mkdir tools hooks; cp "$SCRUB" tools/scrub; cp "$HOOKS"/pre-commit "$HOOKS"/pre-push hooks/
git config core.hooksPath hooks
echo clean > a; git add -A; git commit -q -m "first"; check G1 0 $? "clean commit accepted by pre-commit"
echo 'x 10.99.0.5' > b; git add b; git commit -q -m "leak" 2>/dev/null; check G2 1 $? "staged address refused by pre-commit"
git rm -q --cached b; rm b
git -c user.email=me@private.invalid commit -q --allow-empty -m "other identity" 2>/dev/null; check G3 1 $? "wrong author refused by pre-commit"
git commit -q --allow-empty --no-verify -m "message names Ada"; bad1=$(git rev-parse HEAD)
"$SCRUB" commit "$bad1" >/dev/null 2>&1; check G4 1 $? "deny value in a commit message refused"
git -c user.email=me@private.invalid commit -q --allow-empty --no-verify -m "identity"; bad2=$(git rev-parse HEAD)
"$SCRUB" commit "$bad2" >/dev/null 2>&1; check G5 1 $? "wrong author in a commit refused"
good=$(git rev-parse HEAD~2)
"$SCRUB" commit "$good" >/dev/null 2>&1; check G6 0 $? "clean commit passes"
z=0000000000000000000000000000000000000000
printf 'refs/heads/master %s refs/heads/master %s\n' "$bad2" "$z" | hooks/pre-push origin >/dev/null 2>&1
check G7 1 $? "pre-push refuses a range holding bad commits"
printf 'refs/heads/master %s refs/heads/master %s\n' "$good" "$z" | hooks/pre-push origin >/dev/null 2>&1
check G8 0 $? "pre-push passes a clean range"
printf 'refs/heads/master %s refs/heads/master %s\n' "$bad2" 1111111111111111111111111111111111111111 | hooks/pre-push origin >/dev/null 2>&1
check G9 1 $? "pre-push refuses when the remote sha is unknown"
git tag -a v1 -m "release for Ada" "$good"; tsha=$(git rev-parse v1)
printf 'refs/tags/v1 %s refs/tags/v1 %s\n' "$tsha" "$z" | hooks/pre-push origin >/dev/null 2>&1
check G11 1 $? "pre-push refuses an annotated tag naming a deny value"
git tag -d v1 >/dev/null; git tag -a v2 -m "release" "$good"; tsha=$(git rev-parse v2)
printf 'refs/tags/v2 %s refs/tags/v2 %s\n' "$tsha" "$z" | hooks/pre-push origin >/dev/null 2>&1
check G12 0 $? "pre-push passes a clean annotated tag"
# A side branch behind a master that already published bad1 and bad2: only
# commits off the mirrored master are scanned (a plain good..side range
# would sweep in bad1 and bad2 and refuse G21).
git update-ref refs/remotes/origin/master "$bad2"
side1=$(git commit-tree "$(git rev-parse "$bad2^{tree}")" -p "$bad2" -m "side")
side2=$(git commit-tree "$(git rev-parse "$bad2^{tree}")" -p "$side1" -m "side names Ada")
printf 'refs/heads/side %s refs/heads/side %s\n' "$side1" "$good" | hooks/pre-push origin >/dev/null 2>&1
check G21 0 $? "pre-push skips commits the mirrored master already published"
printf 'refs/heads/side %s refs/heads/side %s\n' "$side2" "$good" | hooks/pre-push origin >/dev/null 2>&1
check G22 1 $? "pre-push still refuses a new bad commit on that branch"
git update-ref -d refs/remotes/origin/master
# The same commits on an unmirrored remote branch are not public yet: taking
# them to master (or a new tag) scans them again.
git update-ref refs/remotes/origin/experimental "$bad2"
printf 'refs/heads/master %s refs/heads/master %s\n' "$side1" "$good" | hooks/pre-push origin >/dev/null 2>&1
check G23 1 $? "pre-push rescans an unmirrored branch's commits bound for master"
printf 'refs/tags/v3 %s refs/tags/v3 %s\n' "$side1" "$z" | hooks/pre-push origin >/dev/null 2>&1
check G24 1 $? "pre-push rescans them for a new tag"
git update-ref -d refs/remotes/origin/experimental
ln -s /etc/hostname lnk; git add lnk; git commit -q -m "link" 2>/dev/null; check G13 1 $? "staged symlink refused by pre-commit"
git rm -q --cached lnk; rm lnk
printf '#!/bin/sh\necho hi\n' > s.sh; git add s.sh; git update-index --chmod=-x s.sh
git commit -q -m "script" 2>/dev/null; check G14 1 $? "staged script without its executable bit refused"
git update-index --chmod=+x s.sh; git commit -q -m "script" 2>/dev/null; check G15 0 $? "same script with its executable bit accepted"
# Index and commit modes read the list from what they scan.
printf 'BIN\x00clean\x00' > b.dat; git add b.dat; git commit -q -m "binary" 2>/dev/null
check G16 1 $? "a staged binary without its reviewed hash refused by pre-commit"
printf '%s  b.dat\n' "$(sha256sum < b.dat | cut -d' ' -f1)" > tools/scrub-binaries
git add tools/scrub-binaries b.dat; git commit -q -m "binary" 2>/dev/null
check G17 0 $? "the same binary with its hash staged accepted"
binc=$(git rev-parse HEAD)
"$SCRUB" commit "$binc" >/dev/null 2>&1; check G18 0 $? "commit mode reads the list from that commit"
git commit -q --allow-empty --no-verify -m "no-op"
git rm -q --cached tools/scrub-binaries; git commit -q --no-verify -m "drop list"
"$SCRUB" commit "$(git rev-parse HEAD)" >/dev/null 2>&1; check G19 1 $? "a commit whose list lacks the binary refuses"
git show "$binc:tools/scrub-binaries" > tools/scrub-binaries; git add tools/scrub-binaries
git commit -q --no-verify -m "list back"
good=$(git rev-parse HEAD)
# A git failure is a refusal (exit 2), never a pass: corrupt one object.
# --no-hardlinks: the clone's loose objects are its own copies, so the
# corruption never reaches $G, which the cases below still use.
CG=$R/cg; git clone -q --no-hardlinks "$G" "$CG" 2>/dev/null
obj=$(cd "$CG" && git rev-parse HEAD:a)
f=$CG/.git/objects/$(printf %s "$obj" | cut -c1-2)/$(printf %s "$obj" | cut -c3-)
rc=none
if [ -f "$f" ]; then
	chmod u+w "$f"; printf 'garbage' > "$f"
	(cd "$CG" && "$SCRUB" index >/dev/null 2>&1); rc=$?
fi
check G20 2 "$rc" "a corrupt object makes index mode exit 2"
rm "$R/deny.identity"
"$SCRUB" commit "$good" >/dev/null 2>&1; check G10 2 $? "missing identity file refuses"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
