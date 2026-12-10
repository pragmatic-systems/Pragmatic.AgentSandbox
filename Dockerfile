# -----------------------------------------------------------
# Pi Coding Agent — sandboxed harness
# -----------------------------------------------------------
# .NET SDK 10.0 base + .NET 8.0 & 9.0 + Node.js 22 + Python 3 (pip) + Ruby (ruby-full + bundler + build tools) + Pi + gitagent
#
#   INSTALL_DOCKER=false (default)  Locked-down: no Docker CLI, no extra capabilities
#                                   docker build -t agent-sandbox-host .
#
#   INSTALL_DOCKER=true             Docker mode: Docker CLI + compose plugin + docker group
#                                   (host socket is mounted by the launcher scripts)
#                                   docker build --build-arg INSTALL_DOCKER=true -t agent-sandbox-host-dind .
# -----------------------------------------------------------

# Always use latest alpine and tooling on build. Rebuilds driven by --rebuild flag in script.
FROM mcr.microsoft.com/dotnet/sdk:10.0-alpine

ARG INSTALL_DOCKER=false

# Install system packages (Docker CLI + compose plugin only in Docker mode)
# docker-cli-compose provides `docker compose` (the docker metapackage lacks it)
RUN apk add --no-cache nodejs npm bash curl grep findutils python3 py3-pip ruby-full build-base && \
    if [ "$INSTALL_DOCKER" = "true" ]; then apk add --no-cache docker docker-cli-compose; fi

# gitagent (open-gitagent/gitagent): pinned static musl binary (amd64), hash-pinned.
# Bumping the version means updating BOTH args (hash from the release's SHA256SUMS).
ARG GITAGENT_VERSION=v3.0.0
ARG GITAGENT_SHA256=ac72db628faf0927ab3b9968bc859e75413f758ba793252e38b3dbffa3b0f045
RUN set -eux; cd /tmp; \
    curl -fsSL -O "https://github.com/open-gitagent/gitagent/releases/download/$GITAGENT_VERSION/gitagent-x86_64-unknown-linux-musl.tar.gz"; \
    echo "$GITAGENT_SHA256  gitagent-x86_64-unknown-linux-musl.tar.gz" | sha256sum -c -; \
    tar xzf gitagent-x86_64-unknown-linux-musl.tar.gz; \
    install -m 755 gitagent /usr/local/bin/gitagent; \
    rm -f gitagent gitagent-x86_64-unknown-linux-musl.tar.gz; \
    gitagent --version

# Install Bundler
RUN gem install bundler --no-document

# Install .NET 8.0 SDK
RUN curl -fsSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh && \
    bash /tmp/dotnet-install.sh --channel 8.0 --install-dir /usr/share/dotnet && \
    rm /tmp/dotnet-install.sh

# Install .NET 9.0 SDK
RUN curl -fsSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh && \
    bash /tmp/dotnet-install.sh --channel 9.0 --install-dir /usr/share/dotnet && \
    rm /tmp/dotnet-install.sh

# Install Pi
RUN npm install -g @earendil-works/pi-coding-agent@1.5.0

# --- Non-root user (docker group only in Docker mode) ---
RUN addgroup -S appgroup && adduser -S appuser -G appgroup && \
    if [ "$INSTALL_DOCKER" = "true" ]; then addgroup appuser docker; fi

# --- Directories ---
RUN mkdir -p /home/appuser/mount /home/appuser/.pi/agent/extensions /home/appuser/.npm /home/appuser/.nuget /opt/pi-agent /opt/ssl && \
    chown -R appuser:appgroup /home/appuser

# --- Pi config (baked in to /opt, seeded at runtime by entrypoint) ---
# Stored outside .pi/agent so the pi_agent volume mount doesn't shadow them
COPY AGENTS.md /opt/pi-agent/AGENTS.md
COPY models.json /opt/pi-agent/models.json
COPY mcp.json /opt/pi-agent/mcp.json
COPY settings.json /opt/pi-agent/settings.json
COPY docker-mode-indicator.ts /opt/pi-agent/docker-mode-indicator.ts
COPY scripts/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

USER appuser
WORKDIR /home/appuser/mount

ENV HOME=/home/appuser
ENV NODE_ENV=development

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
