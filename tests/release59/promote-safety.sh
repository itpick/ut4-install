#!/usr/bin/env bash
# tests/release59/promote-safety.sh - promote-to-stable.sh must never leave stable without its signed index:
# a failed upload exits non-zero with stable (assets + old index/sig) untouched and prints a clear ERROR line;
# a clean run swaps everything in and re-signs. Fake GitHub API on localhost, no network, no token.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
W=$(mktemp -d); SP=""; trap '[ -n "$SP" ] && kill "$SP" 2>/dev/null; rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -f "$W/err" ] && sed 's/^/        | /' "$W/err" | tail -6; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
for t in python3 jq curl; do command -v $t >/dev/null || { echo "SKIP: $t missing"; exit 0; }; done

cat > "$W/state.json" <<'EOF'
{"releases": {
 "client-linux-59-nightly": {"id": 1, "assets": [
   {"name": "manifest.json", "data": "NEW-manifest"}, {"name": "manifest.tsv", "data": "f.bin\taa\t5\taa.part-aa,aa.part-ab\t0\n"},
   {"name": "ut4-client-linux.tar.zst.part-aa", "data": "NEW-part-aa-content"}, {"name": "ut4-client-linux.tar.zst.part-ab", "data": "NEW-part-ab-content"},
   {"name": "release-index.json", "data": "nightly-index"}, {"name": "release-index.json.sig", "data": "nightly-sig"}]},
 "client-linux-59-stable": {"id": 2, "assets": [
   {"name": "manifest.json", "data": "OLD-manifest"}, {"name": "manifest.tsv", "data": "OLD-tsv"},
   {"name": "ut4-client-linux.tar.zst.part-aa", "data": "OLD-part-aa"}, {"name": "ut4-client-linux.tar.zst.part-ab", "data": "OLD-part-ab"},
   {"name": "ut4-client-linux.tar.zst.part-ac", "data": "OLD-stale-part"},
   {"name": "release-index.json", "data": "OLD-index"}, {"name": "release-index.json.sig", "data": "OLD-sig"}]},
 "client-linux-store-59": {"id": 3, "assets": [{"name": "aa.part-aa", "data": "123"}, {"name": "aa.part-ab", "data": "45"}]}
}}
EOF
cat > "$W/sign-stub.sh" <<'EOF'
#!/usr/bin/env bash
curl -s -X POST "$FAKE/sign/client-$1-$2" >/dev/null
EOF
dump() { curl -s "$FAKE/dump"; }
start() { # <FAIL_UPLOAD regex or empty>
  [ -n "$SP" ] && kill "$SP" 2>/dev/null; wait "$SP" 2>/dev/null; rm -f "$W/port"
  FAIL_UPLOAD="$1" python3 -I "$ROOT/tests/release59/fake_github.py" "$W/port" "$W/state.json" & SP=$!
  for _ in $(seq 1 50); do [ -s "$W/port" ] && break; sleep 0.1; done
  FAKE="http://127.0.0.1:$(cat "$W/port")"
}
run() { UT_LINE=5.9 UT_GH_TOKEN=x UT_RETRY_SLEEP=0 UT_API_URL="$FAKE/api" UT_UPLOADS_URL="$FAKE/up" UT_SIGN_SCRIPT="$W/sign-stub.sh" FAKE="$FAKE" \
  bash "$ROOT/scripts/promote-to-stable.sh" linux >"$W/out" 2>"$W/err"; }

echo "-- failed upload leaves stable untouched"
start 'part-ab'
before=$(dump | jq -S '."client-linux-59-stable"'); run; rc=$?
after=$(dump | jq -S '."client-linux-59-stable"')
check "exit code is non-zero" "[ $rc != 0 ]"
check "stable assets unchanged (old index, sig, parts, manifests intact)" "[ '$before' = '$after' ]"
check "old release-index.json + .sig still present" "echo '$after' | jq -e 'has(\"release-index.json\") and has(\"release-index.json.sig\")' >/dev/null"
check "no .promote-tmp left behind" "! echo '$after' | jq -e 'keys[]|select(endswith(\".promote-tmp\"))' >/dev/null"
check "stderr has 'ERROR upload FAILED: ut4-client-linux.tar.zst.part-ab (HTTP 500'" "grep -q 'ERROR upload FAILED: ut4-client-linux.tar.zst.part-ab (HTTP 500' '$W/err'"
check "failure is repeated in the final summary (last stderr lines)" "tail -2 '$W/err' | grep -q 'part-ab'"

echo "-- clean run swaps in and re-signs"
start ''
run; rc=$?; after=$(dump | jq -S '."client-linux-59-stable"')
check "exit code 0" "[ $rc = 0 ]"
check "parts + manifests are the new content sizes" "[ \$(echo '$after' | jq '.\"ut4-client-linux.tar.zst.part-aa\"') = 19 ] && [ \$(echo '$after' | jq '.\"manifest.json\"') = 12 ]"
check "stale part-ac removed" "! echo '$after' | jq -e 'has(\"ut4-client-linux.tar.zst.part-ac\")' >/dev/null"
check "index re-signed (index + sig present once)" "[ \$(echo '$after' | jq 'keys|map(select(startswith(\"release-index\")))|length') = 2 ]"
check "no .promote-tmp left behind" "! echo '$after' | jq -e 'keys[]|select(endswith(\".promote-tmp\"))' >/dev/null"

echo "-- a manifest that lists too few parts is refused"
sed 's/aa.part-aa,aa.part-ab/aa.part-aa/' "$W/state.json" > "$W/s2" && mv "$W/s2" "$W/state.json"
start ''
before=$(dump | jq -S '."client-linux-59-stable"'); run; rc=$?; after=$(dump | jq -S '."client-linux-59-stable"')
check "exit code is non-zero" "[ $rc != 0 ]"
check "says why" "grep -q 'add up to 3 bytes, the file has 5' '$W/out'"
check "stable unchanged" "[ '$before' = '$after' ]"

B4=""; for b in bash /opt/homebrew/bin/bash /usr/local/bin/bash; do "$b" -c 'declare -A x' 2>/dev/null && { B4=$b; break; }; done
if [ -n "$B4" ]; then
  echo "-- publishing a file the store already has, cut at another size, lists all stored parts"
  mkdir -p "$W/stage"; printf 'abcdefghij' > "$W/stage/big.pak"; sha=$(shasum -a 256 "$W/stage/big.pak" | cut -d' ' -f1)
  jq -n --arg s "$sha" '{releases:{"client-linux-59-nightly":{id:1,assets:[]},"client-linux-store-59":{id:3,assets:[{name:($s+".part-aa"),data:"abcd"},{name:($s+".part-ab"),data:"efgh"},{name:($s+".part-ac"),data:"ij"}]}}}' > "$W/state.json"
  start ''
  cp -R "$ROOT/scripts" "$W/scripts"; cp "$W/sign-stub.sh" "$W/scripts/sign-release.sh"
  FAKE="$FAKE" UT_SPLIT=8 UT_GH_TOKEN=x GH_TOKEN=x UT_API_URL="$FAKE/api" UT_UPLOADS_URL="$FAKE/up" "$B4" "$W/scripts/make-store-manifest.sh" "$W/stage" linux 59-nightly >"$W/out" 2>"$W/err"; rc=$?
  check "publish works" "[ $rc = 0 ]"
  murl=$(curl -s "$FAKE/api/releases/1/assets" | jq -r '.[]|select(.name=="manifest.tsv")|.url'); curl -s "$murl" > "$W/m.tsv"
  check "all three parts are listed" "[ \"\$(cut -f4 '$W/m.tsv')\" = '$sha.part-aa,$sha.part-ab,$sha.part-ac' ]"
else echo "(bash 4+ missing - publish test skipped)"; fi

echo "passed=$PASS failed=$FAIL"; [ "$FAIL" = 0 ]
