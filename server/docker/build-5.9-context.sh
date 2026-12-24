#!/usr/bin/env bash
# Assemble server/docker/extracted/ from a UE 5.9 server stage and build the image locally (no push).
#   build-5.9-context.sh <StagedBuilds/LinuxServer dir> [tag]     default tag: ghcr.io/ut4-hub/ut4-install:server-5.9-dev
# The stage comes from:  cook-59-full.sh server   (scripts/release59, on the Linux build host)
set -euo pipefail
STAGE="${1:?staged LinuxServer dir}"; TAG="${2:-ghcr.io/ut4-hub/ut4-install:server-5.9-dev}"
HERE="$(cd "$(dirname "$0")" && pwd)"
[ -x "$STAGE/UnrealTournament/Binaries/Linux/UnrealTournamentServer" ] || { echo "no server binary in $STAGE"; exit 1; }
ls "$STAGE"/UnrealTournament/Content/Paks/*.pak >/dev/null 2>&1 || { echo "no cooked pak in $STAGE (server cook missing)"; exit 1; }
rm -rf "$HERE/extracted"; mkdir -p "$HERE/extracted"
# debug symbols/manifests are not needed to run; everything else is copied as staged
rsync -a --exclude='*.debug' --exclude='*.sym' --exclude='Manifest_*' --exclude='*.pdb' "$STAGE"/ "$HERE/extracted/"
docker build --platform linux/amd64 -t "$TAG" "$HERE"
docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' | grep -F "$TAG"
