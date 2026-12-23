# UT4 UE5.8 dedicated server image (build context)

Build context for the headless Linux dedicated-server container.

- `Dockerfile` - ubuntu:22.04 plus `libatomic1`; copies `extracted/` to `/server/` and runs as uid 1000.
- `entrypoint.sh` - writes the `OnlineSubsystemMcp` / `OnlineSubsystemUT` overrides into `Saved/Config/LinuxServer/Engine.ini`, then execs `UnrealTournamentServer`. Tunables (env): `MASTER_HOST`, `MASTER_PROTO`, `SERVER_ADDRESS`, `PORT`, `BEACON_PORT`, `MAP`, `GAME_MODE`, `BOT_FILL`.

The `Dockerfile` expects an `extracted/` directory beside it holding the packaged Linux server build (about 1.4 GB, with cooked content and paks). That directory is not committed here; produce it from the UE5.8 Linux server package.

Build (cluster nodes are linux/amd64):

    docker build --platform linux/amd64 -t ut4-server server/docker

Note: the default `SERVER_ADDRESS` in `entrypoint.sh` is the public ingress IP used by the dev deployment; override it for other setups.
