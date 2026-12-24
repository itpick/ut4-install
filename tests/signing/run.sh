#!/usr/bin/env bash
# tests/signing/run.sh - offline tests for signed release indexes (docs/SIGNING.md).
# Builds a stub "GitHub releases" tree under a temp dir (file:// URLs), signs it with a throwaway
# key via scripts/sign-release.sh, then drives ut-verify.sh, sync-client.sh and the platform
# installer (install.command on macOS, install.sh on Linux) through the valid / tampered /
# expired / rollback / missing-signature cases. No network, no real releases touched.
# Run with any bash:   /bin/bash tests/signing/run.sh   (3.2 on macOS)   or   bash tests/signing/run.sh
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
case "$(uname -s)" in Darwin) PLAT=mac; INST="$ROOT/docs/install.command" ;; *) PLAT=linux; INST="$ROOT/docs/install.sh" ;; esac
R="$W/rel"; CH=teststable; TAG="client-$PLAT-$CH"; STORE="client-$PLAT-store"; MAPS="maps-$PLAT-v1"
echo "bash: $BASH_VERSION  plat: $PLAT"

ok()   { PASS=$((PASS+1)); printf '  PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL  %s  (%s)\n' "$1" "$2"; [ -f "$W/last.log" ] && sed 's/^/        | /' "$W/last.log" | tail -8; }
# expect <name> <rc> <cmd...> : run, compare exit status; output kept in $W/last.log
expect() { local n="$1" want="$2"; shift 2; "$@" >"$W/last.log" 2>&1; local rc=$?; if [ "$rc" = "$want" ]; then ok "$n"; else bad "$n" "rc=$rc want=$want"; fi; }
logged() { grep -q "$1" "$W/last.log" && ok "  ...output mentions: $1" || bad "  ...output mentions: $1" "missing"; }

# ---- throwaway keys ----
ssh-keygen -q -t ed25519 -N "" -f "$W/key" -C test
ssh-keygen -q -t ed25519 -N "" -f "$W/evil" -C evil
printf 'ut4-release namespaces="ut4-release" %s test\n' "$(cut -d' ' -f1,2 "$W/key.pub")" > "$W/allowed_signers"
sign() { UT_SIGN_KEY_FILE="${KEY:-$W/key}" UT_SIGN_ALLOWED="$W/allowed_signers" UT_SIGN_FROM_DIR="$1" bash "$ROOT/scripts/sign-release.sh" "$2" "$3" </dev/null; }

# ---- stub releases ----
mkdir -p "$R/$TAG" "$R/$STORE" "$R/$MAPS" "$W/api/releases/tags"
printf 'hello client\n' > "$W/hello.txt"; HSHA=$(shasum -a 256 "$W/hello.txt" | cut -d' ' -f1)
cp "$W/hello.txt" "$R/$STORE/$HSHA"
mkdir -p "$W/app"
printf 'UnrealTournament.app/Contents/hello.txt\t%s\t13\t%s\t0\nLinuxNoEditor/hello.txt\t%s\t13\t%s\t0\n' "$HSHA" "$HSHA" "$HSHA" "$HSHA" > "$R/$TAG/manifest.tsv"
head -c 4096 /dev/urandom > "$R/$TAG/ut4-client-$PLAT.tar.zst.part-aa"
head -c 2048 /dev/urandom > "$R/$MAPS/CTF-One-$PLAT.pak"; head -c 3000 /dev/urandom > "$R/$MAPS/CTF-Two-$PLAT.pak"
jq -n --arg b "file://$R/$MAPS" --argjson a "[$(for f in "$R/$MAPS"/*.pak; do printf '{"name":"%s","size":%s,"browser_download_url":"%s/%s"},' "$(basename "$f")" "$(wc -c < "$f" | tr -d ' ')" "file://$R/$MAPS" "$(basename "$f")"; done | sed 's/,$//')]" '{assets:$a}' > "$W/api/releases/tags/$MAPS"
sign "$R/$TAG" "$PLAT" "$CH" >/dev/null 2>"$W/sign.err" || { cat "$W/sign.err"; exit 2; }
sign "$R/$MAPS" "$PLAT" maps >/dev/null 2>&1 || exit 2
pristine() { rm -rf "$W/p"; mkdir -p "$W/p"; cp -R "$R/." "$W/p/"; }   # snapshot of the signed world
pristine
reset() { rm -rf "$R"; mkdir -p "$R"; cp -R "$W/p/." "$R/"; }

export UT_ALLOWED_SIGNERS="$W/allowed_signers" UT_RELEASE_BASE="file://$R" UT_REPO=test/test
unset UT_MIRROR_BASE UT_NOW

echo "== trust anchor consistency"
REALKEY=$(grep -v '^#' "$ROOT/allowed_signers" | head -1)
[ -n "$REALKEY" ] || bad "allowed_signers has a key" "empty"
for f in docs/allowed_signers docs/install.sh docs/install.command docs/install.ps1; do
  grep -qF "$REALKEY" "$ROOT/$f" && ok "$f carries the committed public key" || bad "$f carries the committed public key" "differs from allowed_signers"
done
echo "== library: ut_verify_index"
V() { ( . "$ROOT/scripts/ut-verify.sh"; ut_verify_index "$1" "${2:-}"; rc=$?; echo "rc=$rc"; exit $rc ); }
reset;                          expect "valid signature verifies"                   0 V "$TAG" "$W/st1"
[ "$(cat "$W/st1/seq-$TAG")" -gt 0 ] && ok "sequence recorded for anti-rollback" || bad "sequence recorded" "no state"
reset; sed -i.b 's/"channel": "teststable"/"channel": "evilstable"/' "$R/$TAG/release-index.json"
                                expect "tampered index fails (soft mode too)"        1 V "$TAG"; logged "SIGNATURE INVALID"
reset; UT_NOW=4000000000 expect "expired index fails"                                1 V "$TAG"; logged "EXPIRED"
reset; mkdir -p "$W/st2"; echo 9999999999 > "$W/st2/seq-$TAG"
                                expect "rollback (lower sequence) fails"             1 V "$TAG" "$W/st2"; logged "ROLLBACK"
reset; echo 1 > "$W/st3-ok" ; mkdir -p "$W/st3"; echo 1 > "$W/st3/seq-$TAG"
                                expect "higher-than-last sequence accepted"          0 V "$TAG" "$W/st3"
reset; rm "$R/$TAG/release-index.json.sig"
                                expect "missing signature: soft mode warns, rc=2"    2 V "$TAG"; logged "WITHOUT signature verification"
reset; rm "$R/$TAG/release-index.json.sig"; UT_REQUIRE_SIGNATURE=1 \
                                expect "missing signature: strict mode fails"        1 V "$TAG"
reset; KEY="$W/evil" expect "sign-release refuses a key not in allowed_signers" 1 sign "$R/$TAG" "$PLAT" "$CH"
reset; ( cd "$R/$TAG" && rm -f release-index.json.sig && ssh-keygen -Y sign -q -f "$W/evil" -n ut4-release release-index.json </dev/null )
                                expect "index signed by an unknown key fails"        1 V "$TAG"
reset; cp "$R/$TAG/release-index.json" "$R/$TAG/release-index.json.sig" "$W/" ; mkdir -p "$R/client-$PLAT-nightly"; cp "$W/release-index.json" "$W/release-index.json.sig" "$R/client-$PLAT-nightly/"
                                expect "stable index replayed as nightly fails"      1 V "client-$PLAT-nightly"; logged "replayed"
reset; ( cd "$R/$TAG" && rm -f release-index.json.sig && ssh-keygen -Y sign -q -f "$W/key" -n other-namespace release-index.json </dev/null )
                                expect "signature in the wrong namespace fails"      1 V "$TAG"
reset; ( . "$ROOT/scripts/ut-verify.sh"; ut_verify_index "$TAG" >/dev/null 2>&1; ut_check_file "$R/$TAG/manifest.tsv" manifest.tsv ) && ok "ut_check_file passes for an untouched file" || bad "ut_check_file passes" "failed"
reset; echo x >> "$R/$TAG/manifest.tsv"
( . "$ROOT/scripts/ut-verify.sh"; ut_verify_index "$TAG" >/dev/null 2>&1; ut_check_file "$R/$TAG/manifest.tsv" manifest.tsv ) >/dev/null 2>&1 && bad "ut_check_file catches a modified file" "passed" || ok "ut_check_file catches a modified file"

echo "== sync-client.sh (incremental path)"
S() { rm -rf "$W/d"; mkdir -p "$W/d"; ( cd "$ROOT" && UT_STATEF="$W/d/.st" bash scripts/sync-client.sh "$PLAT" "$TAG" "$W/d" ); }
reset;                          expect "signed release installs"                     0 S
[ "$(cat "$W/d/LinuxNoEditor/hello.txt" 2>/dev/null)" = "hello client" ] && ok "  ...file content correct" || bad "  ...file content correct" "missing"
reset; echo "tampered" > "$R/$TAG/manifest.tsv"
                                expect "manifest swapped after signing -> exit 3"    3 S; logged "does not match the signed index"
reset; echo "evil payload" > "$R/$STORE/$HSHA"
                                expect "tampered block fails the signed manifest hash" 1 S
reset; rm "$R/$TAG/release-index.json" "$R/$TAG/release-index.json.sig"
                                expect "unsigned release: soft mode installs"        0 S; logged "WITHOUT signature verification"
reset; rm "$R/$TAG/release-index.json" "$R/$TAG/release-index.json.sig"; UT_REQUIRE_SIGNATURE=1 \
                                expect "unsigned release: strict mode refuses"       3 S
reset; UT_NOW=4000000000 expect "expired index refused by sync"                      3 S
reset; sed -i.b 's/"sequence": [0-9]*/"sequence": 1/' "$R/$TAG/release-index.json"
                                expect "edited index refused by sync"                3 S
reset; rm -rf "$W/d"; mkdir -p "$W/d/.ut-seq"; echo 9999999999 > "$W/d/.ut-seq/seq-$TAG"
expect "rollback refused by sync" 3 bash -c "cd '$ROOT' && UT_STATEF='$W/d/.st' bash scripts/sync-client.sh $PLAT $TAG '$W/d'"
reset; mkdir -p "$W/mirror/$TAG"; cp "$R/$TAG/manifest.tsv" "$W/mirror/$TAG/"; echo "stale mirror manifest" > "$W/mirror/$TAG/manifest.tsv"
expect "stale mirror manifest falls back to GitHub's signed one" 0 env UT_MIRROR_BASE="file://$W/mirror" bash -c "rm -rf '$W/d'; mkdir -p '$W/d'; cd '$ROOT' && UT_STATEF='$W/d/.st' bash scripts/sync-client.sh $PLAT $TAG '$W/d'"

echo "== installer ($(basename "$INST")): maps + client end to end"
# run the installer up to (not including) its post-install launch steps
TRIM="$W/installer.sh"
if [ "$PLAT" = mac ]; then sed '/^# Clear the download quarantine/,$d' "$INST" > "$TRIM"; else cp "$INST" "$TRIM"; fi
# swap the embedded production trust anchor for the throwaway test key
awk -v k="ALLOWED_SIGNERS='$(cat "$W/allowed_signers")'" '/^ALLOWED_SIGNERS=/{print k; next} {print}' "$TRIM" > "$TRIM.2" && mv "$TRIM.2" "$TRIM"
grep -q "^ALLOWED_SIGNERS='ut4-release namespaces=\"ut4-release\" $(cut -d' ' -f1,2 "$W/key.pub")" "$TRIM" && ok "test trust anchor swapped into installer copy" || bad "test trust anchor swapped" "no"
I() {  # installer run against the stub world
  rm -rf "$W/i"; mkdir -p "$W/i/Content/Paks"
  [ "$PLAT" = mac ] && mkdir -p "$W/i/UnrealTournament.app"
  ( cd "$W" && UT_LINE=5.8 DOWNLOAD_BASE="file://$R/$TAG" UT_RAW_BASE="file://$ROOT" UT_API_BASE="file://$W/api" UT_MAP_PAR=2 UT_DETAILS=1 INSTALL_DIR="$W/i" \
      bash "$TRIM" </dev/null )
}
reset;                          expect "installer: signed client + signed maps"      0 I
ls "$W/i/Content/Paks/" 2>/dev/null | grep -q 'CTF-One' && ok "  ...maps installed" || bad "  ...maps installed" "$(ls "$W/i/Content/Paks" 2>&1)"
reset; echo tamper >> "$R/$MAPS/CTF-Two-$PLAT.pak"
                                expect "installer: pak tampered after signing -> fatal" 1 I; logged "signed-hash check"
[ ! -e "$W/i/Content/Paks/CTF-Two-$PLAT.pak" ] && ok "  ...tampered pak not left on disk" || bad "  ...tampered pak not left on disk" "present"
reset; head -c 100 /dev/urandom > "$R/$MAPS/CTF-Extra-$PLAT.pak"
jq '.assets += [{"name":"CTF-Extra-'$PLAT'.pak","size":100,"browser_download_url":"file://'"$R/$MAPS"'/CTF-Extra-'$PLAT'.pak"}]' "$W/api/releases/tags/$MAPS" > "$W/api.tmp"; cp "$W/api/releases/tags/$MAPS" "$W/api.orig"; cp "$W/api.tmp" "$W/api/releases/tags/$MAPS"
                                expect "installer: pak not in signed index is skipped" 0 I; logged "not in the signed index"
[ ! -e "$W/i/Content/Paks/CTF-Extra-$PLAT.pak" ] && ok "  ...unsigned pak not installed" || bad "  ...unsigned pak not installed" "installed"
cp "$W/api.orig" "$W/api/releases/tags/$MAPS"
reset; rm "$R/$MAPS/release-index.json.sig"
                                expect "installer: unsigned maps, soft mode"         0 I
reset; rm "$R/$MAPS/release-index.json.sig"; UT_REQUIRE_SIGNATURE=1 \
                                expect "installer: unsigned maps, strict mode"       1 I
reset; rm "$R/$TAG/release-index.json" "$R/$TAG/release-index.json.sig" "$R/$MAPS/release-index.json" "$R/$MAPS/release-index.json.sig"
                                expect "installer: fully unsigned world, soft mode"  0 I
reset; echo "x" >> "$R/$TAG/manifest.tsv"
                                expect "installer: tampered manifest -> no fallback" 1 I; logged "verification failed"

if command -v zstd >/dev/null 2>&1; then
echo "== installer: bulk archive path (parts hashed against the signed index)"
BT="client-$PLAT-bulk"; mkdir -p "$W/arc/LinuxNoEditor" "$W/arc/UnrealTournament.app/Contents"
printf '#!/bin/sh\necho hi\n' > "$W/arc/LinuxNoEditor/UnrealTournament.sh"; chmod +x "$W/arc/LinuxNoEditor/UnrealTournament.sh"
head -c 200000 /dev/urandom > "$W/arc/LinuxNoEditor/blob.bin"; echo x > "$W/arc/UnrealTournament.app/Contents/x"
mkdir -p "$R/$BT"; ( cd "$W/arc" && tar -cf - . | zstd -q -o "$W/ut.tar.zst" )
split -b 100000 -a 2 "$W/ut.tar.zst" "$R/$BT/ut4-client-$PLAT.tar.zst.part-"
sign "$R/$BT" "$PLAT" bulk >/dev/null 2>&1 || exit 2
pristine
B() {  # bulk install run
  rm -rf "$W/i"; mkdir -p "$W/i/Content/Paks"
  ( cd "$W" && UT_LINE=5.8 DOWNLOAD_BASE="file://$R/$BT" UT_RAW_BASE="file://$ROOT" UT_API_BASE="file://$W/api" UT_NO_MAPS=1 INSTALL_DIR="$W/i" bash "$TRIM" --no-maps </dev/null )
}
reset;                          expect "bulk: signed parts install"                  0 B
[ -f "$W/i/LinuxNoEditor/blob.bin" ] || [ -d "$W/i/UnrealTournament.app" ] && ok "  ...archive extracted" || bad "  ...archive extracted" "nothing"
reset; printf 'X' | dd of="$R/$BT/ut4-client-$PLAT.tar.zst.part-aa" bs=1 seek=50 conv=notrunc 2>/dev/null
                                expect "bulk: part corrupted after signing -> fatal" 1 B; logged "does not match its signed sha256"
reset; rm "$R/$BT/ut4-client-$PLAT.tar.zst.part-ab"
                                expect "bulk: missing part vs signed list -> fatal"  1 B; logged "do not match the signed index"
reset; mkdir -p "$W/m/$BT"; cp "$R/$BT"/ut4-client-* "$W/m/$BT/"; head -c 100000 /dev/urandom > "$W/m/$BT/ut4-client-$PLAT.tar.zst.part-aa"
expect "bulk: bad mirror copy is retried from GitHub" 0 env UT_MIRROR_BASE="file://$W/m" bash -c "$(declare -f B); R='$R' W='$W' BT='$BT' ROOT='$ROOT' TRIM='$TRIM' PLAT='$PLAT'; B"
reset; rm "$R/$BT/release-index.json" "$R/$BT/release-index.json.sig"
                                expect "bulk: unsigned, soft mode installs"          0 B
reset; rm "$R/$BT/release-index.json" "$R/$BT/release-index.json.sig"; UT_REQUIRE_SIGNATURE=1 \
                                expect "bulk: unsigned, strict mode refuses"         1 B
else echo "(zstd not installed - bulk archive tests skipped)"; fi

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
