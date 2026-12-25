#!/usr/bin/env bash
# publish-client-59.sh [--publish] <plat> <staged_dir> [channel]
#
# One command for "package + publish a UE 5.9 client build" (docs/RELEASE-5.9.md):
#   1. blocks + manifests  -> client-<plat>-store-59 + client-<plat>-59-<channel>   (make-store-manifest.sh)
#   2. bulk fallback parts -> client-<plat>-59-<channel>   ut4-client-<plat>.tar.zst.part-*
#   3. signed index        -> release-index.json(.sig) on the build tag and the store (sign-release.sh)
#
# DEFAULT IS A DRY RUN: everything is hashed/split/packed into ./dryrun-59-<plat>/ as a file:// release
# tree (<dir>/<tag>/<asset>) and NOTHING is uploaded, created or signed. Add --publish to really upload.
# --publish creates missing releases as PRERELEASES (never "Latest"); the stable tag is only ever
# written by promote-to-stable.sh.
#
#   plat     linux | mac | win64
#   channel  nightly (the only value; stable is only ever written by promote-to-stable.sh)
#
# Per-platform defaults (override with the env vars):
#   linux  prefix "Linux" (5.9 stages as Linux/, 5.8 used LinuxNoEditor/), UT_EXCLUDE='*.debug *.sym'
#   mac    no prefix (UnrealTournament.app at the root)
#   win64  no prefix (UnrealTournament.exe at the root)
# Env: UT_PREFIX  override the manifest/archive path prefix     UT_EXCLUDE  extra file globs to leave out
#      UT_DRY_OUT  dry-run output dir     UT_SKIP_BULK=1  skip the tar.zst parts (incremental only)
#      UT_SKIP_SIGN=1  publish without signing (key stays on the maintainer machine); sign afterwards there.
#      Token: GH_TOKEN / UT_GH_TOKEN, else `gh auth token`.
#      UT_REPO (default ut4-hub/ut4-install)   UT_GH_TOKEN / gh auth token   signing key: see docs/SIGNING.md
set -euo pipefail
PUBLISH=0; [ "${1:-}" = "--publish" ] && { PUBLISH=1; shift; }
PLAT="${1:?usage: publish-client-59.sh [--publish] <linux|mac|win64> <staged_dir> [channel]}"
STAGE="${2:?staged_dir}"; CH="${3:-nightly}"
case "$PLAT" in linux|mac|win64) ;; *) echo "X bad platform '$PLAT'" >&2; exit 1 ;; esac
case "$CH" in nightly) ;; *) echo "X channel must be 'nightly' here (stable only via promote-to-stable.sh)" >&2; exit 1 ;; esac
[ -d "$STAGE" ] || { echo "X no staged dir: $STAGE" >&2; exit 1; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; SCRIPTS="$HERE/.."
REPO="${UT_REPO:-ut4-hub/ut4-install}"
PREFIX="${UT_PREFIX-}"
if [ -z "${UT_PREFIX+x}" ]; then case "$PLAT" in linux) PREFIX=Linux ;; esac; fi
if [ -z "${UT_EXCLUDE+x}" ]; then case "$PLAT" in linux) UT_EXCLUDE='*.debug *.sym basepak-*.txt' ;; *) UT_EXCLUDE='basepak-*.txt' ;; esac; fi   # basepak-<plat>.txt is a separate release asset, not game content
export UT_EXCLUDE
BUILD="59-$CH"; TAG="client-$PLAT-$BUILD"; STORE="client-$PLAT-store-59"
# the layout check that catches the classic mistake (wrong prefix => installer finds no game)
case "$PLAT" in
  linux) want="UnrealTournament.sh" ;; mac) want="UnrealTournament.app" ;; win64) want="UnrealTournament/Binaries/Win64/UnrealTournament.exe" ;;   # Windows 5.9 stage: Engine/ + UnrealTournament/ at the root, no top-level exe
esac
if [ "$PLAT" = win64 ] && [ ! -e "$STAGE/$want" ] && [ -e "$STAGE/UnrealTournament.exe" ]; then want="UnrealTournament.exe"; fi
[ -e "$STAGE/$want" ] || { echo "X $STAGE/$want not found: is <staged_dir> the Saved/StagedBuilds/<Platform> directory itself?" >&2; exit 1; }
echo "== $([ $PUBLISH = 1 ] && echo PUBLISH || echo DRY-RUN): $PLAT  stage=$STAGE  tag=$TAG  store=$STORE  prefix='${PREFIX}'  exclude='${UT_EXCLUDE}'"

if [ "$PUBLISH" = 1 ]; then
  command -v gh >/dev/null || { echo "X gh required for --publish" >&2; exit 1; }
  for t in "$STORE" "$TAG"; do
    gh release view "$t" -R "$REPO" >/dev/null 2>&1 || gh release create "$t" -R "$REPO" --prerelease --latest=false \
      --title "$t" --notes "UE 5.9 client ($PLAT). Managed by scripts/release59/publish-client-59.sh; see docs/RELEASE-5.9.md." >/dev/null
  done
  OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
  if [ "${UT_SKIP_BULK:-0}" != 1 ]; then
    # Bulk parts first, while the live release (parts + signed index) is untouched: upload every part under a
    # temporary name and verify it. Only if all landed are they swapped in (index dropped right before, re-signed
    # right after by make-store-manifest below). Any failure exits non-zero with the release exactly as it was.
    bash "$HERE/package-client.sh" "$STAGE" "$PLAT" "$OUT" "$PREFIX"
    . "$SCRIPTS/lib-release-swap.sh"
    TOKEN="${UT_GH_TOKEN:-${GH_TOKEN:-$(gh auth token)}}"
    rs_init "https://api.github.com/repos/$REPO" "https://uploads.github.com/repos/$REPO" "$TOKEN"
    RID=$(gh api "repos/$REPO/releases/tags/$TAG" -q .id)
    rs_clean_tmp "$RID"; parts=()
    for f in "$OUT"/ut4-client-"$PLAT".tar.zst*; do
      echo "upload $(basename "$f")"; rs_upload_tmp "$RID" "$(basename "$f")" "$f" || FAILED=1; parts+=("$(basename "$f")")
    done
    if [ "${FAILED:-0}" = 1 ]; then
      rs_clean_tmp "$RID"
      echo "ERROR publish FAILED, $TAG left unchanged (old parts and signed index intact). Failures:" >&2; rs_errors >&2; exit 1
    fi
    rs_drop_index "$RID"
    # parts left over from an older, bigger build would corrupt the join: remove old parts not in the new set
    gh release view "$TAG" -R "$REPO" --json assets -q '.assets[].name' | grep -E '^ut4-client-.*\.tar\.zst(\.part-[a-z]{2})?$' | while read -r a; do
      keep=0; for n in "${parts[@]}"; do [ "$n" = "$a" ] && keep=1; done; [ "$keep" = 1 ] || gh release delete-asset "$TAG" "$a" -R "$REPO" --yes >/dev/null; done || true
    for n in "${parts[@]}"; do rs_swap "$RID" "$n" || { echo "ERROR publish: swap failed; fix then re-run. Failures:" >&2; rs_errors >&2; exit 1; }; done
  fi
  bash "$SCRIPTS/make-store-manifest.sh" "$STAGE" "$PLAT" "$BUILD" "$PREFIX"      # manifests, then signs $TAG and $STORE
else
  OUT="${UT_DRY_OUT:-$PWD/dryrun-59-$PLAT}"; mkdir -p "$OUT"
  UT_DRY_RUN=1 UT_DRY_OUT="$OUT" bash "$SCRIPTS/make-store-manifest.sh" "$STAGE" "$PLAT" "$BUILD" "$PREFIX"
  OUT="$OUT/$TAG"
fi

if [ "$PUBLISH" != 1 ] && [ "${UT_SKIP_BULK:-0}" != 1 ]; then
  bash "$HERE/package-client.sh" "$STAGE" "$PLAT" "$OUT" "$PREFIX"
fi
if [ "$PUBLISH" = 1 ]; then
  if [ "${UT_SKIP_SIGN:-0}" = 1 ]; then echo "== UT_SKIP_SIGN=1: NOT signed here. Sign from the machine with the key: scripts/sign-release.sh $PLAT $BUILD && scripts/sign-release.sh $PLAT store-59"
  elif [ "${UT_SKIP_BULK:-0}" = 1 ]; then bash "$SCRIPTS/sign-release.sh" "$PLAT" "$BUILD"; fi
  echo "== PUBLISHED $TAG (parts + manifests + signed index). Test it, then: UT_LINE=5.9 scripts/promote-to-stable.sh $PLAT"
fi
[ "$PUBLISH" = 1 ] || { echo "== DRY-RUN complete: $OUT"; echo "   test it:  UT_RELEASE_BASE=file://$(dirname "$OUT") bash docs/install.sh --line 5.9 --nightly   (unsigned tree: soft mode warns)"; }
