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
# Self-contained paks: a downloaded map must carry every package it needs that the platform's BASE pak does not ship
# (stock maps use materials/meshes/textures the 7 base maps never touch, e.g. ShellResources BSP materials; without them
# the engine logs "a dependent package ... was not available" and BSP surfaces render as the default checker material).
#   CLOSURE_DIR  dir with <Map>-closure.txt (map_closure.py / make-closures.sh; default $HERE/closure, else /mnt/nvme/ut4/maps59-closure)
#   BASEPAK      the platform's basepak-<plat>.txt (make-basepak-list.sh output; default $HERE/basepak-<plat-short>.txt, else
#                /mnt/nvme/ut4/stage59/basepak-linux.txt). Each pak gets the cooked files of every closure package NOT in it.
#   NO_CLOSURE=1 old behaviour (map package + BuiltData only; DOES NOT WORK for stock maps).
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
CLOSURE_DIR="${CLOSURE_DIR:-}"; BASEPAK="${BASEPAK:-}"
if [ "${NO_CLOSURE:-0}" != 1 ]; then
  [ -n "$CLOSURE_DIR" ] || for d in "$HERE/closure" /mnt/nvme/ut4/maps59-closure; do [ -d "$d" ] && { CLOSURE_DIR="$d"; break; }; done
  if [ -z "$BASEPAK" ]; then case "$PLAT" in Linux) short=linux;; Mac) short=mac;; Windows) short=win;; esac
    for f in "$HERE/basepak-$short.txt" "/mnt/nvme/ut4/stage59/basepak-$short.txt"; do [ -f "$f" ] && { BASEPAK="$f"; break; }; done; fi
  [ -d "$CLOSURE_DIR" ] && [ -f "$BASEPAK" ] || { echo "FATAL: need CLOSURE_DIR (<Map>-closure.txt files) and BASEPAK (basepak-<plat>.txt); NO_CLOSURE=1 skips (broken for stock maps)"; exit 1; }
  # base package set: strip the file extension, one package path per line
  BASESET="$(mktemp)"; sed -E 's/\.(uasset|umap|uexp|ubulk|uptnl)$//' "$BASEPAK" | LC_ALL=C sort -u > "$BASESET"; trap 'rm -f "$BASESET"' EXIT
fi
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
  NEXTRA=0
  if [ "${NO_CLOSURE:-0}" != 1 ]; then
    CL="$CLOSURE_DIR/${MAP}-closure.txt"
    [ -f "$CL" ] || { echo "FAIL $MAP: no closure file $CL"; fail=$((fail+1)); continue; }
    # closure package -> mount-relative path (/Game/X -> UnrealTournament/Content/X, /Engine/X -> Engine/Content/X), minus the base pak
    sed -E 's|^/Game/|UnrealTournament/Content/|; s|^/Engine/|Engine/Content/|' "$CL" | grep -v '^Engine/Content/EditorResources' | LC_ALL=C sort -u | LC_ALL=C comm -23 - "$BASESET" > "$OUT/${MAP}-need.txt"
    # Sibling roots: references that live inside Blueprint defaults are missing from the registry closure (BP_Sky_Sphere loads
    # its C_Sky_*_Color curves at runtime). If the map needs anything under one of these cooked dirs, ship the whole dir
    # (minus the base pak). Extend from check-map-paks.sh findings ("dependent package ... was not available").
    for root in Engine/Content/EngineSky; do
      if grep -q "^$root/" "$OUT/${MAP}-need.txt" || sed -E 's|^/Game/|UnrealTournament/Content/|; s|^/Engine/|Engine/Content/|' "$CL" | grep -q "^$root/"; then
        ( cd "$COOKED" && find "$root" -type f \( -name '*.uasset' -o -name '*.umap' -o -name '*.uexp' -o -name '*.ubulk' -o -name '*.uptnl' \) ) | sed -E 's/\.[a-z]+$//' | LC_ALL=C sort -u | LC_ALL=C comm -23 - "$BASESET" >> "$OUT/${MAP}-need.txt"
      fi
    done
    LC_ALL=C sort -u "$OUT/${MAP}-need.txt" -o "$OUT/${MAP}-need.txt"
    while IFS= read -r rel; do
      [ -n "$rel" ] || continue
      for ext in uasset umap uexp ubulk uptnl; do
        f="$COOKED/$rel.$ext"; [ -e "$f" ] && { echo "\"$f\" \"../../../$rel.$ext\"" >> "$RSP"; NEXTRA=$((NEXTRA+1)); }
      done
    done < "$OUT/${MAP}-need.txt"
    LC_ALL=C sort -u "$RSP" -o "$RSP"
  fi
  echo "\"$OUT/${MAP}-version.txt\" \"../../../UnrealTournament/${MAP}-version.txt\"" >> "$RSP"
  rm -f "$PAK"
  if "$UP" "$PAK" -create="$RSP" -compress -mountpoint=../../../ > "$OUT/${MAP}-$PLAT.log" 2>&1 && [ -s "$PAK" ]; then
    sum=$(md5of "$PAK"); echo "$(basename "$PAK") $sum" >> "$OUT/checksums-$PLAT.txt"
    echo "OK   $sum  $(sizemb "$PAK")MB  $(basename "$PAK")  (+$NEXTRA closure files)"; ok=$((ok+1))
  else echo "FAIL $MAP (see $OUT/${MAP}-$PLAT.log)"; fail=$((fail+1)); fi
done
echo "done: ok=$ok skipped=$skip failed=$fail -> $OUT"; [ "$fail" = 0 ]
