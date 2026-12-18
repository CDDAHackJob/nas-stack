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

echo "tree mode"
base; check S1 0 "$(run_tree)" "clean tree passes"
base; echo 'peer=10.99.0.122' >> "$R/t/usr/local/bin/nas-x"; check S2 1 "$(run_tree)" "planted address reported"
base; echo '# ask Ada first' >> "$R/t/usr/local/bin/nas-x"; check S3 1 "$(run_tree)" "planted name reported, case ignored"
base; echo '# adapter and Canada' >> "$R/t/usr/local/bin/nas-x"; check S4 0 "$(run_tree)" "name inside ordinary words not reported"
base; echo 'ID=ata-MODEL-1ZD101_ZZTEST01' >> "$R/t/usr/local/bin/nas-x"; check S5 1 "$(run_tree)" "serial inside a by-id name reported"
base; echo '# runs on EXAMPLEHOST' >> "$R/t/usr/local/bin/nas-x"; check S6 1 "$(run_tree)" "hostname reported, case ignored"
base; touch "$R/t/usr/local/bin/keys-ada"; check S7 1 "$(run_tree)" "deny value in a path name reported"
base; printf '\x89PNG\x00\x01ZZTEST01\x00' > "$R/t/usr/local/bin/img.png"; check S8 1 "$(run_tree)" "serial inside a binary file reported"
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
ln -s /etc/hostname lnk; git add lnk; git commit -q -m "link" 2>/dev/null; check G13 1 $? "staged symlink refused by pre-commit"
git rm -q --cached lnk; rm lnk
printf '#!/bin/sh\necho hi\n' > s.sh; git add s.sh; git update-index --chmod=-x s.sh
git commit -q -m "script" 2>/dev/null; check G14 1 $? "staged script without its executable bit refused"
git update-index --chmod=+x s.sh; git commit -q -m "script" 2>/dev/null; check G15 0 $? "same script with its executable bit accepted"
good=$(git rev-parse HEAD)
rm "$R/deny.identity"
"$SCRUB" commit "$good" >/dev/null 2>&1; check G10 2 $? "missing identity file refuses"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
