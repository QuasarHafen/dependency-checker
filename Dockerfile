FROM debian:bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends curl jq unzip ca-certificates \
 && rm -rf /var/lib/apt/lists/*

COPY dependency-checker.sh /usr/local/bin/dependency-checker.sh
RUN chmod +x /usr/local/bin/dependency-checker.sh

ENV MC_VERSION=26.3 \
    JAVA_VERSION=25 \
    LOADER=fabric \
    SIDE=server \
    CHECK_OPTIONAL=false \
    LOOKUP=true \
    UPDATE_SCOPE=deps \
    MODE=check \
    ALLOW_BETA=false \
    ALLOW_DOWNGRADE=false \
    BACKUP_DIR=/backup \
    FORCE=false

ENTRYPOINT ["/usr/local/bin/dependency-checker.sh"]
