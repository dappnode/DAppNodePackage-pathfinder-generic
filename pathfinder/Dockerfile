# syntax=docker/dockerfile:1
ARG UPSTREAM_VERSION
FROM eqlabs/pathfinder:${UPSTREAM_VERSION}

# Stay as root for everything
USER root

# Install rclone and zstd, and jq for the healthcheck
RUN apt-get update && apt-get install -y curl zstd unzip jq && \
    curl https://rclone.org/install.sh | bash && \
    apt-get clean && rm -rf /var/lib/apt/lists/*

# Healthcheck: prints the node status report (helpers from dappnode/staker-package-scripts)
ADD --chmod=644 https://github.com/dappnode/staker-package-scripts/releases/download/v0.1.3/node_status_tools.sh /etc/profile.d/node_status_tools.sh
COPY --chmod=755 node-status.sh /usr/local/bin/node-status

COPY --chmod=755 entrypoint.sh /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
