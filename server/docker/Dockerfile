FROM ubuntu:22.04

# Headless UE dedicated server (5.8 and 5.9 share this file; the engine version is a build arg and
# only labels the image). It needs only a couple of runtime libs; the engine ships the rest under
# Engine/Binaries/ThirdParty. ca-certificates lets it reach an https master if ever pointed at one.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libatomic1 tzdata \
    && rm -rf /var/lib/apt/lists/*

ARG UT_ENGINE=5.9
ARG UT_NETVERSION=59000000
LABEL org.opencontainers.image.title="UT4 dedicated server / hub" \
      org.opencontainers.image.source="https://github.com/ut4-hub/ut4-install" \
      haus.ut4.engine="${UT_ENGINE}" haus.ut4.network-version="${UT_NETVERSION}"

# --chown at copy time so we do not duplicate the multi-GB tree in a second layer.
COPY --chown=1000:1000 extracted/ /server/
COPY --chown=1000:1000 entrypoint.sh /entrypoint.sh

RUN chmod +x /entrypoint.sh /server/UnrealTournament/Binaries/Linux/UnrealTournamentServer

ENV HOME=/server
USER 1000
WORKDIR /server
ENTRYPOINT ["/entrypoint.sh"]
