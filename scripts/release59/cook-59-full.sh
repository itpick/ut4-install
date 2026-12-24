#!/usr/bin/env bash
# Full-map UE 5.9 cook on picknode-02 (docker, shared DDC, --network none for the cook).
#   cook-59-full.sh client   thin client: cook+stage+pak the [base] maps (identical to cook-59.sh), then cook EVERY
#                            map in the list into Saved/Cooked/Linux so build-all-paks-59.sh can pack them.
#   cook-59-full.sh server   dedicated server: cook+stage+pak ALL maps for LinuxServer -> StagedBuilds/LinuxServer
#                            (input for the server image; the server needs every map the hub can spawn).
# Env: E=<engine/tree root> (default /mnt/nvme/ut4/ue59)  MAPS_FILE=<list> (default: maps-59.txt next to this script,
#      else /mnt/nvme/ut4/maps-59.txt)  COMMUNITY=0|1 (add the non-stock [community] maps; default 0 client, 1 server)  RISKY_MODE=pass|merge|skip (default pass)  UT4_DDC_DISABLE=1
# RISKY_MODE: pass = DM-Underland cooked in its own pass AFTER the main list (a crash cannot abort the main cook; the
#   cooker is run with -iterate so the main output is kept); merge = in the main list; skip = never. See maps-59.txt.
# Every cook passes -ini:Engine:[ConsoleVariables]:p.BodySetupSkipDDCThreshold=2000000000 (BSP collision workaround, docs/RELEASE-5.9.md).
set -uo pipefail
MODE="${1:-client}"; case "$MODE" in client|server) ;; *) echo "usage: $0 client|server" >&2; exit 2;; esac
R=/mnt/nvme/ut4; E="${E:-$R/ue59}"; HERE="$(cd "$(dirname "$0")" && pwd)"
LIST="${MAPS_FILE:-$HERE/maps-59.txt}"; [ -f "$LIST" ] || LIST=$R/maps-59.txt
RISKY_MODE="${RISKY_MODE:-pass}"
[ -f "$LIST" ] || { echo "no map list ($LIST)"; exit 1; }
# section reader: names in the given sections, '+'-joined, dedup, original order
maps() { awk -v want=" $* " '/^#/||/^[[:space:]]*$/{next} /^\[/{s=" "substr($0,2,length($0)-2)" "; next} s!=""&&index(want,s){if(!seen[$1]++)printf "%s%s",(n++?"+":""),($2!=""?$2:$1)}' "$LIST"; }
COMMUNITY="${COMMUNITY:-$([ "$MODE" = server ] && echo 1 || echo 0)}"
BASE=$(maps base); ALL=$(maps base downloads); RISKY=$(maps risky)
[ "$COMMUNITY" = 1 ] && ALL="$ALL+$(maps community)"
[ "$RISKY_MODE" = merge ] && ALL="$ALL+$RISKY"
mkdir -p $R/ue59-home
. $R/ut4-ddc-env.sh; ut4_ddc_init "$E"
IMG=ut4-mapport-editor:latest
step(){ echo; echo "=== [$(date +%T)] $*"; }
UAT() { docker run --rm --name "ut4-cook-59-$MODE" --network none "${UT4_DDC_DOCKER[@]}" -v $R:$R -w "$E" -u 1000:1000 -e HOME=$R/ue59-home $IMG \
  ./Engine/Build/BatchFiles/RunUAT.sh -nocompileuat BuildCookRun -project="$E/UnrealTournament/UnrealTournament.uproject" -noP4 \
  -skipbuild -nocompileeditor -IgnoreCookErrors -utf8output \
  -ini:Engine:[CookSettings]:MemoryMaxUsedPhysical=40000 -ini:Engine:[CookSettings]:MemoryMinFreePhysical=6000 \
  -ini:Engine:[ConsoleVariables]:p.BodySetupSkipDDCThreshold=2000000000 \
  "${UT4_DDC_UAT[@]}" "$@"; }
step "maps: base=$(echo "$BASE"|tr '+' '\n'|wc -l) all=$(echo "$ALL"|tr '+' '\n'|wc -l) risky=$RISKY ($RISKY_MODE) list=$LIST"
[ "${DRY_RUN:-0}" = 1 ] && { echo "BASE=$BASE"; echo "ALL=$ALL"; echo "RISKY=$RISKY"; exit 0; }
step "warm up AutomationTool (needs network once: NuGet restore into HOME)"
docker run --rm --network host -v $R:$R -w "$E" -u 1000:1000 -e HOME=$R/ue59-home $IMG ./Engine/Build/BatchFiles/RunUAT.sh -list 2>&1 | tail -3
if [ "$MODE" = client ]; then
  step "1/2 thin client: cook+stage+pak [base]"
  rm -rf "$E/UnrealTournament/Saved/StagedBuilds/Linux"
  UAT -platform=Linux -clientconfig=Development -cook -stage -pak -map="$BASE"; echo "=== CLIENT COOK EXIT $?"
  ls -la "$E/UnrealTournament/Saved/StagedBuilds/Linux/UnrealTournament/Content/Paks/" 2>&1
  step "2/2 cook all maps into Saved/Cooked/Linux (for per-map paks; staged build is untouched)"
  UAT -platform=Linux -clientconfig=Development -cook -iterate -map="$ALL"; echo "=== FULL COOK EXIT $?"
  if [ "$RISKY_MODE" = pass ] && [ -n "$RISKY" ]; then
    step "risky pass: $RISKY (a failure here is tolerated)"
    UAT -platform=Linux -clientconfig=Development -cook -iterate -map="$RISKY"; echo "=== RISKY COOK EXIT $?"
  fi
  step "cooked maps: $(find "$E/UnrealTournament/Saved/Cooked/Linux" -name '*.umap' ! -name '*BuiltData*' | wc -l)"
else
  step "server: cook+stage+pak ALL maps (LinuxServer)"
  rm -rf "$E/UnrealTournament/Saved/StagedBuilds/LinuxServer"
  UAT -server -noclient -serverplatform=Linux -serverconfig=Development -cook -stage -pak -map="$ALL"; echo "=== SERVER COOK EXIT $?"
  if [ "$RISKY_MODE" = pass ] && [ -n "$RISKY" ]; then
    step "risky pass: $RISKY (tolerated; not re-staged: the server image can only serve it if this succeeds and you re-run with RISKY_MODE=merge)"
    UAT -server -noclient -serverplatform=Linux -serverconfig=Development -cook -iterate -map="$RISKY"; echo "=== RISKY COOK EXIT $?"
  fi
  ls -la "$E/UnrealTournament/Saved/StagedBuilds/LinuxServer/UnrealTournament/Content/Paks/" 2>&1
fi
