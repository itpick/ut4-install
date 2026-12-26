#!/usr/bin/env bash
# UT4 UE5.8 / UE5.9 dedicated server launcher. Writes the OnlineSubsystemUT / MCP config
# the shim reads (so it registers with our master and advertises the public
# playit ingress address), then execs the headless server.
set -euo pipefail

GAME_ROOT=/server
CFG_DIR="$GAME_ROOT/UnrealTournament/Saved/Config/LinuxServer"
mkdir -p "$CFG_DIR"

# --- tunables (overridable via the k8s manifest env) ---
MASTER_HOST="${MASTER_HOST:-ut4-api.ut4-dev.svc.cluster.local}"   # in-cluster master API (serves /account + /ut)
MASTER_PROTO="${MASTER_PROTO:-http}"
SERVER_ADDRESS="${SERVER_ADDRESS:-69.9.179.19}"                   # public playit ingress IP advertised to the master
PORT="${PORT:-1249}"                                             # game (UDP)
BEACON_PORT="${BEACON_PORT:-1251}"                               # query beacon (UDP)
MAP="${MAP:-DM-Chill}"
GAME_MODE="${GAME_MODE:-/Script/UnrealTournament.UTDMGameMode}"
BOT_FILL="${BOT_FILL:-2}"
# Network driver of the game connection: the one that decides who hears whom in voice chat.
# Passed on the command line so it does not depend on the config inside the cooked paks.
# A hub hands the same value on to the match servers it starts. Set to empty to use the engine's own choice.
NET_DRIVER="${NET_DRIVER-/Script/UnrealTournament.UTIpNetDriver}"

# Saved/Config user layer overrides the cooked defaults. GetServiceBaseUrl reads
# [OnlineSubsystemMcp.*ServiceMcp] Domain/Protocol from Engine.ini; the shim reads
# [OnlineSubsystemUT] ServerAddressOverride and sends it as X-Forwarded-For on the
# master registration POST. Beacon ListenPort feeds the published query port.
cat > "$CFG_DIR/Engine.ini" <<EOF
[OnlineSubsystemMcp.AccountServiceMcp]
Domain=$MASTER_HOST
Protocol=$MASTER_PROTO

[OnlineSubsystemMcp.GameServiceMcp]
Domain=$MASTER_HOST
Protocol=$MASTER_PROTO

[OnlineSubsystemUT]
ServerAddressOverride=$SERVER_ADDRESS

[/Script/OnlineSubsystemUtils.OnlineBeaconHost]
ListenPort=$BEACON_PORT
EOF

echo "[entrypoint] wrote $CFG_DIR/Engine.ini:"
sed 's/^/[entrypoint]   /' "$CFG_DIR/Engine.ini"
echo "[entrypoint] launch MAP=$MAP MODE=$GAME_MODE PORT=$PORT BEACON=$BEACON_PORT MASTER=$MASTER_PROTO://$MASTER_HOST ADVERTISE=$SERVER_ADDRESS"

cd "$GAME_ROOT"
exec ./UnrealTournament/Binaries/Linux/UnrealTournamentServer UnrealTournament \
  "${MAP}?Game=${GAME_MODE}?BotFill=${BOT_FILL}" \
  -port="$PORT" \
  "-ini:Engine:[OnlineSubsystemMcp.AccountServiceMcp]:Domain=$MASTER_HOST" \
  "-ini:Engine:[OnlineSubsystemMcp.GameServiceMcp]:Domain=$MASTER_HOST" \
  "-ini:Engine:[OnlineSubsystemUT]:ServerAddressOverride=$SERVER_ADDRESS" \
  ${NET_DRIVER:+-NetDriverOverrides=$NET_DRIVER} \
  -log -stdout -NoLogTimes -unattended -nosound
