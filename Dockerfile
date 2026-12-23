# syntax=docker/dockerfile:1
#
# opencode-forge — generic opencode v2 development-service image.
#
# Contents:
#   - debian:bookworm-slim base (glibc; required for mise-managed runtimes)
#   - base dev tools: git, curl, jq, ripgrep, build-essential, openssh-client
#   - gh CLI (official apt repo; version floats, keyring pinned) for GitHub ops
#   - runtime deps: tzdata (TZ support), libicu72 (dotnet globalization)
#   - mise (pinned via ARG) for toolchain management
#   - opencode v2: floating 2.x — newest stable 2.x resolved from npm at
#     build time; upgrade = rebuild + redeploy
#
# Everything host-specific is injected at runtime via env/mounts (see
# entrypoint.sh): OPENCODE_PASSWORD, MISE_CONFIG_FILE, MISE_DATA_DIR.
# No user paths are baked in.

FROM debian:bookworm-slim

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        jq \
        ripgrep \
        build-essential \
        openssh-client \
        tzdata \
        libicu72 \
        xz-utils \
        unzip \
        file \
        procps \
    && rm -rf /var/lib/apt/lists/*

# --- gh CLI (official apt repo, pinned keyring) --------------------------------
# The gh version floats with the `stable` repo (like opencode below); only the
# signing keyring is pinned — bump GH_KEYRING_SHA256 if GitHub rotates keys
# (the build then fails loudly until bumped, which is the point). The apt repo
# and keyring are removed after install: upgrades here are rebuilds, so they
# serve no purpose at runtime.
ARG GH_KEYRING_SHA256=6084d5d7bd8e288441e0e94fc6275570895da18e6751f70f057485dc2d1a811b
RUN set -eu; \
    mkdir -p -m 755 /etc/apt/keyrings /etc/apt/sources.list.d; \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /etc/apt/keyrings/githubcli-archive-keyring.gpg; \
    echo "${GH_KEYRING_SHA256}  /etc/apt/keyrings/githubcli-archive-keyring.gpg" | sha256sum -c -; \
    chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg; \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends gh; \
    rm -rf /var/lib/apt/lists/* /etc/apt/sources.list.d/github-cli.list /etc/apt/keyrings/githubcli-archive-keyring.gpg; \
    gh --version

# Workspaces are bind-mounted from the host; without this, git refuses every
# repo owned by a different uid ("dubious ownership").
RUN git config --system --add safe.directory '*'

ENV LANG=C.UTF-8

# --- mise (pinned) -----------------------------------------------------------
# Installer honors MISE_VERSION; 2026.12.15 carries an embedded checksum.
ARG MISE_VERSION=2026.12.15
ENV MISE_INSTALL_PATH=/usr/local/bin/mise
RUN curl -fsSL https://mise.run | MISE_VERSION="${MISE_VERSION}" sh \
    && mise --version

# --- opencode (floating 2.x) ---------------------------------------------------
# Newest stable 2.x from the npm registry at build time. Prereleases (beta/dev)
# are excluded; a future 3.x line is NOT picked up automatically — bump the
# selector here deliberately if/when that changes.
RUN set -eu; \
    version="$(curl -fsSL 'https://registry.npmjs.org/@opencode%2fcli-linux-x64' \
        | jq -r '[.versions | keys[] | select(test("^2\\.[0-9]+\\.[0-9]+$"))] \
                 | max_by(split(".") | map(tonumber))')"; \
    if [ -z "$version" ] || [ "$version" = "null" ]; then \
        echo "opencode-forge: could not resolve a 2.x version from npm" >&2; \
        exit 1; \
    fi; \
    echo "opencode-forge: installing opencode ${version}"; \
    curl -fsSL "https://registry.npmjs.org/@opencode%2fcli-linux-x64/-/cli-linux-x64-${version}.tgz" \
        -o /tmp/opencode.tgz; \
    tar -xzf /tmp/opencode.tgz -C /tmp package/bin/opencode; \
    install -m 0755 /tmp/package/bin/opencode /usr/local/bin/opencode; \
    rm -rf /tmp/opencode.tgz /tmp/package; \
    opencode --version

# --- runtime environment -------------------------------------------------------
# MISE_DATA_DIR default is ephemeral (container layer); real deployments should
# mount over /mise/data. Shims must be on PATH or installed toolchains are
# invisible to the agent's shells.
ENV MISE_DATA_DIR=/mise/data \
    PATH=/mise/data/shims:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    DOTNET_CLI_TELEMETRY_OPTOUT=1

# Fallback toolchain config used only when no mise.toml is mounted; also the
# default MISE_CONFIG_FILE target so mounts land directly on the default.
COPY mise.toml /mise/mise.toml
# Login shells get JAVA_HOME/DOTNET_ROOT from here (docker exec sh -c and
# agent subprocesses don't read profile.d; they inherit from the server).
COPY opencode-forge.sh /etc/profile.d/opencode-forge.sh
COPY entrypoint.sh /entrypoint.sh
# Fresh pairing-link helper (the `opencode pair` CLI can't discover a remote
# `serve`; this creates the code via the authenticated API instead).
COPY opencode-pair-link.sh /usr/local/bin/opencode-pair-link
RUN chmod 0755 /entrypoint.sh /usr/local/bin/opencode-pair-link

RUN mkdir -p /workspace
WORKDIR /workspace

EXPOSE 4096

# /global/health and friends are SPA catch-all routes (200 + HTML for any
# path) — they only prove the HTTP server is up. /api/info is a real API
# route; basic-auth'd with the runtime password so it also proves auth works.
# A 600s start period covers a cold `mise install` on a fresh volume.
HEALTHCHECK --interval=30s --timeout=5s --start-period=600s --retries=3 \
    CMD curl -fsS -u "opencode:${OPENCODE_PASSWORD}" http://127.0.0.1:4096/api/info || exit 1

ENTRYPOINT ["/entrypoint.sh"]
CMD ["serve", "--hostname", "0.0.0.0", "--port", "4096"]