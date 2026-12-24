#!/usr/bin/env bash
# tests/signing/run-windows.sh - drive docs/install.ps1 + scripts/sync-client.ps1 + ut-verify.ps1
# on a Windows machine (Windows PowerShell 5.1) against a stub release tree served over HTTP.
# Needs: a Linux host that can serve files to the Windows box (HTTP_HOST, python3) and ssh to
# the Windows box (WIN_SSH, may include -J jump). Nothing outside $WIN_DIR on the Windows box
# is touched. Example:
#   HTTP_USER=ubuntu HTTP_HOST=192.168.68.9 HTTP_BIND=192.168.122.1 \
#   WIN_JUMP=ubuntu@192.168.68.9 WIN_TARGET=builder@192.168.122.31 WIN_DIR='C:\Users\builder\ut4sig' \
#   bash tests/signing/run-windows.sh
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
: "${HTTP_USER:?}" "${HTTP_HOST:?}" "${HTTP_BIND:?}" "${WIN_TARGET:?}" "${WIN_DIR:?}"
J=(); [ -n "${WIN_JUMP:-}" ] && J=(-J "$WIN_JUMP")
PORT="${HTTP_PORT:-8099}"; BASE="http://$HTTP_BIND:$PORT"
H="$HTTP_USER@$HTTP_HOST"; RDIR=/tmp/ut4ps
F=$(mktemp -d); trap 'rm -rf "$F"' EXIT
PASS=0; FAIL=0
hsh() { ssh -o ConnectTimeout=10 "$H" "$@"; }
wsh() { ssh -o ConnectTimeout=10 "${J[@]}" "$WIN_TARGET" 'powershell -NoProfile -Command -'; }

# ---- fixtures (win64): throwaway key, client tag, store, maps, bulk archive; all signed ----
ssh-keygen -q -t ed25519 -N "" -f "$F/key" -C test
printf 'ut4-release namespaces="ut4-release" %s test\n' "$(cut -d' ' -f1,2 "$F/key.pub")" > "$F/allowed_signers"
T=client-win64-teststable; S=client-win64-store; M=maps-win-v1; B=client-win64-bulk
mkdir -p "$F/rel/$T" "$F/rel/$S" "$F/rel/$M" "$F/rel/$B" "$F/api/releases/tags" "$F/arc/UnrealTournament/Content/Paks"
printf 'exe' > "$F/exe.bin"; ESHA=$(shasum -a 256 "$F/exe.bin" | cut -d' ' -f1); cp "$F/exe.bin" "$F/rel/$S/$ESHA"
printf 'pak' > "$F/p.bin";   PSHA=$(shasum -a 256 "$F/p.bin"   | cut -d' ' -f1); cp "$F/p.bin"   "$F/rel/$S/$PSHA"
printf 'UnrealTournament.exe\t%s\t3\t%s\t0\nUnrealTournament/Content/Paks/base.pak\t%s\t3\t%s\t0\n' "$ESHA" "$ESHA" "$PSHA" "$PSHA" > "$F/rel/$T/manifest.tsv"
head -c 2048 /dev/urandom > "$F/rel/$M/CTF-One-WindowsNoEditor.pak"; head -c 3000 /dev/urandom > "$F/rel/$M/CTF-Two-WindowsNoEditor.pak"
jq -n --argjson a "[$(for f in "$F/rel/$M"/*.pak; do printf '{"name":"%s","size":%s,"browser_download_url":"%s/rel/%s/%s"},' "$(basename "$f")" "$(wc -c < "$f" | tr -d ' ')" "$BASE" "$M" "$(basename "$f")"; done | sed 's/,$//')]" '{assets:$a}' > "$F/api/releases/tags/$M"
printf 'exe' > "$F/arc/UnrealTournament.exe"; head -c 1500000 /dev/urandom > "$F/arc/UnrealTournament/Content/Paks/blob.pak"   # installer treats archives < 1 MB as corrupt
( cd "$F/arc" && COPYFILE_DISABLE=1 tar -cf - . | zstd -q -o "$F/ut.tar.zst" ); split -b 700000 -a 2 "$F/ut.tar.zst" "$F/rel/$B/ut4-client-win64.tar.zst.part-"
sg() { UT_SIGN_KEY_FILE="$F/key" UT_SIGN_ALLOWED="$F/allowed_signers" UT_SIGN_FROM_DIR="$1" bash "$ROOT/scripts/sign-release.sh" "$2" "$3" </dev/null >/dev/null 2>&1 || { echo "sign failed $3"; exit 2; }; }
sg "$F/rel/$T" win64 teststable; sg "$F/rel/$M" win maps; sg "$F/rel/$B" win64 bulk

# ---- publish to the web host, serve ----
hsh "rm -rf $RDIR && mkdir -p $RDIR/pristine $RDIR/www/repo && pkill -f 'http.server $PORT' ; true"
( cd "$F" && COPYFILE_DISABLE=1 tar cf - rel api ) | hsh "tar xf - -C $RDIR/pristine"
( cd "$ROOT" && COPYFILE_DISABLE=1 tar cf - scripts ) | hsh "tar xf - -C $RDIR/www/repo"
hsh "cd $RDIR/www && (nohup python3 -m http.server $PORT --bind $HTTP_BIND >/dev/null 2>&1 &) ; sleep 1"
reset() { hsh "cd $RDIR && rm -rf www/rel www/api && cp -r pristine/rel pristine/api www/ && $*"; }

# ---- installer copy: test trust anchor, no prompts, stop before prereqs/launch ----
python3 - "$ROOT/docs/install.ps1" "$F/allowed_signers" "$F/install-test.ps1" <<'PY'
import re,sys
s=open(sys.argv[1]).read(); k=open(sys.argv[2]).read().strip()
s=re.sub(r"^\$AllowedSigners = '.*'$", "$AllowedSigners = '"+k+"'", s, flags=re.M)
s=s.replace('if ([Environment]::UserInteractive) { try { Read-Host "Press Enter to close" } catch {} }','')
s=s.split('\nInstall-Client\nInstall-Maps')[0]+'\nInstall-Client\nInstall-Maps\nEnd-Phase\nWrite-Host "TEST-DONE"\n'
open(sys.argv[3],'w').write(s)
PY
grep -q "$(cut -d' ' -f2 "$F/key.pub" | cut -c1-30)" "$F/install-test.ps1" || { echo "anchor swap failed"; exit 2; }
wsh <<< "New-Item -ItemType Directory -Force '$WIN_DIR' | Out-Null" >/dev/null 2>&1
scp -q "${J[@]}" "$F/install-test.ps1" "$WIN_TARGET:$(echo "$WIN_DIR" | sed 's#\\#/#g')/install-test.ps1" || { echo "scp failed"; exit 2; }

# runcase <name> <expect-rc> <ps-env-lines> <extra-args> [grep-pattern]
runcase() {
  local name="$1" want="$2" envs="$3" args="$4" pat="${5:-}" out rc
  out=$(wsh <<PS 2>&1
\$ErrorActionPreference = 'Continue'
Remove-Item -Recurse -Force '$WIN_DIR\\inst' -ErrorAction SilentlyContinue
$envs
\$env:UT_RELEASE_BASE='$BASE/rel'; \$env:UT_RAW_BASE='$BASE/repo'; \$env:UT_API_BASE='$BASE/api'; \$env:UT_DIR='$WIN_DIR\\inst'; \$env:UT_LINE='5.8'
\$env:UT_DOWNLOAD_BASE='$BASE/rel/$TAGUSED'
\$o = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File '$WIN_DIR\\install-test.ps1' $args 2>&1
\$o | ForEach-Object { "\$_" }
"RC=\$LASTEXITCODE"
PS
)
  out=$(printf '%s' "$out" | tr -d '\r')
  rc=$(printf '%s\n' "$out" | sed -n 's/^RC=//p' | tail -1)
  if [ "$rc" = "$want" ] && { [ -z "$pat" ] || printf '%s' "$out" | grep -q "$pat"; }; then PASS=$((PASS+1)); echo "  PASS  $name"
  else FAIL=$((FAIL+1)); echo "  FAIL  $name (rc=$rc want=$want pattern='$pat')"; printf '%s\n' "$out" | tail -8 | sed 's/^/        | /'; fi
}
TAGUSED=$T
echo "== Windows PowerShell $(wsh <<<'$PSVersionTable.PSVersion.ToString()' 2>/dev/null | tr -d '\r')  built-in ssh-keygen: $(wsh <<<'(Get-Item "$env:SystemRoot\System32\OpenSSH\ssh-keygen.exe").VersionInfo.FileVersion' 2>/dev/null | tr -d '\r')"
reset true;                                    runcase "signed client (incremental) + signed maps installs" 0 "" "" "TEST-DONE"
reset 'cd www/rel/'$T' && echo x >> manifest.tsv'; runcase "manifest swapped after signing -> fatal, no fallback" 1 "" "" "verification failed"
reset 'cd www/rel/'$T' && sed -i "s/\"channel\": \"teststable\"/\"channel\": \"evil\"/" release-index.json'; runcase "tampered index -> signature invalid" 1 "" "" "SIGNATURE INVALID"
reset true;                                    runcase "expired index -> fatal" 1 "\$env:UT_NOW='4000000000'" "" "EXPIRED"
reset true;                                    runcase "rollback (lower sequence) -> fatal" 1 "New-Item -ItemType Directory -Force '$WIN_DIR\\inst\\.ut-seq' | Out-Null; Set-Content '$WIN_DIR\\inst\\.ut-seq\\seq-$T' '9999999999'" "" "ROLLBACK"
reset "rm www/rel/$T/release-index.json.sig www/rel/$M/release-index.json.sig"; runcase "missing signature: soft mode warns and installs" 0 "" "" "WITHOUT signature verification"
reset "rm www/rel/$T/release-index.json.sig www/rel/$M/release-index.json.sig"; runcase "missing signature: strict mode refuses" 1 "\$env:UT_REQUIRE_SIGNATURE='1'" "" "refusing to continue"
reset "cd www/rel/$M && echo tamper >> CTF-Two-WindowsNoEditor.pak"; runcase "map pak tampered after signing -> fatal" 1 "" "" "signed-hash check"
TAGUSED=$B
reset true;                                    runcase "bulk archive: signed parts install" 0 "" "-NoMaps" "TEST-DONE"
reset "cd www/rel/$B && printf X | dd of=ut4-client-win64.tar.zst.part-aa bs=1 seek=50 conv=notrunc 2>/dev/null"; runcase "bulk archive: part corrupted -> fatal" 1 "" "-NoMaps" "does not match its signed sha256"
reset "rm www/rel/$B/release-index.json.sig";  runcase "bulk archive: unsigned, soft mode installs" 0 "" "-NoMaps" "TEST-DONE"
reset "rm www/rel/$B/release-index.json.sig";  runcase "bulk archive: unsigned, strict mode refuses" 1 "\$env:UT_REQUIRE_SIGNATURE='1'" "-NoMaps" "refusing to continue"
hsh "pkill -f 'http.server $PORT'; rm -rf $RDIR" >/dev/null 2>&1
echo; echo "RESULT: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]
