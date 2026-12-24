#!/usr/bin/env bash
# package-client.sh <staged_dir> <plat> <out_dir> [prefix]
#
# Build the BULK-archive fallback the installers use when a release has no manifest.tsv:
#   <out_dir>/ut4-client-<plat>.tar.zst.part-aa, -ab, ...   (<= 1900 MiB each, GitHub's 2 GB cap)
# The archive root must match the manifest paths of the same build, so pass the same prefix you give
# make-store-manifest.sh (Linux 5.9: "Linux"; mac and win64: none).  *.pdb is always left out;
# UT_EXCLUDE adds more file-name globs (e.g. '*.debug *.sym').
# Requires: tar, zstd, split. Works with GNU tar and bsdtar.
set -euo pipefail
STAGE="${1:?staged_dir}"; PLAT="${2:?plat (linux|mac|win64)}"; OUT="${3:?out_dir}"; PREFIX="${4:-}"
SPLIT="${UT_SPLIT:-1992294400}"
[ -d "$STAGE" ] || { echo "X no staged dir: $STAGE" >&2; exit 1; }
command -v zstd >/dev/null || { echo "X zstd required" >&2; exit 1; }
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
ARCHIVE="ut4-client-${PLAT}.tar.zst"
rm -f "$OUT/$ARCHIVE" "$OUT/$ARCHIVE".part-*
EXC=(--exclude='*.pdb'); for g in ${UT_EXCLUDE:-}; do EXC+=(--exclude="$g"); done
W=$(mktemp -d "$OUT/.pkg.XXXXXX"); trap   # scratch next to the output (a small /tmp or quota-limited tmpfs broke big builds) 'rm -rf "$W"' EXIT
if [ -n "$PREFIX" ]; then          # archive root = $PREFIX/ ; a symlink avoids GNU-only --transform
  ln -s "$(cd "$STAGE" && pwd)" "$W/$PREFIX"; ( cd "$W" && tar -h "${EXC[@]}" -cf - "$PREFIX" ) | zstd -T0 -3 -q -o "$W/a.zst"
else
  ( cd "$STAGE" && tar "${EXC[@]}" -cf - . ) | zstd -T0 -3 -q -o "$W/a.zst"
fi
zstd -t -q "$W/a.zst"
SZ=$(wc -c < "$W/a.zst" | tr -d ' ')
if [ "$SZ" -le "$SPLIT" ]; then mv "$W/a.zst" "$OUT/$ARCHIVE"; else split -b "$SPLIT" -a 2 "$W/a.zst" "$OUT/$ARCHIVE.part-"; fi
ls -l "$OUT" | grep "$ARCHIVE" || true
