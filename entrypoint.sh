#!/bin/sh
# opencode-forge entrypoint:
#   0. optional uid drop (fleet PUID/PGID convention): when PUID/PGID are set
#      and we start as root, fix ownership of the opencode-owned dirs and
#      re-exec as that uid, so mise install / server / agent shells all run
#      as the service user. Needs CAP_SETUID/SETGID/CHOWN (cap_add in compose).
#   1. fail closed on missing OPENCODE_PASSWORD (serve mode only)
#   2. resolve the mise config: mounted MISE_CONFIG_FILE wins, baked-in
#      default is the fallback so a plain `docker run` never crash-loops
#   3. run `mise install` so toolchains are ready before the agent starts
#      (no-op when already installed; fails loudly on network/integrity
#      problems so `restart: always` retries instead of running degraded)
#   4. exec the command as PID 1 child
set -eu

# --- 0. uid drop (PUID/PGID) ----------------------------------------------------
# FORGE_DROP_PRIV marks the second pass so the re-exec doesn't loop. Only the
# opencode-owned paths are chowned: home, mise data, and the /workspace top
# dir — never recursed into the mounted workspaces. When PUID/PGID are unset
# (plain `docker run`) everything below runs as before, as root.
if [ "${FORGE_DROP_PRIV:-}" != "1" ] && [ "$(id -u)" = "0" ] \
   && [ -n "${PUID:-}" ] && [ -n "${PGID:-}" ]; then
    mkdir -p /home/opencode "${MISE_DATA_DIR:-/mise/data}"
    # Tolerant chown: root (no DAC_OVERRIDE) cannot traverse directories the
    # app created as PUID with owner-only perms (e.g. plugin state under
    # ~/.local/state) — but those are already owned by PUID, so skipping them
    # is a no-op. Everything root CAN reach is root-owned leftovers needing
    # the fix. Without the tolerance, set -eu aborts the whole entrypoint and
    # the container crash-loops on every restart after the first plugin run.
    chown -R "${PUID}:${PGID}" /home/opencode "${MISE_DATA_DIR:-/mise/data}" 2>/dev/null \
        || echo "opencode-forge: some paths already owned by ${PUID}:${PGID} (skipped)" >&2
    chown "${PUID}:${PGID}" /workspace
    # setpriv drops by number only, leaving no passwd entry — and ssh refuses
    # to run for a uid that isn't in /etc/passwd ("No user exists for uid N").
    # Create the entries if PUID/PGID aren't already mapped.
    getent group "$PGID" >/dev/null 2>&1 || echo "opencode:x:${PGID}:opencode" >> /etc/group
    getent passwd "$PUID" >/dev/null 2>&1 || \
        echo "opencode:x:${PUID}:${PGID}:OpenCode service user:/home/opencode:/bin/sh" >> /etc/passwd
    export HOME=/home/opencode
    export FORGE_DROP_PRIV=1
    echo "opencode-forge: dropping privileges to uid=${PUID} gid=${PGID}"
    exec setpriv --reuid "$PUID" --regid "$PGID" --clear-groups /entrypoint.sh "$@"
fi

# --- 1. password gate ---------------------------------------------------------
# Only enforced for `serve`: debugging commands (docker run --entrypoint bash,
# opencode --version, ...) must not require a password.
if [ "${1:-}" = "serve" ]; then
    if [ -z "${OPENCODE_PASSWORD:-}" ]; then
        echo "opencode-forge: OPENCODE_PASSWORD is not set; refusing to start" >&2
        exit 1
    fi
fi

# --- 2. mise config resolution --------------------------------------------------
# Effective config: MISE_CONFIG_FILE if set, baked-in fallback otherwise (so a
# plain `docker run` never crash-loops). Copy it to the standard user config
# location: the [tools] section there IS mise's global default and what shims
# resolve against. MISE_CONFIG_FILE alone isn't visible to `docker exec`
# shells, so copying makes tool resolution identical for server shells, the
# TUI, and exec shells alike.
config="${MISE_CONFIG_FILE:-/mise/mise.toml}"
if [ -f "$config" ]; then
    mkdir -p "${HOME:-/root}/.config/mise"
    cp -f "$config" "${HOME:-/root}/.config/mise/config.toml"
fi

# Keep the baked-in PATH (/mise/data/shims) working when MISE_DATA_DIR is
# overridden at runtime: point the default location at the real data dir so
# `docker exec` shells (and the TUI) find installed tools too.
if [ -n "${MISE_DATA_DIR:-}" ] && [ "$MISE_DATA_DIR" != "/mise/data" ] && [ ! -e /mise/data ]; then
    ln -s "$MISE_DATA_DIR" /mise/data
fi

# Keep mise shims on PATH even when MISE_DATA_DIR is overridden at runtime.
shims="${MISE_DATA_DIR:-/mise/data}/shims"
case ":${PATH}:" in
    *":${shims}:"*) ;;
    *) PATH="${shims}:${PATH}"; export PATH ;;
esac

# --- 3. toolchain install --------------------------------------------------------
if [ -f "${HOME:-/root}/.config/mise/config.toml" ]; then
    echo "opencode-forge: running mise install (config: $config)"
    # Downstream processes (server, agent shells, exec shells) resolve tools
    # from the user config copied above; drop MISE_CONFIG_FILE so a stale
    # override can't mask later `mise use -g` edits.
    unset MISE_CONFIG_FILE
    mise install
else
    echo "opencode-forge: WARNING: no mise config found ($config); skipping mise install" >&2
fi

# --- 4. tool env best-effort ------------------------------------------------------
# Gradle/dotnet resolve runtimes more reliably through explicit roots than
# through shims alone. Skipped silently when the tool isn't installed.
if command -v mise >/dev/null 2>&1; then
    java_home="$(mise where java 2>/dev/null || true)"
    if [ -n "$java_home" ]; then
        JAVA_HOME="$java_home"
        export JAVA_HOME
    fi
    dotnet_root="$(mise where dotnet 2>/dev/null || true)"
    if [ -n "$dotnet_root" ]; then
        DOTNET_ROOT="$dotnet_root"
        export DOTNET_ROOT
    fi
fi

exec opencode "$@"