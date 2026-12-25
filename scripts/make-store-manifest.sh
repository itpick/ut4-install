#!/bin/bash
# make-store-manifest.sh <staged_dir> <platform> <build_label>
#
# Content-addressed publish (Model B). For every file under <staged_dir> (except
# *.pdb): hash it, split into <=1.9 GB blocks named by the file's sha256, and
# upload ONLY blocks not already in the append-only store release
# `client-<platform>-store`. Then write a tiny per-build manifest to release
# `client-<platform>-<build_label>` (manifest.json) listing path -> sha -> blocks.
#
# Re-runnable + incremental: unchanged files upload nothing (their blocks already
# exist in the store). Requires: bash, jq, curl, sha256sum, split. Token: UT_GH_TOKEN, else `gh auth token` (never stored in a file)
#
# UE 5.9 line: a build label starting with "59-" (59-nightly, 59-stable) publishes into its OWN
# store, client-<plat>-store-59, so the 5.8 store/tags are never touched (docs/RELEASE-5.9.md).
#
# Env: UT_EXCLUDE   extra space-separated file-name globs to leave out (always excludes *.pdb)
#      UT_DRY_RUN=1 upload nothing and touch no release: hash + split everything and write the
#                   manifests and the blocks to $UT_DRY_OUT (default ./dryrun-<plat>-<build>) as
#                   a file:// release tree  <out>/<tag>/<asset>  that the installers can read
#                   (UT_RELEASE_BASE / UT_DOWNLOAD_BASE). No token needed.
set -u
# declare -A below needs bash 4+; macOS /bin/bash is 3.2, where it fails and the script limps on
[ "${BASH_VERSINFO[0]}" -ge 4 ] || { echo "X needs bash 4+ (on macOS run it with Homebrew bash)"; exit 1; }
STAGE="${1:?staged_dir}"; PLAT="${2:?platform}"; BUILD="${3:?build_label}"
# Optional 4th arg: a path prefix prepended to every manifest path (files are still
# read from STAGE). Use it so manifest paths match where the installer writes them -
# e.g. Linux wraps the client in LinuxNoEditor/, so pass PREFIX=LinuxNoEditor.
PREFIX="${4:-}"
REPO=ut4-hub/ut4-install
DRY="${UT_DRY_RUN:-0}"
TOKEN="${UT_GH_TOKEN:-$(gh auth token 2>/dev/null)}"
[ -n "$TOKEN" ] || [ "$DRY" = 1 ] || { echo "X no token (set UT_GH_TOKEN or run gh auth login)"; exit 1; }
STORE_SUF=store; case "$BUILD" in 59-*) STORE_SUF=store-59 ;; esac
STORE_TAG="client-${PLAT}-${STORE_SUF}"
BUILD_TAG="client-${PLAT}-${BUILD}"
SPLIT=${UT_SPLIT:-1992294400}   # 1900 MiB, < GitHub's 2 GB asset cap (override for tests)
API="${UT_API_URL:-https://api.github.com/repos/$REPO}"
UP="${UT_UPLOADS_URL:-https://uploads.github.com/repos/$REPO}"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
OUT="${UT_DRY_OUT:-./dryrun-${PLAT}-${BUILD}}"
if [ "$DRY" = 1 ]; then OUT="$(mkdir -p "$OUT" && cd "$OUT" && pwd)"; mkdir -p "$OUT/$STORE_TAG" "$OUT/$BUILD_TAG"; fi

GH()  { curl -s -H "Authorization: token $TOKEN" "$@"; }
say() { echo "[$(date +%T)] $*"; }
# portable helpers (works on Linux GNU coreutils AND macOS BSD tools)
fsize()    { stat -c%s "$1" 2>/dev/null || stat -f%z "$1"; }
sha256of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

[ -d "$STAGE" ] || { echo "X no staged dir: $STAGE"; exit 1; }
command -v jq >/dev/null || { echo "X jq required"; exit 1; }

ensure_release() {  # <tag> [prerelease] -> echoes release id
  local tag="$1" pre="${2:-false}" rid
  [ "$DRY" = 1 ] && { echo "dry:$tag"; return; }
  rid=$(GH "$API/releases/tags/$tag" | jq -r '.id // empty')
  [ -n "$rid" ] || rid=$(GH -X POST "$API/releases" \
        -d "{\"tag_name\":\"$tag\",\"name\":\"$tag\",\"prerelease\":$pre}" | jq -r '.id // empty')
  echo "$rid"
}

# All asset names on a release (paginated - the store can exceed 100). Fails on an API error
# instead of returning a short list (which made us re-upload, then delete-and-retry, blocks
# that were already in the store).
list_asset_names() {  # <release_id>
  local rid="$1" page=1 resp names
  [ "$DRY" = 1 ] && return 0
  while :; do
    resp=$(GH "$API/releases/$rid/assets?per_page=100&page=$page")
    printf '%s' "$resp" | jq -e 'type=="array"' >/dev/null 2>&1 \
      || { echo "X listing assets failed (page $page): $(printf '%s' "$resp" | head -c 200)" >&2; return 1; }
    names=$(printf '%s' "$resp" | jq -r '.[]|.name+"\t"+(.size|tostring)')   # name \t size
    [ -z "$names" ] && break
    printf '%s\n' "$names"
    page=$((page+1))
  done
}

# id of the asset called <name> on a release, searching every page (the store has >100 assets,
# so a page-1-only lookup missed most of them).
asset_id() {  # <release_id> <name>
  local rid="$1" name="$2" page=1 resp id
  [ "$DRY" = 1 ] && return 0
  while :; do
    resp=$(GH "$API/releases/$rid/assets?per_page=100&page=$page")
    printf '%s' "$resp" | jq -e 'type=="array" and length > 0' >/dev/null 2>&1 || return 0
    id=$(printf '%s' "$resp" | jq -r --arg n "$name" '.[]|select(.name==$n)|.id' | head -1)
    [ -n "$id" ] && { echo "$id"; return 0; }
    page=$((page+1))
  done
}

upload_asset() {  # <release_id> <name> <filepath>  (stall-resilient + delete-then-retry)
  local rid="$1" name="$2" fp="$3" code aid att
  if [ "$DRY" = 1 ]; then cp -f "$fp" "$OUT/${rid#dry:}/$name"; return 0; fi
  for att in 1 2 3 4 5 6; do
    # --speed-limit/--speed-time abort a stalled connection (<50 KB/s for 30s) so we
    # retry on a fresh socket instead of hanging forever (GitHub uploads can wedge).
    code=$(curl -s -o "$TMP/up.out" -w '%{http_code}' -X POST \
      --connect-timeout 30 --speed-limit 51200 --speed-time "${UT_STALL_SECS:-180}" \
      -H "Authorization: token $TOKEN" -H "Content-Type: application/octet-stream" \
      -X POST -T "$fp" "$UP/releases/$rid/assets?name=$name")
    [ "$code" = "201" ] && return 0
    # a stalled/failed POST can leave a partial 'starter' asset; delete it before retry
    aid=$(asset_id "$rid" "$name")
    [ -n "$aid" ] && GH -X DELETE "$API/releases/assets/$aid" >/dev/null
    say "  retry $name (att $att, http=${code:-stall})"; sleep 3
  done
  return 1
}

say "publish: staged=$STAGE plat=$PLAT build=$BUILD"
STORE_ID=$(ensure_release "$STORE_TAG"); [ -n "$STORE_ID" ] || { echo "X could not ensure store release"; exit 1; }
say "store release $STORE_TAG id=$STORE_ID"

# Set of blocks already in the store (skip re-upload = incremental).
declare -A HAVE; nhave=0
list_asset_names "$STORE_ID" > "$TMP/have.txt" || exit 1
while IFS=$'\t' read -r n z; do [ -n "$n" ] && { HAVE["$n"]="$z"; nhave=$((nhave+1)); }; done < "$TMP/have.txt"   # name -> size
say "store already holds $nhave blocks"

MANIFEST="$TMP/manifest.json"
: > "$TMP/files.ndjson"
NEW=0; SKIP=0; NFILES=0

# Walk files (exclude *.pdb), deterministic order.
while IFS= read -r f; do
  rel="${f#"$STAGE"/}"
  [ -n "$PREFIX" ] && rel="$PREFIX/$rel"
  NFILES=$((NFILES+1))
  sha=$(sha256of "$f")
  size=$(fsize "$f")
  xb=0; [ -x "$f" ] && xb=1          # executable bit (Linux/Mac need it restored on sync)
  blocks=()
  if [ "$size" -eq 0 ]; then
    :   # empty file: GitHub rejects 0-byte assets; store no block, sync recreates it empty
  elif [ "$size" -gt "$SPLIT" ]; then
    # split into <sha>.part-aa ...; upload the missing ones.
    pref="$TMP/blk."
    rm -f "${pref}"*
    # Part names don't say how big the parts are. If the store already has this file, cut it the way it was cut then
    # (the size of its first part), or the names computed here would not cover the stored parts (2026-12-25: a store
    # cut at 1 GB, republished with the 1.9 GB default, gave manifests that list 3 of 5 parts).
    psplit="${HAVE[${sha}.part-aa]:-$SPLIT}"; [ "$psplit" -gt 0 ] 2>/dev/null || psplit="$SPLIT"
    split -b "$psplit" -a 2 "$f" "$pref"
    for part in "${pref}"*; do
      # split -a 2 names blocks <pref>aa, <pref>ab, ...  -> suffix is the tail
      suf="part-${part#$pref}"    # e.g. part-aa
      bname="${sha}.${suf}"
      blocks+=("$bname")
      if [ "${HAVE[$bname]:-}" = "$(fsize "$part")" ]; then SKIP=$((SKIP+1)); else
        if [ -n "${HAVE[$bname]:-}" ]; then echo "X store part $bname has the wrong size (${HAVE[$bname]}): delete it and publish again"; exit 1; fi
        if upload_asset "$STORE_ID" "$bname" "$part"; then HAVE[$bname]=$(fsize "$part"); NEW=$((NEW+1)); say "  + $rel [$bname]"
        else echo "X upload failed: $bname"; exit 1; fi
      fi
    done
    rm -f "${pref}"*
  else
    bname="$sha"
    blocks+=("$bname")
    if [ -n "${HAVE[$bname]:-}" ]; then SKIP=$((SKIP+1)); else
      if upload_asset "$STORE_ID" "$bname" "$f"; then HAVE[$bname]="$size"; NEW=$((NEW+1)); say "  + $rel [$bname]"
      else echo "X upload failed: $bname"; exit 1; fi
    fi
  fi
  # emit one manifest file record (blocks as JSON array) - human/debug format
  jq -cn --arg p "$rel" --arg s "$sha" --argjson z "$size" --argjson x "$xb" \
     --argjson b "$(printf '%s\n' "${blocks[@]}" | jq -R . | jq -cs .)" \
     '{path:$p, sha256:$s, size:$z, blocks:$b, xbit:$x}' >> "$TMP/files.ndjson"
  # and a jq-free TSV row (path \t sha256 \t size \t block1,block2,... \t xbit) - this is
  # what the installers parse, so they need no jq (stock macOS ships none). xbit=1 => +x.
  bcsv="$(IFS=,; printf '%s' "${blocks[*]-}")"; [ -n "$bcsv" ] || bcsv="-"   # sentinel: empty file has no blocks; avoids an empty TSV field that read(IFS=tab) collapses
  printf '%s\t%s\t%s\t%s\t%s\n' "$rel" "$sha" "$size" "$bcsv" "$xb" >> "$TMP/files.tsv"
done < <(
  fargs=(! -name '*.pdb'); for g in ${UT_EXCLUDE:-}; do fargs+=(! -name "$g"); done
  find "$STAGE" -type f "${fargs[@]}" | LC_ALL=C sort)   # newline-delimited: portable (macOS sort lacks -z); UE paths have no newlines

say "files=$NFILES  new blocks uploaded=$NEW  reused=$SKIP"

# Assemble manifest.json (human/debug) and manifest.tsv (what installers parse)
jq -s --arg plat "$PLAT" --arg build "$BUILD" --arg store "$STORE_TAG" \
   '{schema:1, platform:$plat, build:$build, store_tag:$store, files:.}' \
   "$TMP/files.ndjson" > "$MANIFEST"
cp -f "$TMP/files.tsv" "$TMP/manifest.tsv"
MSIZE=$(fsize "$MANIFEST")
say "manifest.json = $MSIZE bytes; manifest.tsv = $(wc -l < "$TMP/manifest.tsv" | tr -d ' ') files"

# Every listed block must be in the store, and a file's blocks must add up to its size.
for n in "${!HAVE[@]}"; do printf '%s\t%s\n' "$n" "${HAVE[$n]}"; done > "$TMP/store.tsv"
bash "$(cd "$(dirname "$0")" && pwd)/check-store-blocks.sh" "$TMP/manifest.tsv" "$TMP/store.tsv" || { echo "X manifest does not match the store - nothing published"; exit 1; }

# Publish both manifests to the per-build release (replace if present).
BUILD_ID=$(ensure_release "$BUILD_TAG"); [ -n "$BUILD_ID" ] || { echo "X could not ensure build release"; exit 1; }
# The old signed index no longer matches once the manifests change: drop it first so the release
# reads "unsigned" (tolerated in soft mode) rather than "signed but wrong" (a hard failure for
# installers) until the new index is signed below.
for name in release-index.json release-index.json.sig; do
  [ "$DRY" = 1 ] && break
  old=$(asset_id "$BUILD_ID" "$name"); [ -n "$old" ] && GH -X DELETE "$API/releases/assets/$old" >/dev/null
done
for name in manifest.json manifest.tsv; do
  [ "$DRY" = 1 ] && break
  old=$(GH "$API/releases/$BUILD_ID/assets?per_page=100" | jq -r --arg n "$name" '.[]|select(.name==$n)|.id')
  [ -n "$old" ] && GH -X DELETE "$API/releases/assets/$old" >/dev/null
done
upload_asset "$BUILD_ID" "manifest.json" "$MANIFEST"          || { echo "X manifest.json upload failed"; exit 1; }
upload_asset "$BUILD_ID" "manifest.tsv"  "$TMP/manifest.tsv"  || { echo "X manifest.tsv upload failed";  exit 1; }
say "PUBLISH-OK $BUILD_TAG (manifest.json + manifest.tsv) -> store $STORE_TAG"

if [ "$DRY" = 1 ]; then say "DRY-RUN OK: release tree in $OUT ($BUILD_TAG, $STORE_TAG); nothing uploaded, nothing signed"; exit 0; fi

# Sign the build release (manifests + any bulk parts present) and the block store. See docs/SIGNING.md.
# Needs the release signing key (UT4_RELEASE_SIGNING_KEY / UT_SIGN_KEY_FILE / ~/.config/ut4-release-signing).
# UT_SIGN_REQUIRED=1 turns a signing failure into a failed publish (use it once installers are strict).
sign_rc=0
SIGN="$(cd "$(dirname "$0")" && pwd)/sign-release.sh"
# the store this build really uses: client-<plat>-store (5.8) or client-<plat>-store-59 (59-* builds)
for ch in "$BUILD" "${STORE_TAG#client-$PLAT-}"; do
  GH_TOKEN="${GH_TOKEN:-$TOKEN}" bash "$SIGN" "$PLAT" "$ch" || sign_rc=1
done
if [ "$sign_rc" != 0 ]; then
  if [ "${UT_SIGN_REQUIRED:-0}" = 1 ]; then echo "X signing failed (UT_SIGN_REQUIRED=1)"; exit 1; fi
  say "WARNING: release NOT signed (installers in soft mode will warn). Re-run: scripts/sign-release.sh $PLAT $BUILD"
fi
