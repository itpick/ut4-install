#!/usr/bin/env bash
# Per-map downloadable paks for UE 5.9 (the maps-<plat>-v2 release). Local only: this never uploads.
#   build-all-paks-59.sh [Linux|Mac|Windows]      (default Linux)  -> $OUT/<Map>-<Suffix>.pak + checksums-<plat>.txt
# Env: E (tree root, default /mnt/nvme/ut4/ue59)  OUT (default $E/../maps59-<plat>)  MAPS_FILE (default maps-59.txt beside
#      this script)  VER (network version, default 59000000)  UNREALPAK  COOKED  ONLY="DM-Chill CTF-Face" (subset)
# Rules enforced here (UUTGameEngine::CheckVersionOfPakFile, UTGameEngine.cpp:594):
#   * pak name = <Map>-<Suffix>.pak  (validator strips after the LAST dash, so the name MUST contain a dash;
#     a patch pak would end _P.pak - map paks are not patches, so the suffix is a platform tag and never "_P")
#   * the pak carries <Map>-version.txt at ProjectDir() holding VER plus 2 trailing chars (the code does LeftChop(2))
# Suffix: <Plat>NoEditor (LinuxNoEditor / MacNoEditor / WindowsNoEditor), same as maps-<plat>-v1.
# Maps in [downloads] (+ [risky] if it was cooked) that are not in the cooked dir are skipped with a warning.
set -uo pipefail
PLAT="${1:-Linux}"; case "$PLAT" in Linux|Mac|Windows) ;; *) echo "plat: Linux|Mac|Windows" >&2; exit 2;; esac
HERE="$(cd "$(dirname "$0")" && pwd)"
E="${E:-/mnt/nvme/ut4/ue59}"; VER="${VER:-59000000}"; SUFFIX="${PLAT}NoEditor"
COOKED="${COOKED:-$E/UnrealTournament/Saved/Cooked/$PLAT}"
OUT="${OUT:-$(dirname "$E")/maps59-$PLAT}"
LIST="${MAPS_FILE:-$HERE/maps-59.txt}"; [ -f "$LIST" ] || LIST=/mnt/nvme/ut4/maps-59.txt
case "$PLAT" in Linux) UP=$E/Engine/Binaries/Linux/UnrealPak;; Mac) UP=$E/Engine/Binaries/Mac/UnrealPak;; Windows) UP=$E/Engine/Binaries/Win64/UnrealPak.exe;; esac
UP="${UNREALPAK:-$UP}"
[ -x "$UP" ] || { echo "no UnrealPak at $UP"; exit 1; }; [ -d "$COOKED" ] || { echo "no cooked dir $COOKED"; exit 1; }
mkdir -p "$OUT"
md5of() { if command -v md5sum >/dev/null; then md5sum "$1" | cut -d' ' -f1; else md5 -q "$1"; fi; }
sizemb() { du -m "$1" | cut -f1; }
if [ -n "${ONLY:-}" ]; then MAPS="$ONLY"
else MAPS=$(awk -v c="${COMMUNITY:-0}" '/^#/||/^[[:space:]]*$/{next} /^\[/{s=substr($0,2,length($0)-2); next} s=="downloads"||s=="risky"||(s=="community"&&c=="1"){print $1}' "$LIST"); fi
: > "$OUT/checksums-$PLAT.txt"; ok=0; fail=0; skip=0
for MAP in $MAPS; do
  PAK="$OUT/${MAP}-${SUFFIX}.pak"
  case "${MAP}-${SUFFIX}.pak" in *-*) ;; *) echo "FATAL: pak name has no dash"; exit 1;; esac
  UMAP=$(find "$COOKED" -name "${MAP}.umap" | head -1)
  [ -n "$UMAP" ] || { echo "SKIP $MAP (not cooked for $PLAT)"; skip=$((skip+1)); continue; }
  SRC=$(dirname "$UMAP")
  printf '%s\r\n' "$VER" > "$OUT/${MAP}-version.txt"
  RSP="$OUT/${MAP}-$PLAT.rsp"; : > "$RSP"
  for f in "$SRC/${MAP}".* "$SRC/${MAP}_BuiltData".*; do
    [ -e "$f" ] || continue
    echo "\"$f\" \"../../../${f#$COOKED/}\"" >> "$RSP"
  done
  echo "\"$OUT/${MAP}-version.txt\" \"../../../UnrealTournament/${MAP}-version.txt\"" >> "$RSP"
  rm -f "$PAK"
  if "$UP" "$PAK" -create="$RSP" -compress -mountpoint=../../../ > "$OUT/${MAP}-$PLAT.log" 2>&1 && [ -s "$PAK" ]; then
    sum=$(md5of "$PAK"); echo "$(basename "$PAK") $sum" >> "$OUT/checksums-$PLAT.txt"
    echo "OK   $sum  $(sizemb "$PAK")MB  $(basename "$PAK")"; ok=$((ok+1))
  else echo "FAIL $MAP (see $OUT/${MAP}-$PLAT.log)"; fail=$((fail+1)); fi
done
echo "done: ok=$ok skipped=$skip failed=$fail -> $OUT"; [ "$fail" = 0 ]
