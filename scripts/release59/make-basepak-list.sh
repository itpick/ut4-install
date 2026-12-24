#!/usr/bin/env bash
# make-basepak-list.sh <unrealpak> <base.pak> <out basepak-<plat>.txt>
#
# The contract for map-pak builders: the exact set of files the client's always-installed base pak
# ships. A downloadable map pak must contain every package its map needs that is NOT listed here.
# Output: one mount-relative path per line ("UnrealTournament/Content/.../File.uasset"), the leading
# "../../../" removed, sorted (LC_ALL=C), no offsets/sizes, so it diffs cleanly between platforms.
# Treat a published list as stable: changing the base set means repacking community map paks
# (cheap, but every pak builder has to re-run; see docs/RELEASE-5.9.md).
set -euo pipefail
UP="${1:?UnrealPak binary}"; PAK="${2:?base pak}"; OUT="${3:?output file}"
[ -x "$UP" ] || { echo "X not executable: $UP" >&2; exit 1; }; [ -f "$PAK" ] || { echo "X no pak: $PAK" >&2; exit 1; }
"$UP" "$PAK" -List 2>&1 \
  | sed -n 's/^.*LogPakFile: Display: "\(.*\)" offset: .*$/\1/p' \
  | sed 's|^\(\.\./\)\{1,\}||; s|\\|/|g' | LC_ALL=C sort -u > "$OUT"
n=$(wc -l < "$OUT" | tr -d ' ')
[ "$n" -gt 0 ] || { echo "X no entries parsed from UnrealPak -List output" >&2; exit 1; }
echo "$OUT: $n files from $(basename "$PAK")"
