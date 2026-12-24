#!/usr/bin/env bash
# ut4test.sh - automated client smoke/render test for a cooked UT4 Linux client.
#
#   ut4test.sh [options] <client-dir> <maps>
#
#   <client-dir>  staged client root (contains Engine/ and UnrealTournament/)
#   <maps>        maps.txt style file, or comma list: "DM-Outpost23,CTF-Face:CTF"
#                 entry = Map[:GameMode[:BotFill]]  (mode inferred from prefix)
#
# Options:
#   -o DIR     output root (default: ./clienttest-out ; run goes in <DIR>/<run-id>)
#   -r ID      run id (default: UTC timestamp)
#   -s SECS    game-time seconds to play per map (default 60)
#   -w SECS    wall-clock hard limit per map (default 240)
#   -i IMAGE   docker image providing Mesa/Vulkan userland (default ut4-mapport-editor:mesa24)
#   -N         run natively (no docker); host must have a Vulkan driver
#   -b FILE    cook baseline json (default: baseline.json next to this script)
#   -x ARGS    extra client args
#   -P         join as a real player (default: spectator) and ready up via console
# The client runs with NO network (docker --network none) and crash reporter off.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$PWD/clienttest-out"; RUN="$(date -u +%Y%m%d-%H%M%S)"; SECS=60; WALL=240
IMAGE="${UT4TEST_IMAGE:-ut4-mapport-editor:mesa24}"; NATIVE=0; BASE="$HERE/baseline.json"; EXTRA=""
PLAYER=0
while getopts "o:r:s:w:i:Nb:x:P" o; do case $o in
  o) OUT="$OPTARG";; r) RUN="$OPTARG";; s) SECS="$OPTARG";; w) WALL="$OPTARG";;
  i) IMAGE="$OPTARG";; N) NATIVE=1;; b) BASE="$OPTARG";; x) EXTRA="$OPTARG";; P) PLAYER=1;; esac; done
shift $((OPTIND-1))
[ $# -ge 2 ] || { sed -n '2,20p' "$0"; exit 2; }
CLIENT="$(cd "$1" && pwd)"; MAPS="$2"
[ -d "$CLIENT/UnrealTournament/Binaries/Linux" ] || { echo "not a staged Linux client: $CLIENT"; exit 2; }
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"; RUNDIR="$OUT/$RUN"; mkdir -p "$RUNDIR"
FPS=30; TIMING="-benchmark -fps=$FPS"; [ -n "${UT4TEST_REALTIME:-}" ] && TIMING="";
FPS=30; FRAMES=$((SECS*FPS))
# screenshot schedule (frames, fixed timestep): 1/3, 2/3 and end of the play window
S1=$((FRAMES/3)); S2=$((FRAMES*2/3)); S3=$((FRAMES-10))

if [ -f "$MAPS" ]; then ENTRIES=$(grep -v '^\s*#' "$MAPS" | grep -v '^\s*$' | tr -d '\r'); else ENTRIES=$(echo "$MAPS" | tr ',' '\n'); fi

modefor() { case "$1" in DM-*) echo DM;; TDM-*) echo TDM;; CTF-*) echo CTF;; FR-*) echo FlagRun;; DUEL-*) echo Duel;; SHOWDOWN-*) echo Showdown;; *) echo DM;; esac; }

echo "[ut4test] run=$RUN client=$CLIENT secs=$SECS image=$IMAGE native=$NATIVE"
echo "$ENTRIES" | while IFS= read -r ent; do
  [ -z "$ent" ] && continue
  IFS=: read -r MAP MODE BOTS <<<"$ent"; MODE="${MODE:-$(modefor "$MAP")}"; BOTS="${BOTS:-4}"
  MD="$RUNDIR/$MAP"; rm -rf "$MD"; mkdir -p "$MD/saved" "$MD/esaved" "$MD/home"
  chmod -R a+rwX "$MD"
  echo "[ut4test] === $MAP mode=$MODE bots=$BOTS"
  # NB: -csvExecCmds drives timed console commands by frame (fixed timestep via -benchmark -fps)
  CMDS="r100:ViewNextPlayer,"
  [ $PLAYER = 1 ] && CMDS="60:ke * ServerToggleWarmup,"   # spectator follows a bot (SpectatorOnly: match starts by itself, nobody dies)
  CMDS+="${UT4TEST_EXTRA_CMDS:-}"   # optional extra timed commands, "frame:cmd,frame:cmd,"
  CMDS+="$((S1)):HighResShot 1280x720,$((S2-4)):obj list class=UTBot,$((S2)):HighResShot 1280x720,"
  CMDS+="$((S3-12)):GetAll UTGameState MatchState,$((S3-8)):obj list class=UTCharacter,$((S3)):HighResShot 1280x720"   # exit comes from -benchmarkseconds (a console quit would lose the CSV)
  SPECOPT="?SpectatorOnly=1"; [ $PLAYER = 1 ] && SPECOPT=""
  EXPECT_BOTS=true; URL="${MAP}?Game=${MODE}?BotFill=${BOTS}${SPECOPT}"
  if [ "$MODE" = none ]; then EXPECT_BOTS=false; URL="${MAP}"; fi   # e.g. UT-Entry (menu map)
  ARGS=("$URL" -windowed -ResX=1280 -ResY=720 -nosound -unattended -NOSPLASH -log
        -nocrashreports -NoCrashReportClient -RenderOffscreen $TIMING -benchmarkseconds=$((SECS+12))
        -csvCaptureFrames=$FRAMES "-csvExecCmds=$CMDS" -ExecCmds="stat unit" $EXTRA)
  START=$(date +%s)
  if [ $NATIVE = 1 ]; then
    ( cd "$CLIENT" && HOME="$MD/home" timeout -k 10 "$WALL" ./UnrealTournament/Binaries/Linux/UnrealTournament UnrealTournament "${ARGS[@]}" ) >"$MD/stdout.log" 2>&1
    RC=$?
    # native run writes Saved into the client dir; relocate (best effort)
    cp -r "$CLIENT/UnrealTournament/Saved/." "$MD/saved/" 2>/dev/null
  else
    docker rm -f "ut4ct-$RUN-$MAP" >/dev/null 2>&1
    MNT=(); for d in "$CLIENT"/Engine/*; do b=$(basename "$d"); [ "$b" = Saved ] || MNT+=(-v "$d:/client/Engine/$b:ro"); done
    for d in "$CLIENT"/UnrealTournament/*; do b=$(basename "$d"); [ "$b" = Saved ] || MNT+=(-v "$d:/client/UnrealTournament/$b:ro"); done
    timeout -k 15 "$WALL" docker run --rm --network none --name "ut4ct-$RUN-$MAP" \
      --device /dev/dri --group-add "$(getent group render | cut -d: -f3)" --group-add "$(getent group video | cut -d: -f3)" \
      -u "$(id -u):$(id -g)" -e HOME=/home/ut -v "$MD/home:/home/ut" "${MNT[@]}" \
      -v "$MD/esaved:/client/Engine/Saved" -v "$MD/saved:/client/UnrealTournament/Saved" -w /client \
      "$IMAGE" ./UnrealTournament/Binaries/Linux/UnrealTournament UnrealTournament "${ARGS[@]}" >"$MD/stdout.log" 2>&1
    RC=$?
    docker rm -f "ut4ct-$RUN-$MAP" >/dev/null 2>&1
  fi
  END=$(date +%s)
  python3 -I - "$MD/run.json" "$MAP" "$MODE" "$RC" "$((END-START))" "$EXPECT_BOTS" "$S1,$S2,$S3" "${ARGS[*]}" <<'PY'
import json,sys
p,m,mode,rc,wall,eb,shots,cmd=sys.argv[1:9]
json.dump({"map":m,"mode":mode,"rc":int(rc),"wall":int(wall),"expect_bots":eb=="true","platform":"linux",
           "shots_at":[int(x) for x in shots.split(",")],"cmdline":cmd},open(p,"w"))
PY
  echo "[ut4test] $MAP rc=$RC wall=$((END-START))s"
done
python3 -I "$HERE/analyze.py" --run "$RUNDIR" --baseline "$BASE" --platform linux --client "$CLIENT"
RC=$?
echo "[ut4test] report: $RUNDIR/report.html"
exit $RC
