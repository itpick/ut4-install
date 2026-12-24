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
# Idempotent: stale stable assets of the same name are deleted before re-upload.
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
API="https://api.github.com/repos/$REPO"
UP="https://uploads.github.com/repos/$REPO"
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

# Drop stable's old signed index before its assets change: until the new one is signed below the
# release reads "unsigned" (tolerated in soft mode), not "signed but wrong" (fatal for installers).
for iname in release-index.json release-index.json.sig; do
  old=$(GH "$API/releases/$dst_rid/assets?per_page=100" | jq -r --arg n "$iname" '.[]|select(.name==$n)|.id')
  [ -n "$old" ] && GH -X DELETE "$API/releases/assets/$old" >/dev/null
done

fail=0
while IFS= read -r name; do
  [ -n "$name" ] || continue
  url=$(GH "$API/releases/$src_rid/assets?per_page=100" | jq -r --arg n "$name" '.[]|select(.name==$n)|.url')
  say "  fetch $name"
  # -f + exit status: without them an HTTP error body (bad token, rate limit) or a transfer cut
  # off mid-file was non-empty, passed the -s test, and got uploaded over the stable asset.
  if ! curl -fsSL -H "Authorization: token $TOKEN" -H "Accept: application/octet-stream" -o "$WORK/$name" "$url" \
     || [ ! -s "$WORK/$name" ]; then
    echo "  X download failed: $name"; rm -f "$WORK/$name"; fail=1; continue
  fi
  # delete stale destination asset of the same name
  old=$(GH "$API/releases/$dst_rid/assets?per_page=100" | jq -r --arg n "$name" '.[]|select(.name==$n)|.id')
  [ -n "$old" ] && GH -X DELETE "$API/releases/assets/$old" >/dev/null
  ok=0
  for att in 1 2 3 4 5; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 30 --speed-limit 10240 --speed-time 180 --max-time 1800 \
      -H "Authorization: token $TOKEN" -H "Content-Type: application/octet-stream" \
      --data-binary @"$WORK/$name" "$UP/releases/$dst_rid/assets?name=$name")
    [ "$code" = 201 ] && { ok=1; break; }
    old=$(GH "$API/releases/$dst_rid/assets?per_page=100" | jq -r --arg n "$name" '.[]|select(.name==$n)|.id'); [ -n "$old" ] && GH -X DELETE "$API/releases/assets/$old" >/dev/null
    sleep 4
  done
  rm -f "$WORK/$name"
  if [ "$ok" = 1 ]; then say "  -> uploaded $name"; else echo "  X upload FAILED: $name"; fail=1; fi
done <<EOF
$names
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
  if ! GH_TOKEN="${GH_TOKEN:-$TOKEN}" bash "$(cd "$(dirname "$0")" && pwd)/sign-release.sh" "$PLAT" "${LINE_PFX}stable"; then
    if [ "${UT_SIGN_REQUIRED:-0}" = 1 ]; then echo "X signing failed (UT_SIGN_REQUIRED=1)"; exit 1; fi
    say "WARNING: $DST_TAG NOT signed (soft-mode installers will warn). Re-run: scripts/sign-release.sh $PLAT ${LINE_PFX}stable"
  fi
fi

if [ "$fail" = 0 ]; then
  say "DONE: $DST_TAG now serves the $SRC_CH build. Installer default (stable) will pick it up."
else
  echo "X promotion completed with errors - re-run to retry failed assets"; exit 1
fi
