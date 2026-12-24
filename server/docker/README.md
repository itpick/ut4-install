# UT4 dedicated server image (build context)

Build context for the headless Linux dedicated-server / hub container. One image runs both roles:
a match server (default entrypoint) or the lobby hub (override the command, see
`docs/deploy-server-stack.md`).

- `Dockerfile` - ubuntu:22.04 plus `libatomic1`; copies `extracted/` to `/server/` and runs as uid 1000.
  Build args `UT_ENGINE` / `UT_NETVERSION` only label the image (default 5.9 / 59000000).
- `entrypoint.sh` - writes the `OnlineSubsystemMcp` / `OnlineSubsystemUT` overrides into `Saved/Config/LinuxServer/Engine.ini`, then execs `UnrealTournamentServer`. Tunables (env): `MASTER_HOST`, `MASTER_PROTO`, `SERVER_ADDRESS`, `PORT`, `BEACON_PORT`, `MAP`, `GAME_MODE`, `BOT_FILL`.
- `build-5.9-context.sh` - fills `extracted/` from a UE 5.9 server stage and builds the image locally.

## Versions: 5.8 and 5.9 do not mix

| Image tag | Engine | Network version | Plays with |
|---|---|---|---|
| `server-linux-5.8` / `server-5.8-hubfix` | UE 5.8 | 55116800 | 5.8 clients only |
| `server-5.9` (`server-5.9-dev` while testing) | UE 5.9 | 59000000 | 5.9 clients only |

A 5.9 client cannot join a 5.8 server and vice versa; run one server of each if you want to host both
(different ports; see the 5.9 hub manifests linked from `docs/deploy-server-stack.md`).

## Build the 5.9 image

The `Dockerfile` expects an `extracted/` directory beside it holding the packaged Linux server build
(`StagedBuilds/LinuxServer`: the `UnrealTournamentServer` binary, engine runtime files and the cooked
content for **every** stock map, so a hub can spawn any of them). It is not committed. Produce it on the
Linux build host:

    scripts/release59/cook-59-full.sh server        # cook + stage + pak all maps for LinuxServer
    server/docker/build-5.9-context.sh <StagedBuilds/LinuxServer> [tag]

or by hand (cluster nodes are linux/amd64):

    docker build --platform linux/amd64 -t ut4-server server/docker

Smoke test (no master needed to boot; point `MASTER_HOST` at yours to register):

    docker run --rm -e MASTER_HOST=ut4-api.example -e SERVER_ADDRESS=<your public IP> -p 7777:7777/udp -e PORT=7777 \
      ghcr.io/ut4-hub/ut4-install:server-5.9-dev

The default `SERVER_ADDRESS` in `entrypoint.sh` is the public ingress IP used by the dev deployment; override it for other setups.
