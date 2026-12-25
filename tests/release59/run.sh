#!/usr/bin/env bash
# tests/release59/run.sh - offline tests for the UE 5.8 / 5.9 game-line handling of the bash installers
# (install.command on macOS, install.sh on Linux) and the publish scripts' tag scheme (docs/RELEASE-5.9.md).
# Stub "GitHub releases" tree (file:// URLs) signed with a throwaway key; HOME is a temp dir. No network.
# Run with any bash:  /bin/bash tests/release59/run.sh   (3.2 on macOS)   or   bash tests/release59/run.sh
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
case "$(uname -s)" in Darwin) PLAT=mac; INST="$ROOT/docs/install.command"; R58="" ;; *) PLAT=linux; INST="$ROOT/docs/install.sh" ;; esac
echo "bash: $BASH_VERSION  plat: $PLAT"
ok()  { PASS=$((PASS+1)); printf '  PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL  %s  (%s)\n' "$1" "$2"; [ -f "$W/last.log" ] && sed 's/^/        | /' "$W/last.log" | tail -8; }
expect() { local n="$1" want="$2"; shift 2; "$@" >"$W/last.log" 2>&1; local rc=$?; if [ "$rc" = "$want" ]; then ok "$n"; else bad "$n" "rc=$rc want=$want"; fi; }
logged() { grep -q "$1" "$W/last.log" && ok "  ...output mentions: $1" || bad "  ...output mentions: $1" "missing"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "$2"; fi; }

ssh-keygen -q -t ed25519 -N "" -f "$W/key" -C test
printf 'ut4-release namespaces="ut4-release" %s test\n' "$(cut -d' ' -f1,2 "$W/key.pub")" > "$W/allowed_signers"
sign() { UT_SIGN_KEY_FILE="$W/key" UT_SIGN_ALLOWED="$W/allowed_signers" UT_SIGN_FROM_DIR="$1" bash "$ROOT/scripts/sign-release.sh" "$2" "$3" </dev/null; }

# ---- stub world: 5.8 (stable, store, maps-v1) and 5.9 (59-nightly, 59-stable, store-59, maps-v2) ----
R="$W/rel"; mkdir -p "$W/api/releases/tags"
if [ "$PLAT" = mac ]; then P58="UnrealTournament.app/Contents"; P59="UnrealTournament.app/Contents"; else P58="LinuxNoEditor"; P59="Linux"; fi
mk() {  # mk <label> <store tag> <content>   -> blocks in the store, manifest rows for hello + a Paks dir file
  local tag="$1" store="$2" txt="$3" f="$W/blk.$1" sha
  mkdir -p "$R/$store" "$R/$tag"; printf '%s\n' "$txt" > "$f"; sha=$(shasum -a 256 "$f" | cut -d' ' -f1); cp "$f" "$R/$store/$sha"
  local sz; sz=$(wc -c < "$f" | tr -d ' '); local px="$P58"; [ "${tag#*59}" != "$tag" ] && px="$P59"
  printf '%s/hello.txt\t%s\t%s\t%s\t0\n%s/UnrealTournament/Content/Paks/base-Test.pak\t%s\t%s\t%s\t0\n' "$px" "$sha" "$sz" "$sha" "$px" "$sha" "$sz" "$sha" > "$R/$tag/manifest.tsv"
}
mk "client-$PLAT-stable"     "client-$PLAT-store"    "client UE5.8"
mk "client-$PLAT-nightly"    "client-$PLAT-store"    "client UE5.8 nightly"
mk "client-$PLAT-59-nightly" "client-$PLAT-store-59" "client UE5.9 nightly"
mk "client-$PLAT-59-stable"  "client-$PLAT-store-59" "client UE5.9 stable"
# slow-link fixture: two 400 KB blocks in the 5.9 store + a tag that needs both (served by a throttled HTTP server below)
mkdir -p "$R/client-$PLAT-59-slow"; : > "$R/client-$PLAT-59-slow/manifest.tsv"
for n in 1 2; do
  head -c 400000 /dev/urandom > "$W/slow$n.bin"; sha=$(shasum -a 256 "$W/slow$n.bin" | cut -d' ' -f1); eval "SLOWSHA_$n=$sha"
  cp "$W/slow$n.bin" "$R/client-$PLAT-store-59/$sha"
  printf 'SlowTest/slow%s.bin\t%s\t400000\t%s\t0\n' "$n" "$sha" "$sha" >> "$R/client-$PLAT-59-slow/manifest.tsv"
done
# damaged-download fixtures: the program file first, then a "pak" stored as two .part blocks (which can't be verified by
# name). 59-split is fine in the store; in 59-broken the store itself holds a damaged part, so it can never install.
if [ "$PLAT" = mac ]; then RUNF="$P59/MacOS/UnrealTournament"; else RUNF="$P59/UnrealTournament.sh"; fi
for t in split broken; do
  d="$R/client-$PLAT-59-$t"; mkdir -p "$d"; printf '#!/bin/sh\n: %s\n' "$t" > "$W/run.$t"; r=$(shasum -a 256 "$W/run.$t" | cut -d' ' -f1); cp "$W/run.$t" "$R/client-$PLAT-store-59/$r"
  head -c 5000 /dev/urandom > "$W/$t.a"; head -c 3000 /dev/urandom > "$W/$t.b"; p=$(cat "$W/$t.a" "$W/$t.b" | shasum -a 256 | cut -d' ' -f1); eval "SHA_$t=$p"
  cp "$W/$t.a" "$R/client-$PLAT-store-59/$p.part-aa"; cp "$W/$t.b" "$R/client-$PLAT-store-59/$p.part-ab"
  [ "$t" = broken ] && head -c 100 "$W/$t.a" > "$R/client-$PLAT-store-59/$p.part-aa"
  printf '%s\t%s\t%s\t%s\t1\n%s/UnrealTournament/Content/Paks/base-Test.pak\t%s\t8000\t%s.part-aa,%s.part-ab\t0\n' "$RUNF" "$r" "$(wc -c < "$W/run.$t" | tr -d ' ')" "$r" "$P59" "$p" "$p" "$p" > "$d/manifest.tsv"
done
for v in v1 v2; do d="$R/maps-$PLAT-$v"; mkdir -p "$d"; echo "map-$v" > "$d/CTF-Test-$v.pak"
  jq -n --arg u "file://$d/CTF-Test-$v.pak" --arg n "CTF-Test-$v.pak" --argjson z "$(wc -c < "$d/CTF-Test-$v.pak" | tr -d ' ')" '{assets:[{name:$n,size:$z,browser_download_url:$u}]}' > "$W/api/releases/tags/maps-$PLAT-$v"; done
for c in stable nightly store 59-nightly 59-stable 59-slow 59-split 59-broken store-59 maps maps59; do
  d="$R/client-$PLAT-$c"; case "$c" in stable|nightly|store|59-*|store-59) ;; maps) d="$R/maps-$PLAT-v1" ;; maps59) d="$R/maps-$PLAT-v2" ;; esac
  sign "$d" "$PLAT" "$c" >/dev/null 2>"$W/sign.err" || { echo "sign $c failed"; cat "$W/sign.err"; exit 2; }
done
check "sign-release maps59 -> maps-$PLAT-v2 (index present)"  "[ -f '$R/maps-$PLAT-v2/release-index.json' ] && grep -q 'maps-$PLAT-v2' '$R/maps-$PLAT-v2/release-index.json'"
check "sign-release 59-nightly -> client-$PLAT-59-nightly"    "grep -q '\"tag\": \"client-$PLAT-59-nightly\"' '$R/client-$PLAT-59-nightly/release-index.json'"
check "sign-release store-59 -> client-$PLAT-store-59"        "grep -q '\"tag\": \"client-$PLAT-store-59\"' '$R/client-$PLAT-store-59/release-index.json'"

export UT_ALLOWED_SIGNERS="$W/allowed_signers" UT_RELEASE_BASE="file://$R" UT_REPO=test/test
unset UT_MIRROR_BASE UT_NOW UT_LINE UT_CHANNEL INSTALL_DIR DOWNLOAD_BASE
TRIM="$W/installer.sh"
if [ "$PLAT" = mac ]; then sed '/^# Clear the download quarantine/,$d' "$INST" > "$TRIM"; else cp "$INST" "$TRIM"; fi
awk -v k="ALLOWED_SIGNERS='$(cat "$W/allowed_signers")'" '/^ALLOWED_SIGNERS=/{print k; next} {print}' "$TRIM" > "$TRIM.2" && mv "$TRIM.2" "$TRIM"
DEF=$(sed -n 's/^DEFAULT_LINE="\(.*\)"/\1/p' "$TRIM"); OTHER=5.9; [ "$DEF" = 5.9 ] && OTHER=5.8
echo "installer default line: $DEF"
cp "$TRIM" "$W/installer.flipped.sh"; sed -i.b "s/^DEFAULT_LINE=\"$DEF\"/DEFAULT_LINE=\"$OTHER\"/" "$W/installer.flipped.sh"
check "the flip is exactly one line (DEFAULT_LINE)" "[ \$(diff '$TRIM' '$W/installer.flipped.sh' | grep -c '^>') = 1 ]"

H="$W/home"
I() {  # I <installer> <args...>   (HOME is the sandbox; nothing else is passed)
  local s="$1"; shift
  ( cd "$W" && HOME="$H" XDG_DATA_HOME="$W/xdg" UT_RAW_BASE="file://$ROOT" UT_API_BASE="file://$W/api" UT_PLAY_BASE="file://$ROOT/docs" UT_MAP_PAR=2 UT_DETAILS=1 bash "$s" "$@" </dev/null )
}
fresh() { rm -rf "$H" "$W/xdg"; mkdir -p "$H"; }
D58="$H/UnrealTournament58"; D59="$H/UnrealTournament59"

if [ "$DEF" = 5.8 ]; then
echo "== default (5.8) is unchanged"
fresh; expect "default run installs 5.8 (stable)" 0 I "$TRIM"
check "  ...into ~/UnrealTournament58"            "[ -f '$D58/$P58/hello.txt' ] && [ ! -e '$D59' ]"
check "  ...content is the 5.8 stable build"      "grep -q 'client UE5.8\$' '$D58/$P58/hello.txt'"
check "  ...5.8 maps (v1)"                         "ls '$D58/$P58/UnrealTournament/Content/Paks/' | grep -q 'CTF-Test-v1'"
check "  ...marker .ut-line = 5.8"                 "[ \"\$(cat '$D58/.ut-line')\" = 5.8 ]"
check "  ...no 5.9 notice shown"                   "! grep -q 'NEW major version' '$W/last.log'"

else
echo "== default (5.9, flipped): plain run installs 5.9 stable"
fresh; expect "plain run installs 5.9 (stable)" 0 I "$TRIM"
check "  ...into ~/UnrealTournament59"            "[ -f '$D59/$P59/hello.txt' ] && [ ! -e '$D58' ]"
check "  ...content is the 5.9 stable build"      "grep -q 'client UE5.9 stable\$' '$D59/$P59/hello.txt'"
check "  ...5.9 maps (v2)"                         "ls '$D59/$P59/UnrealTournament/Content/Paks/' | grep -q 'CTF-Test-v2'"
logged "NEW major version"
fresh; expect "--line 5.8 still gives 5.8"       0 I "$TRIM" --line 5.8
check "  ...5.8 stable build in ~/UnrealTournament58" "grep -q 'client UE5.8\$' '$D58/$P58/hello.txt'"
if [ "$PLAT" = mac ]; then
echo "== Apple Silicon only (MAC59_ARM64_ONLY=1)"
fresh; expect "arm64: plain run -> 5.9"          0 env UT_UNAME_M=arm64 bash -c "$(declare -f I); W='$W' H='$H' ROOT='$ROOT'; I '$TRIM'"
check "  ...5.9 installed"                          "[ -f '$D59/$P59/hello.txt' ]"
fresh; expect "x86_64: plain run -> 5.8 + notice" 0 env UT_UNAME_M=x86_64 bash -c "$(declare -f I); W='$W' H='$H' ROOT='$ROOT'; I '$TRIM'"
logged "Intel Macs is coming"
check "  ...5.8 installed, no 5.9 folder"           "[ -f '$D58/$P58/hello.txt' ] && [ ! -e '$D59' ]"
fresh; expect "x86_64: explicit --line 5.9 is refused" 2 env UT_UNAME_M=x86_64 bash -c "$(declare -f I); W='$W' H='$H' ROOT='$ROOT'; I '$TRIM' --line 5.9"
logged "Apple Silicon only"
fresh; expect "x86_64: UT_LINE=5.8 env fine"      0 env UT_UNAME_M=x86_64 UT_LINE=5.8 bash -c "$(declare -f I); W='$W' H='$H' ROOT='$ROOT'; I '$TRIM'"
fi
fi

echo "== --line 5.9 (nightly): fresh, separate, 5.9 maps"
fresh; expect "--line 5.9 --nightly installs" 0 I "$TRIM" --line 5.9 --nightly
logged "NEW major version"; logged "cannot play together"
check "  ...into ~/UnrealTournament59"            "[ -f '$D59/$P59/hello.txt' ]"
check "  ...content is the 5.9 nightly build (store-59)" "grep -q 'client UE5.9 nightly\$' '$D59/$P59/hello.txt'"
check "  ...5.9 maps (v2), not v1"                 "ls '$D59/$P59/UnrealTournament/Content/Paks/' | grep -q 'CTF-Test-v2' && ! ls '$D59/$P59/UnrealTournament/Content/Paks/' | grep -q 'CTF-Test-v1'"
check "  ...marker .ut-line = 5.9"                 "[ \"\$(cat '$D59/.ut-line')\" = 5.9 ]"
check "  ...signature verified for the 59 tags"    "grep -q 'Release index signature OK\\|Maps index signature OK' '$W/last.log'"

echo "== an existing 5.8 install is left alone"
fresh; I "$TRIM" --line 5.8 >/dev/null 2>&1; before=$(find "$D58" -type f -print0 | xargs -0 shasum | LC_ALL=C sort | shasum)
expect "5.9 run next to a 5.8 install"          0 I "$TRIM" --line 5.9 --nightly
logged "untouched"
check "  ...5.8 tree byte-identical afterwards"    "[ \"\$(find '$D58' -type f -print0 | xargs -0 shasum | LC_ALL=C sort | shasum)\" = \"$before\" ]"
check "  ...5.9 installed beside it"               "[ -f '$D59/$P59/hello.txt' ]"

echo "== line guard: never cross lines in one folder by accident"
fresh; I "$TRIM" --line 5.8 >/dev/null 2>&1; cp "$D58/.ut-line" "$W/l58"
expect "5.9 into the 5.8 folder (--dir) is refused" 1 I "$TRIM" --line 5.9 --nightly --dir "$D58"; logged "already holds a UE 5.8"
check "  ...5.8 folder untouched (still 5.8)"    "[ \"\$(cat '$D58/.ut-line')\" = 5.8 ] && grep -q 'client UE5.8\$' '$D58/$P58/hello.txt'"
fresh; I "$TRIM" --line 5.8 >/dev/null 2>&1; rm "$D58/.ut-line"   # legacy 5.8 install made before the marker existed
expect "legacy (marker-less) 5.8 folder is recognised and protected" 1 I "$TRIM" --line 5.9 --nightly --dir "$D58"
fresh; I "$TRIM" --line 5.9 --nightly >/dev/null 2>&1
expect "5.8 into a 5.9 folder is refused"        1 I "$TRIM" --line 5.8 --dir "$D59"; logged "already holds a UE 5.9"
expect "--allow-line-change opts in"              0 I "$TRIM" --line 5.8 --dir "$D59" --allow-line-change; logged "REPLACED"
check "  ...folder is now 5.8"                      "[ \"\$(cat '$D59/.ut-line')\" = 5.8 ]"
expect "bad --line value is rejected"             2 I "$TRIM" --line 6.0

echo "== env: UT_LINE=5.9 UT_CHANNEL=nightly"
fresh; expect "UT_LINE env selects 5.9" 0 env UT_LINE=5.9 UT_CHANNEL=nightly bash -c "$(declare -f I); W='$W' H='$H' ROOT='$ROOT'; I '$TRIM'"
check "  ...installed 5.9"                          "[ -f '$D59/$P59/hello.txt' ]"

if [ "$DEF" = 5.8 ]; then
echo "== the flip: DEFAULT_LINE=5.9 -> plain run gives 5.9 stable; 5.8 stays reachable"
fresh; I "$W/installer.sh" --line 5.8 >/dev/null 2>&1   # 5.8 first
expect "flipped installer, plain run"             0 I "$W/installer.flipped.sh"
check "  ...5.9 stable build in ~/UnrealTournament59" "grep -q 'client UE5.9 stable\$' '$D59/$P59/hello.txt'"
check "  ...old 5.8 install untouched"             "grep -q 'client UE5.8\$' '$D58/$P58/hello.txt'"
expect "flipped installer, --line 5.8 still updates 5.8" 0 I "$W/installer.flipped.sh" --line 5.8
check "  ...5.8 folder still 5.8"                   "[ \"\$(cat '$D58/.ut-line')\" = 5.8 ]"

else
echo "== un-flip: DEFAULT_LINE=5.8 -> plain run gives 5.8 stable; 5.9 stays reachable"
fresh; expect "un-flipped installer, plain run" 0 I "$W/installer.flipped.sh"
check "  ...5.8 stable build in ~/UnrealTournament58" "grep -q 'client UE5.8\$' '$D58/$P58/hello.txt'"
expect "un-flipped installer, --line 5.9 still installs 5.9" 0 I "$W/installer.flipped.sh" --line 5.9
check "  ...5.9 stable in ~/UnrealTournament59"       "grep -q 'client UE5.9 stable\$' '$D59/$P59/hello.txt'"
fi

echo "== slow link: stall protection falls back to a plain download (UT_MIN_SPEED)"
PY="${PY:-$(command -v python3 || true)}"
if [ -n "$PY" ]; then
  cat > "$W/slow.py" <<'PYEOF'
import http.server, os, re, sys, time
ROOT = sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        p = os.path.join(ROOT, self.path.lstrip('/').split('?')[0])
        if not os.path.isfile(p): self.send_error(404); return
        size = os.path.getsize(p); start = 0; code = 200
        m = re.match(r'bytes=(\d+)-', self.headers.get('Range', ''))
        if m: start = int(m.group(1)); code = 206
        self.send_response(code); self.send_header('Content-Length', str(size - start)); self.send_header('Accept-Ranges', 'bytes')
        if code == 206: self.send_header('Content-Range', 'bytes %d-%d/%d' % (start, size - 1, size))
        self.end_headers()
        with open(p, 'rb') as f:
            f.seek(start)
            while True:
                b = f.read(4096)
                if not b: break
                try: self.wfile.write(b)
                except Exception: return
                time.sleep(0.2 if size > 100000 else 0)       # ~20 KB/s for the big blocks, instant for small files
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
PYEOF
  SPORT=$((30000 + $$ % 20000)); "$PY" -I "$W/slow.py" "$SPORT" "$R" & SPID=$!; sleep 1
  SYNC() {  # SYNC <env assignments...>: sync the slow tag over HTTP at ~200 KB/s
    rm -rf "$W/d2"; mkdir -p "$W/d2"; printf 1 > "$W/d2/.st"
    ( cd "$ROOT" && env UT_RELEASE_BASE="http://127.0.0.1:$SPORT" UT_PAR=1 UT_STATEF="$W/d2/.st" "$@" bash scripts/sync-client.sh "$PLAT" "client-$PLAT-59-slow" "$W/d2" )
  }
  expect "slow link: below-threshold speed still completes (fallback)" 0 SYNC UT_MIN_SPEED=1000000 UT_STALL_TIME=1
  check "  ...both files intact"                   "[ \"\$(shasum -a 256 '$W/d2/SlowTest/slow1.bin' | cut -d' ' -f1)\" = '$SLOWSHA_1' ] && [ \"\$(shasum -a 256 '$W/d2/SlowTest/slow2.bin' | cut -d' ' -f1)\" = '$SLOWSHA_2' ]"
  logged "slow/stalled connection"
  expect "slow link: UT_MIN_SPEED=0 disables the protection" 0 SYNC UT_MIN_SPEED=0
  check "  ...both files intact"                   "[ \"\$(shasum -a 256 '$W/d2/SlowTest/slow1.bin' | cut -d' ' -f1)\" = '$SLOWSHA_1' ] && [ \"\$(shasum -a 256 '$W/d2/SlowTest/slow2.bin' | cut -d' ' -f1)\" = '$SLOWSHA_2' ]"
  if grep -q "slow/stalled" "$W/last.log"; then bad "  ...no stall handling when disabled" "stall message seen"; else ok "  ...no stall handling when disabled"; fi
  kill "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null
else echo "(python3 missing - slow-link test skipped)"; fi

echo "== ut4-play: exchange auth is the default for a 5.9 install"
fresh; I "$TRIM" --line 5.9 --nightly >/dev/null 2>&1; I "$TRIM" --line 5.8 >/dev/null 2>&1
[ "$PLAT" = linux ] && { : > "$D59/$P59/UnrealTournament.sh"; : > "$D58/$P58/UnrealTournament.sh"; }   # launch targets for ut4-play
PY=$(command -v python3 || true)
if [ -n "$PY" ]; then
  cat > "$W/master.py" <<'PYEOF'
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def _j(self, o):
        b = json.dumps(o).encode(); self.send_response(200); self.send_header('Content-Type','application/json'); self.send_header('Content-Length',str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_POST(self):
        self.rfile.read(int(self.headers.get('Content-Length') or 0))
        self._j({"access_token":"a"*32,"refresh_token":"b"*32,"account_id":"c"*32,"displayName":"tester","expires_in":3600,"refresh_expires":7200,"token_type":"bearer"})
    def do_GET(self): self._j({"code":"d"*32})
    def do_DELETE(self): self._j({})
    def log_message(self,*a): pass
http.server.HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
PYEOF
  PORT=$((20000 + $$ % 20000)); "$PY" -I "$W/master.py" "$PORT" & MPID=$!; sleep 1
  PLAYCASE() {  # PLAYCASE <dir> -> prints the dry-run launch line
    ( cd "$W" && HOME="$H" UT4_PLAY_STORE=file UT4_PLAY_SERVER="http://127.0.0.1:$PORT" XDG_CONFIG_HOME="$W/xdg-cfg" \
        bash "$1/ut4-play" --dir "$1" --dry-run </dev/null 2>&1 )
  }
  rm -rf "$W/xdg-cfg"; mkdir -p "$W/xdg-cfg/ut4-play"
  # saved login for the stub master so no prompt is needed
  printf 'tester %s' "$(printf 'b%.0s' $(seq 1 32))" > "$W/xdg-cfg/ut4-play/$(printf '%s' "http://127.0.0.1:$PORT" | sed 's/[^A-Za-z0-9]/_/g')"
  PLAYCASE "$D59" > "$W/last.log" 2>&1; logged "AUTH_TYPE=exchangecode"
  PLAYCASE "$D58" > "$W/last.log" 2>&1; if grep -q "AUTH_TYPE=exchangecode" "$W/last.log"; then bad "5.8 install keeps seed auth" "got exchange"; else ok "5.8 install keeps seed auth (default unchanged)"; fi
  kill "$MPID" 2>/dev/null; wait "$MPID" 2>/dev/null
else echo "(python3 missing - ut4-play auth test skipped)"; fi

echo
echo "-- damaged downloads: heal, or fail loudly; never report a partial install as installed"
fresh; mkdir -p "$D59/.blockcache"; echo damaged > "$D59/.blockcache/$SHA_split.part-aa"
expect "a damaged cached part is fetched again and the install completes" 0 env UT_CHANNEL=split bash -c "$(declare -f I); W='$W' H='$H' ROOT='$ROOT'; I '$TRIM' --line 5.9 --no-maps"
check "  ...the assembled file is correct" "[ \"\$(shasum -a 256 '$D59/$P59/UnrealTournament/Content/Paks/base-Test.pak' | cut -d' ' -f1)\" = '$SHA_split' ]"
fresh; expect "a part that stays damaged fails the install" 1 env UT_CHANNEL=broken bash -c "$(declare -f I); W='$W' H='$H' ROOT='$ROOT'; I '$TRIM' --line 5.9 --no-maps"
check "  ...and never says it is installed" "! grep -qE 'already present|Installed to' '$W/last.log'"

echo
echo "-- promote-to-stable safety (tests/release59/promote-safety.sh)"
if bash "$ROOT/tests/release59/promote-safety.sh"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); fi

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
