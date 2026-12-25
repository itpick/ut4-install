#!/usr/bin/env bash
# promote-to-stable.sh <platform> [source_channel]
#
# Promote a tested build to the STABLE channel that the installer pins to by default.
# Mirrors every release asset (manifest.tsv/json + bulk tar parts) from
# client-<platform>-<source_channel> (default: nightly) onto client-<platform>-stable,
# so both the incremental (manifest + shared client-<platform>-store) and bulk-tarball
# install paths serve the promoted build. The shared block store is never touched -
# stable and nightly reference the same content-addressed blocks.
#
# Safe: new assets are uploaded and verified under temporary names first; only if all succeed are they swapped in
# and the index re-signed. A failed upload exits non-zero with stable (assets + signed index) untouched.
# Requires: bash, jq, curl. Token: $UT_GH_TOKEN, else `gh auth token`.
#
#   platform       mac | linux | win64
#   source_channel any channel tag suffix (default nightly); e.g. `5.8` for the
#                  one-time initial pin from the legacy client-<plat>-5.8 releases.
#
# UE 5.9 line: UT_LINE=5.9 promotes client-<plat>-59-nightly -> client-<plat>-59-stable (the 5.8
# stable/nightly releases are never touched). Without UT_LINE it behaves exactly as before.
set -u
PLAT="${1:?usage: promote-to-stable.sh <mac|linux|win64> [source_channel]}"
LINE_PFX=""; case "${UT_LINE:-5.8}" in 5.9|59) LINE_PFX="59-" ;; esac
SRC_CH="${2:-${LINE_PFX}nightly}"
REPO="${UT_REPO:-ut4-hub/ut4-install}"
TOKEN="${UT_GH_TOKEN:-$(gh auth token 2>/dev/null)}"
[ -n "$TOKEN" ] || { echo "X no token (set UT_GH_TOKEN or run gh auth login)"; exit 1; }

SRC_TAG="client-${PLAT}-${SRC_CH}"
DST_TAG="client-${PLAT}-${LINE_PFX}stable"
API="${UT_API_URL:-https://api.github.com/repos/$REPO}"
UP="${UT_UPLOADS_URL:-https://uploads.github.com/repos/$REPO}"
GH()  { curl -s -H "Authorization: token $TOKEN" "$@"; }
say() { echo "[$(date +%T)] $*"; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

say "promote $SRC_TAG -> $DST_TAG"

src_rid=$(GH "$API/releases/tags/$SRC_TAG" | jq -r '.id // empty')
[ -n "$src_rid" ] || { echo "X source release $SRC_TAG not found"; exit 1; }

# ensure the destination stable release exists (create if missing)
dst_rid=$(GH "$API/releases/tags/$DST_TAG" | jq -r '.id // empty')
if [ -z "$dst_rid" ]; then
  say "creating $DST_TAG release"
  dst_rid=$(GH -X POST "$API/releases" -d "{\"tag_name\":\"$DST_TAG\",\"name\":\"UT4 client ($PLAT) - stable\",\"body\":\"Stable channel for $PLAT. Promoted from $SRC_TAG. The installer pins here by default.\"}" | jq -r '.id // empty')
  [ -n "$dst_rid" ] || { echo "X could not create $DST_TAG"; exit 1; }
fi

# assets to mirror: everything except .pdb (never shipped) and the split index noise
# (the release-index files are never mirrored: an index is bound to its own tag. Stable gets its own, signed below.)
names=$(GH "$API/releases/$src_rid/assets?per_page=100" | jq -r '.[] | select((.name|test("\\.pdb$")|not) and (.name|test("^release-index\\.json(\\.sig)?$")|not)) | .name')
[ -n "$names" ] || { echo "X source release has no assets"; exit 1; }

# A manifest whose blocks are missing from the store, or don't add up to the file, breaks every fresh install: never promote it.
if printf '%s\n' "$names" | grep -qx manifest.tsv; then
  STORE_TAG="client-${PLAT}-store"; [ -n "$LINE_PFX" ] && STORE_TAG="$STORE_TAG-59"
  store_rid=$(GH "$API/releases/tags/$STORE_TAG" | jq -r '.id // empty')
  [ -n "$store_rid" ] || { echo "X block store $STORE_TAG not found - not promoting"; exit 1; }
  : > "$WORK/store.tsv"; page=1
  while :; do
    rows=$(GH "$API/releases/$store_rid/assets?per_page=100&page=$page" | jq -r '.[]|.name+"\t"+(.size|tostring)') || { echo "X can't list $STORE_TAG - not promoting"; exit 1; }
    [ -n "$rows" ] || break
    printf '%s\n' "$rows" >> "$WORK/store.tsv"; page=$((page+1))
  done
  murl=$(GH "$API/releases/$src_rid/assets?per_page=100" | jq -r '.[]|select(.name=="manifest.tsv")|.url')
  curl -fsSL -H "Authorization: token $TOKEN" -H "Accept: application/octet-stream" -o "$WORK/check.tsv" "$murl" || { echo "X can't read $SRC_TAG manifest.tsv - not promoting"; exit 1; }
  bash "$(cd "$(dirname "$0")" && pwd)/check-store-blocks.sh" "$WORK/check.tsv" "$WORK/store.tsv" || { echo "X $SRC_TAG does not match $STORE_TAG - not promoting"; exit 1; }
  rm -f "$WORK/check.tsv" "$WORK/store.tsv"
fi

# Phase A: fetch every asset and upload it next to the live one under "<name>.promote-tmp", verified by
# size/digest. Nothing live (assets, signed index) is touched, so any failure here leaves stable exactly
# as it was. Phase B (only if all of A succeeded) swaps the new assets in and re-signs at once.
. "$(cd "$(dirname "$0")" && pwd)/lib-release-swap.sh"
rs_init "$API" "$UP" "$TOKEN"
rs_clean_tmp "$dst_rid"
fail=0; uploaded=""
# manifests last in the swap, so a half-swapped release never has a new manifest pointing at old parts
names=$(printf '%s\n' "$names" | awk '/^manifest\./{m=m $0 "\n"; next} {print} END{printf "%s", m}')
while IFS= read -r name; do
  [ -n "$name" ] || continue
  src_json=$(GH "$API/releases/$src_rid/assets?per_page=100" | jq -c --arg n "$name" '.[]|select(.name==$n)')
  url=$(printf '%s' "$src_json" | jq -r .url); ssz=$(printf '%s' "$src_json" | jq -r .size)
  say "  fetch $name"
  # -f + exit status + size check: an HTTP error body or a transfer cut off mid-file must never be uploaded.
  if ! curl -fsSL -H "Authorization: token $TOKEN" -H "Accept: application/octet-stream" -o "$WORK/$name" "$url" \
     || [ ! -s "$WORK/$name" ] || [ "$(wc -c < "$WORK/$name" | tr -d ' ')" != "$ssz" ]; then
    rs_fail "$name" "download from $SRC_TAG failed"; rm -f "$WORK/$name"; fail=1; continue
  fi
  if rs_upload_tmp "$dst_rid" "$name" "$WORK/$name"; then uploaded="$uploaded$name
"; say "  -> uploaded+verified $name"; else fail=1; fi
  rm -f "$WORK/$name"
done <<EOF
$names
EOF

if [ "$fail" != 0 ]; then
  rs_clean_tmp "$dst_rid"
  echo "ERROR promotion FAILED, $DST_TAG left unchanged (old assets and signed index intact). Failures:" >&2
  rs_errors >&2; exit 1
fi

# Phase B: swap. The index is dropped only now (seconds before it is re-signed below), not before the transfers.
rs_drop_index "$dst_rid"
while IFS= read -r name; do
  [ -n "$name" ] || continue
  rs_swap "$dst_rid" "$name" || fail=1
done <<EOF
$uploaded
EOF

# Drop split parts on stable that the promoted build doesn't have (a smaller build has fewer
# parts). The installers probe part-aa, -ab, ... until the first gap, so leftover higher parts
# from the previous stable build would be appended to the new archive and corrupt it.
if [ "$fail" = 0 ]; then
  GH "$API/releases/$dst_rid/assets?per_page=100" | jq -r '.[] | select(.name|test("\\.part-[a-z]{2}$")) | "\(.id) \(.name)"' |
  while read -r aid aname; do
    printf '%s\n' "$names" | grep -qxF "$aname" && continue
    GH -X DELETE "$API/releases/assets/$aid" >/dev/null && say "  removed stale $aname"
  done
fi

if [ "$fail" = 0 ]; then
  # sign the promoted stable release (docs/SIGNING.md); UT_SIGN_REQUIRED=1 makes a failure fatal
  if ! GH_TOKEN="${GH_TOKEN:-$TOKEN}" bash "${UT_SIGN_SCRIPT:-$(cd "$(dirname "$0")" && pwd)/sign-release.sh}" "$PLAT" "${LINE_PFX}stable"; then
    if [ "${UT_SIGN_REQUIRED:-0}" = 1 ]; then echo "X signing failed (UT_SIGN_REQUIRED=1)"; exit 1; fi
    say "WARNING: $DST_TAG NOT signed (soft-mode installers will warn). Re-run: scripts/sign-release.sh $PLAT ${LINE_PFX}stable"
  fi
fi

if [ "$fail" = 0 ]; then
  say "DONE: $DST_TAG now serves the $SRC_CH build. Installer default (stable) will pick it up."
else
  echo "ERROR promotion completed with errors; $DST_TAG may be unsigned. Failures:" >&2; rs_errors >&2
  echo "Re-run to retry; sign: scripts/sign-release.sh $PLAT ${LINE_PFX}stable" >&2; exit 1
fi
