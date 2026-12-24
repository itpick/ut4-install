#!/usr/bin/env bash
# ut4join-wrap.sh - game-launch hook for a networked join test of an INSTALLED Linux client (docker + Mesa
# Vulkan, same image as ut4test.sh, but with network). ut4-play runs it instead of the game:
#
#   UT4_JOIN_CLIENT=/path/to/install/Linux UT4_JOIN_OUT=/path/out UT4_PLAY_GAME_CMD=$PWD/tests/client/ut4join-wrap.sh \
#     docs/ut4-play --auth exchange --dir <install dir> -- 69.9.179.19:1245
#
# ut4-play passes the login args (-AUTH_LOGIN/-AUTH_PASSWORD/-AUTH_TYPE, -ini: master override) and the args after
# "--" (the server address). The address is moved to the front (UE URL), screenshots are taken at fixed frames, and
# the run ends after UT4_JOIN_WALL seconds. Logs, screenshots and the saved config land in UT4_JOIN_OUT.
set -uo pipefail
CLIENT="${UT4_JOIN_CLIENT:?set UT4_JOIN_CLIENT to the installed client dir (has Engine/ and UnrealTournament/)}"
OUT="${UT4_JOIN_OUT:?set UT4_JOIN_OUT}"; WALL="${UT4_JOIN_WALL:-420}"; IMAGE="${UT4_JOIN_IMAGE:-${UT4TEST_IMAGE:-ut4-mapport-editor:mesa24}}"
NAME="ut4join-$$"
URLARG=(); OTHER=()
for a in "$@"; do case "$a" in -*) OTHER+=("$a") ;; *) URLARG+=("$a") ;; esac; done
mkdir -p "$OUT/saved" "$OUT/esaved" "$OUT/home"; chmod -R a+rwX "$OUT"
MNT=(); for d in "$CLIENT"/Engine/*; do b=$(basename "$d"); [ "$b" = Saved ] || MNT+=(-v "$d:/client/Engine/$b:ro"); done
for d in "$CLIENT"/UnrealTournament/*; do b=$(basename "$d"); [ "$b" = Saved ] || MNT+=(-v "$d:/client/UnrealTournament/$b:ro"); done
CMDS="900:HighResShot 1280x720,1800:HighResShot 1280x720,2700:HighResShot 1280x720,3600:HighResShot 1280x720"
ARGS=(${URLARG[@]+"${URLARG[@]}"} -windowed -ResX=1280 -ResY=720 -nosound -unattended -NOSPLASH -log -nocrashreports -NoCrashReportClient
      -RenderOffscreen -csvCaptureFrames=4000 "-csvExecCmds=$CMDS" ${OTHER[@]+"${OTHER[@]}"})
# the container needs real network (join), unlike ut4test.sh; the crash reporter stays disabled
timeout -k 15 "$WALL" docker run --rm --name "$NAME" \
  --device /dev/dri --group-add "$(getent group render | cut -d: -f3)" --group-add "$(getent group video | cut -d: -f3)" \
  -u "$(id -u):$(id -g)" -e HOME=/home/ut -v "$OUT/home:/home/ut" "${MNT[@]}" \
  -v "$OUT/esaved:/client/Engine/Saved" -v "$OUT/saved:/client/UnrealTournament/Saved" -w /client \
  "$IMAGE" ./UnrealTournament/Binaries/Linux/UnrealTournament UnrealTournament "${ARGS[@]}" > "$OUT/stdout.log" 2>&1
rc=$?; docker rm -f "$NAME" >/dev/null 2>&1; echo "ut4join-wrap: client exited rc=$rc (log: $OUT/stdout.log)"
