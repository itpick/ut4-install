#!/usr/bin/env bash
# check-map-paks.sh - release gate for the downloadable per-map paks (maps-<plat>-v2).
#
#   check-map-paks.sh [-j JOBS] [-s SECS] [-o OUTDIR] [-a ALLOWLIST] <client-dir> <pak-dir> [Map ...]
#
# For every <Map>-<Plat>NoEditor.pak in <pak-dir> it starts the THIN client (<client-dir>: the staged/installed
# client with only the base pak) with that one pak added to Content/Paks - exactly how the installer lays maps out -
# loads the map offline with bots (ut4test.sh, docker + Mesa), and FAILS the map when the log shows a package the
# pak should have carried:
#     LoadErrors: ... a dependent package <X> ... was not available
#     LoadErrors: ... Failed to load Outer for resource ...
#     LogLongPackageNames: ... Can't Find URL        (map not found by short name)
#     or the map never loaded / the client crashed.
# Why this exists: the 7 maps in the base pak pass the normal client suite, but a downloaded map that was packed
# without its dependency closure (BSP "Shell" materials, sky curves, ...) loads "fine" and renders the default checker
# material. Run this on EVERY pak before publishing to maps-<plat>-v2.
#
# <client-dir> is never modified: JOBS hard-link copies (cp -al, same filesystem as -o) are used as work trees.
# Allowlist (default tests/client/map-pak-allowlist.txt): one extended regex per line (# comments), matched against the
# offending log line; matches are ignored ("known gone" content, e.g. removed team skins).
# Output: <OUTDIR>/<run>/<Map>/{stdout.log,findings.txt} and summary.txt; exit status != 0 if any map FAILs.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
JOBS=2; SECS=12; OUT="$PWD/mappak-check"; ALLOW="$HERE/map-pak-allowlist.txt"; RUN="$(date -u +%Y%m%d-%H%M%S)"
while getopts "j:s:o:a:r:" o; do case $o in j) JOBS="$OPTARG";; s) SECS="$OPTARG";; o) OUT="$OPTARG";; a) ALLOW="$OPTARG";; r) RUN="$OPTARG";; esac; done
shift $((OPTIND-1))
[ $# -ge 2 ] || { sed -n '2,24p' "$0"; exit 2; }
CLIENT="$(cd "$1" && pwd)"; PAKS="$(cd "$2" && pwd)"; shift 2
[ -d "$CLIENT/UnrealTournament/Content/Paks" ] || { echo "not a staged client: $CLIENT"; exit 2; }
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"; RD="$OUT/$RUN"; mkdir -p "$RD"
if [ $# -gt 0 ]; then MAPS="$*"; else MAPS=$(cd "$PAKS" && ls *.pak | sed -E 's/-(Linux|Windows|Mac)NoEditor\.pak$//' | sort -u); fi
ALLOWRE=""; [ -f "$ALLOW" ] && ALLOWRE=$(grep -v '^[[:space:]]*#' "$ALLOW" | grep -v '^[[:space:]]*$' | paste -sd'|' -)

# work trees: hard-link copies of the client (cheap) with the base pak only
WT=(); i=0
while [ $i -lt "$JOBS" ]; do
  d="$RD/wt$i"; mkdir -p "$d"; cp -al "$CLIENT/Engine" "$d/Engine"; mkdir -p "$d/UnrealTournament"
  for x in "$CLIENT"/UnrealTournament/*; do [ "$(basename "$x")" = Saved ] && continue; cp -al "$x" "$d/UnrealTournament/"; done
  # the base pak only: drop any map paks the client dir might already carry
  for p in "$d"/UnrealTournament/Content/Paks/*.pak; do case "$(basename "$p")" in UnrealTournament-*.pak) ;; *) rm -f "$p";; esac; done
  WT+=("$d"); i=$((i+1))
done

check_one() {  # check_one <map> <worktree>
  local map="$1" wt="$2" pak d="$RD/$1" rc
  pak=$(ls "$PAKS/$map"-*NoEditor.pak 2>/dev/null | head -1)
  [ -n "$pak" ] || { echo "FAIL $map (no pak in $PAKS)" > "$d.result"; return; }
  mkdir -p "$d"; ln "$pak" "$wt/UnrealTournament/Content/Paks/$(basename "$pak")" 2>/dev/null || cp "$pak" "$wt/UnrealTournament/Content/Paks/"
  bash "$HERE/ut4test.sh" -o "$d/run" -r r -s "$SECS" -w 300 "$wt" "$map" > "$d/ut4test.log" 2>&1
  rm -f "$wt/UnrealTournament/Content/Paks/$(basename "$pak")"
  local log="$d/run/r/$map/stdout.log"; cp "$log" "$d/stdout.log" 2>/dev/null
  if [ ! -s "$d/stdout.log" ]; then echo "FAIL $map (no client log)" > "$d.result"; return; fi
  grep -aE "LoadErrors:.*dependent package .* was not available|LoadErrors:.*Failed to load Outer|Can't Find URL" "$d/stdout.log" \
    | { if [ -n "$ALLOWRE" ]; then grep -avE "$ALLOWRE"; else cat; fi; } | sed -E 's/^\[[^]]*\]\[[^]]*\]//' | sort -u > "$d/findings.txt"
  local why=""
  [ -s "$d/findings.txt" ] && why="$(wc -l < "$d/findings.txt" | tr -d ' ') missing-dependency/URL error(s)"
  grep -aqE "Fatal error|Caught signal|Unhandled Exception|Critical error" "$d/stdout.log" && why="$why client crash"
  grep -aq "LoadMap: .*/$map" "$d/stdout.log" || why="$why map never loaded"
  if [ -z "$why" ]; then echo "PASS $map" > "$d.result"; else echo "FAIL $map ($why)" > "$d.result"; fi
  cat "$d.result"
}
export -f check_one 2>/dev/null || true
# simple worker pool: worker k takes maps k, k+JOBS, ...
set -- $MAPS; n=0; pids=()
for k in $(seq 0 $((JOBS-1))); do
  ( idx=0; for m in "$@"; do [ $((idx % JOBS)) = "$k" ] && check_one "$m" "${WT[$k]}"; idx=$((idx+1)); done ) &
  pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
cat "$RD"/*.result 2>/dev/null | sort > "$RD/summary.txt"
echo "== summary ($RD/summary.txt)"; cat "$RD/summary.txt"
echo "== distinct missing packages:"; cat "$RD"/*/findings.txt 2>/dev/null | grep -a "was not available" | sed -E 's/.*dependent package ([^ ]+) .*/\1/' | sort | uniq -c | sort -rn | head -40
rm -rf "${WT[@]}"
! grep -q '^FAIL' "$RD/summary.txt"
