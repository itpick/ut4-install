FROM ubuntu:22.04

# Headless UE5.8 dedicated server needs only a couple of runtime libs; the engine
# ships the rest under Engine/Binaries/ThirdParty. ca-certificates lets it reach
# an https master if ever pointed at one.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libatomic1 tzdata \
    && rm -rf /var/lib/apt/lists/*

# --chown at copy time so we do not duplicate the 1.4G tree in a second layer.
COPY --chown=1000:1000 extracted/ /server/
COPY --chown=1000:1000 entrypoint.sh /entrypoint.sh

RUN chmod +x /entrypoint.sh /server/UnrealTournament/Binaries/Linux/UnrealTournamentServer

ENV HOME=/server
USER 1000
WORKDIR /server
ENTRYPOINT ["/entrypoint.sh"]
