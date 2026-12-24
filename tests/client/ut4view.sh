#!/usr/bin/env bash
# ut4view.sh - viewpoint screenshot mode: fly a spectator camera to listed viewpoints in one map and take
# high-res screenshots, to check a converted map's lighting/layout by eye.
#
#   ut4view.sh [options] <client-dir> <Map> <viewpoints.json>
#
#   viewpoints.json   [{"name":"spawn-red","loc":[x,y,z],"rot":[pitch,yaw,roll]}, ...]   (or {"viewpoints":[...]})
#
# Options:
#   -P PAK     extra pak file (or dir of *.pak) to mount next to the client's paks (the converted map); repeatable
#   -p IMG     original preview image (UTCC thumbnail / docs/previews/<Map>.jpg) shown beside the shots
#   -m MODE    game mode (default inferred from the map prefix)
#   -o DIR     output root (default ./viewtest-out); run goes in <DIR>/<run-id>/<Map>
#   -r ID      run id (default UTC timestamp)
#   -R WxH     screenshot resolution (default 1920x1080)
#   -S FRAMES  frames to wait after teleporting before the shot (default 45 at 30 fps: streaming + exposure)
#   -w SECS    wall-clock limit (default 900)
#   -i IMAGE   docker image with Mesa/Vulkan (default ut4-mapport-editor:mesa24)
# No bots, no network (docker --network none), crash reporter off. Output per map: shots/*.png, contact.png,
# index.json (gallery data for the map site) and report.html (preview beside the converted shots).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$PWD/viewtest-out"; RUN="$(date -u +%Y%m%d-%H%M%S)"; RES=1920x1080; SETTLE=45; WALL=900
IMAGE="${UT4TEST_IMAGE:-ut4-mapport-editor:mesa24}"; MODE=""; PREVIEW=""; PAKS=()
while getopts "P:p:m:o:r:R:S:w:i:" o; do case $o in
  P) PAKS+=("$OPTARG");; p) PREVIEW="$OPTARG";; m) MODE="$OPTARG";; o) OUT="$OPTARG";; r) RUN="$OPTARG";;
  R) RES="$OPTARG";; S) SETTLE="$OPTARG";; w) WALL="$OPTARG";; i) IMAGE="$OPTARG";; esac; done
shift $((OPTIND-1))
[ $# -eq 3 ] || { sed -n '2,22p' "$0"; exit 2; }
CLIENT="$(cd "$1" && pwd)"; MAP="$2"; VPS="$(cd "$(dirname "$3")" && pwd)/$(basename "$3")"
[ -d "$CLIENT/UnrealTournament/Binaries/Linux" ] || { echo "not a staged Linux client: $CLIENT"; exit 2; }
[ -f "$VPS" ] || { echo "no viewpoints file: $VPS"; exit 2; }
if [ -z "$MODE" ]; then case "$MAP" in CTF-*) MODE=CTF;; FR-*) MODE=FlagRun;; TDM-*) MODE=TDM;; *) MODE=DM;; esac; fi
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"; MD="$OUT/$RUN/$MAP"; rm -rf "$MD"; mkdir -p "$MD/saved" "$MD/esaved" "$MD/home" "$MD/paks"
FPS=30; WARM=${UT4VIEW_WARM:-700}; STEP=$((SETTLE+25))

# viewpoint -> timed console commands (BugItGo teleports the spectator camera; shot after SETTLE frames)
CMDS=$(python3 -I - "$VPS" "$WARM" "$STEP" "$SETTLE" "$RES" <<'PY'
import json, sys
vps = json.load(open(sys.argv[1])); vps = vps.get("viewpoints", vps) if isinstance(vps, dict) else vps
warm, step, settle, res = int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
cmds = ["30:ke * StartMatch",  "%d:God" % (warm - 95), "35:ke * SetWeaponHand HAND_Hidden", "300:ke * SetWeaponHand HAND_Hidden", "%d:ke * SetWeaponHand HAND_Hidden" % (warm - 130),
        "%d:set CharacterMovementComponent GravityScale 0" % (warm - 110), "%d:SwitchWeapon 3" % (warm - 100), "%d:ke * SetWeaponHand HAND_Hidden" % (warm - 90), "%d:ShowFlag.SkeletalMeshes 0" % (warm - 30), "%d:ShowHUD" % (warm - 20)]
for i, v in enumerate(vps):
    f = warm + i * step
    x, y, z = v["loc"]; p, yw, r = v.get("rot", [0, 0, 0])
    cmds.append("%d:BugItGo %g %g %g %g %g %g" % (f, x, y, z, p, yw, r))
    cmds.append("%d:BugIt" % (f + settle - 2))   # logs the camera pose actually reached ("BugItGo x y z p y r")
    cmds.append("%d:HighResShot %s" % (f + settle, res))
import os
if os.environ.get("UT4VIEW_EXTRA_CMDS"): cmds.append(os.environ["UT4VIEW_EXTRA_CMDS"].strip(","))
print(",".join(cmds), end="")
last = warm + (len(vps) - 1) * step + settle
print("\n%d\n%d" % (len(vps), last + 40))
PY
)
NVP=$(echo "$CMDS" | sed -n 2p); FRAMES=$(echo "$CMDS" | sed -n 3p); CMDS=$(echo "$CMDS" | sed -n 1p)
[ "${NVP:-0}" -ge 1 ] || { echo "no viewpoints"; exit 2; }

# pak dir = client paks + extra paks (hardlinks, copy as fallback; nothing in the client dir is modified)
for f in "$CLIENT"/UnrealTournament/Content/Paks/*; do ln -f "$f" "$MD/paks/" 2>/dev/null || cp "$f" "$MD/paks/"; done
for p in "${PAKS[@]:-}"; do [ -z "$p" ] && continue
  if [ -d "$p" ]; then for f in "$p"/*.pak; do ln -f "$f" "$MD/paks/" 2>/dev/null || cp "$f" "$MD/paks/"; done
  else ln -f "$p" "$MD/paks/" 2>/dev/null || cp "$p" "$MD/paks/"; fi; done
chmod -R a+rwX "$MD"

MNT=(); for d in "$CLIENT"/Engine/*; do b=$(basename "$d"); [ "$b" = Saved ] || MNT+=(-v "$d:/client/Engine/$b:ro"); done
for d in "$CLIENT"/UnrealTournament/*; do b=$(basename "$d"); [ "$b" = Saved ] || [ "$b" = Content ] || MNT+=(-v "$d:/client/UnrealTournament/$b:ro"); done
for d in "$CLIENT"/UnrealTournament/Content/*; do b=$(basename "$d"); [ "$b" = Paks ] || MNT+=(-v "$d:/client/UnrealTournament/Content/$b:ro"); done
MNT+=(-v "$MD/paks:/client/UnrealTournament/Content/Paks:ro")
ARGS=("${MAP}?Game=${MODE}?BotFill=0?ForceNoBots=1?ForceRespawn=1" -windowed -ResX=1280 -ResY=720 -nosound -unattended -NOSPLASH -log
      -nocrashreports -NoCrashReportClient -RenderOffscreen -benchmark -fps=$FPS -benchmarkseconds=$((FRAMES/FPS+2))
      -csvCaptureFrames=$FRAMES "-csvExecCmds=$CMDS" -ExecCmds="r.HighResScreenshotDelay 8")
echo "[ut4view] $MAP mode=$MODE viewpoints=$NVP res=$RES frames=$FRAMES"
START=$(date +%s)
docker rm -f "ut4view-$RUN-$MAP" >/dev/null 2>&1
timeout -k 15 "$WALL" docker run --rm --network none --name "ut4view-$RUN-$MAP" \
  --device /dev/dri --group-add "$(getent group render | cut -d: -f3)" --group-add "$(getent group video | cut -d: -f3)" \
  -u "$(id -u):$(id -g)" -e HOME=/home/ut -v "$MD/home:/home/ut" "${MNT[@]}" \
  -v "$MD/esaved:/client/Engine/Saved" -v "$MD/saved:/client/UnrealTournament/Saved" -w /client \
  "$IMAGE" ./UnrealTournament/Binaries/Linux/UnrealTournament UnrealTournament "${ARGS[@]}" >"$MD/stdout.log" 2>&1
RC=$?
docker rm -f "ut4view-$RUN-$MAP" >/dev/null 2>&1
echo "[ut4view] client rc=$RC wall=$(( $(date +%s)-START ))s"
python3 -I "$HERE/view_report.py" --map "$MAP" --dir "$MD" --viewpoints "$VPS" ${PREVIEW:+--preview "$PREVIEW"} --rc "$RC" --res "$RES"
RC2=$?
echo "[ut4view] report: $MD/report.html"
exit $RC2
