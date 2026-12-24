#!/usr/bin/env bash
# publish-maps-59.sh [--publish] <linux|mac|win> <pak_dir>
#
# Publish the per-map paks of the UE 5.9 downloadable map set to release maps-<plat>-v2 (v1 = 5.8,
# never touched), then sign it (sign-release.sh <plat> maps59). One .pak per map, produced by
# scripts/release59/build-all-paks-59.sh (see docs/RELEASE-5.9.md).
#
# DEFAULT IS A DRY RUN: validates every pak name and prints what would be uploaded. --publish uploads
# (creating maps-<plat>-v2 as a PRERELEASE if missing) and signs. Already-uploaded paks of the same
# name and size are skipped, so a re-run only sends new/changed maps.
#
# Name rules (UE pak mounting): every pak name must contain a dash; patch paks end in _P.pak.
# Anything else in <pak_dir> is ignored. Installers install every .pak on the release, so only put
# paks here that are meant to ship.
set -euo pipefail
PUBLISH=0; [ "${1:-}" = "--publish" ] && { PUBLISH=1; shift; }
PLAT="${1:?usage: publish-maps-59.sh [--publish] <linux|mac|win> <pak_dir>}"; DIR="${2:?pak_dir}"
case "$PLAT" in linux|mac|win) ;; win64) PLAT=win ;; *) echo "X bad platform '$PLAT'" >&2; exit 1 ;; esac
REPO="${UT_REPO:-ut4-hub/ut4-install}"; TAG="maps-$PLAT-v2"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -d "$DIR" ] || { echo "X no pak dir: $DIR" >&2; exit 1; }
paks=(); bad=0
for f in "$DIR"/*.pak; do
  [ -e "$f" ] || continue; n=$(basename "$f")
  case "$n" in *-*) ;; *) echo "X pak name has no dash (UE will not mount it): $n" >&2; bad=1 ;; esac
  case "$n" in *[!A-Za-z0-9._+-]*) echo "X unsafe character in pak name: $n" >&2; bad=1 ;; esac
  [ "$(wc -c < "$f" | tr -d ' ')" -gt 0 ] || { echo "X empty pak: $n" >&2; bad=1; }
  [ "$(wc -c < "$f" | tr -d ' ')" -lt 2000000000 ] || { echo "X $n is over GitHub's 2 GB asset cap" >&2; bad=1; }
  paks+=("$f")
done
[ ${#paks[@]} -gt 0 ] || { echo "X no .pak files in $DIR" >&2; exit 1; }
[ "$bad" = 0 ] || exit 1
echo "== $([ $PUBLISH = 1 ] && echo PUBLISH || echo DRY-RUN): ${#paks[@]} paks -> $TAG"
if [ "$PUBLISH" != 1 ]; then for f in "${paks[@]}"; do printf '   %s  %s bytes\n' "$(basename "$f")" "$(wc -c < "$f" | tr -d ' ')"; done; echo "== dry run only; re-run with --publish"; exit 0; fi
gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 || gh release create "$TAG" -R "$REPO" --prerelease --latest=false \
  --title "UT4 Maps ($PLAT) v2 (UE 5.9)" --notes "Per-map paks for the UE 5.9 client ($PLAT). Pairs with client-*-59-*. v1 is the UE 5.8 set." >/dev/null
gh release delete-asset "$TAG" release-index.json -R "$REPO" --yes >/dev/null 2>&1 || true   # index must match assets
gh release delete-asset "$TAG" release-index.json.sig -R "$REPO" --yes >/dev/null 2>&1 || true
have=$(gh release view "$TAG" -R "$REPO" --json assets -q '.assets[]|"\(.name) \(.size)"')
for f in "${paks[@]}"; do
  n=$(basename "$f"); sz=$(wc -c < "$f" | tr -d ' ')
  if printf '%s\n' "$have" | grep -qxF "$n $sz"; then echo "   have $n"; continue; fi
  echo "   upload $n"; gh release upload "$TAG" "$f" -R "$REPO" --clobber >/dev/null
done
bash "$HERE/../sign-release.sh" "$PLAT" maps59
echo "== PUBLISHED + signed $TAG"
