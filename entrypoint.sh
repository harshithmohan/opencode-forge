#!/bin/sh
# opencode-forge entrypoint:
#   0. point /mise/data at an overridden MISE_DATA_DIR (before the uid drop,
#      while /mise is still writable)
#   0c. DNS_SEARCH (default localdomain): append a search line to
#       /etc/resolv.conf (before the uid drop, while it is still writable)
#   1. optional uid drop (fleet PUID/PGID convention): when PUID/PGID are set
#      and we start as root, fix ownership of the opencode-owned dirs and
#      re-exec as that uid, so mise install / server / agent shells all run
#      as the service user. Needs CAP_SETUID/SETGID/CHOWN (cap_add in compose).
#   2. fail closed on missing OPENCODE_PASSWORD (serve mode only)
#   3. resolve the mise config: mounted MISE_CONFIG_FILE wins, baked-in
#      default is the fallback so a plain `docker run` never crash-loops
#   4. run `mise install` so toolchains are ready before the agent starts
#      (no-op when already installed; fails loudly on network/integrity
#      problems so `restart: always` retries instead of running degraded)
#   5. exec the command as PID 1 child
set -eu

# --- 0. data-dir symlink (must run before the uid drop) ---------------------
# Keep the baked-in PATH (/mise/data/shims) working when MISE_DATA_DIR is
# overridden: point the default location at the real data dir so `docker exec`
# shells (and the TUI) find installed tools too. /mise is root-owned, so the
# dropped user cannot create the link — do it here while still root. `-e`
# follows links, so also check `-L` to catch a dangling link.
if [ -n "${MISE_DATA_DIR:-}" ] && [ "$MISE_DATA_DIR" != "/mise/data" ] \
   && [ ! -e /mise/data ] && [ ! -L /mise/data ]; then
    ln -s "$MISE_DATA_DIR" /mise/data \
        || echo "opencode-forge: could not create /mise/data symlink (continuing)" >&2
fi

# --- 0b. validate PUID/PGID ---------------------------------------------------
# Fail closed on partial or non-numeric values: otherwise setting only one of
# them silently skips the whole uid drop and runs the service as root.
if [ -n "${PUID:-}" ] || [ -n "${PGID:-}" ]; then
    if [ -z "${PUID:-}" ] || [ -z "${PGID:-}" ]; then
        echo "opencode-forge: PUID and PGID must both be set (PUID='${PUID:-}' PGID='${PGID:-}')" >&2
        exit 1
    fi
    case "$PUID" in
        *[!0-9]*) echo "opencode-forge: PUID must be numeric (got '$PUID')" >&2; exit 1 ;;
    esac
    case "$PGID" in
        *[!0-9]*) echo "opencode-forge: PGID must be numeric (got '$PGID')" >&2; exit 1 ;;
    esac
fi

# --- 0c. DNS search domain ------------------------------------------------------
# Docker generates /etc/resolv.conf from the host file. When the host uses
# systemd-resolved, its stub has `search .` (which Docker drops), so the
# container gets no search domain and short names like `atlantis` are never
# tried as `atlantis.localdomain`. Default the search domain to localdomain;
# DNS_SEARCH overrides it (space-separated) and an empty value disables it.
# The default leaves a real search/domain list supplied by Docker (e.g.
# compose dns_search) untouched. Must run before the uid drop (resolv.conf is
# root-owned); append in place because `sed -i`'s rename fails with EBUSY on
# the bind-mounted file.
if [ -f /etc/resolv.conf ]; then
    if [ "${DNS_SEARCH+x}" = "x" ]; then
        dns_search="$DNS_SEARCH"
        dns_search_explicit=1
    else
        dns_search=localdomain
        dns_search_explicit=0
    fi
    if [ -n "$dns_search" ]; then
        if [ "$dns_search_explicit" = "0" ] \
           && grep -Eq '^[[:space:]]*(search|domain)[[:space:]]+[^.[:space:]]' /etc/resolv.conf 2>/dev/null; then
            : # Docker already provided a real search list; respect it
        elif ! grep -Fqx "search $dns_search" /etc/resolv.conf 2>/dev/null; then
            if [ -w /etc/resolv.conf ]; then
                printf 'search %s\n' "$dns_search" >> /etc/resolv.conf \
                    || echo "opencode-forge: could not write DNS_SEARCH to /etc/resolv.conf" >&2
            else
                echo "opencode-forge: /etc/resolv.conf is not writable; cannot apply DNS_SEARCH" >&2
            fi
        fi
    fi
fi

# --- 1. uid drop (PUID/PGID) ----------------------------------------------------
# FORGE_DROP_PRIV marks the second pass so the re-exec doesn't loop. Only the
# opencode-owned paths are chowned: home, mise data, /tmp/opencode (created
# root-owned by `opencode --version` during the image build; tools such as
# screenshots need to write there), and the /workspace top dir — never
# recursed into the mounted workspaces. When PUID/PGID are unset (plain
# `docker run`) everything below runs as before, as root.
if [ "${FORGE_DROP_PRIV:-}" != "1" ] && [ "$(id -u)" = "0" ] \
   && [ -n "${PUID:-}" ] && [ -n "${PGID:-}" ]; then
    mkdir -p /home/opencode "${MISE_DATA_DIR:-/mise/data}" /tmp/opencode
    # Tolerant chown: root (no DAC_OVERRIDE) cannot traverse directories the
    # app created as PUID with owner-only perms (e.g. plugin state under
    # ~/.local/state) — but those are already owned by PUID, so skipping them
    # is a no-op. Everything root CAN reach is root-owned leftovers needing
    # the fix. Without the tolerance, set -eu aborts the whole entrypoint and
    # the container crash-loops on every restart after the first plugin run.
    chown -R "${PUID}:${PGID}" /home/opencode "${MISE_DATA_DIR:-/mise/data}" 2>/dev/null \
        || echo "opencode-forge: some paths already owned by ${PUID}:${PGID} (skipped)" >&2
    chown "${PUID}:${PGID}" /workspace 2>/dev/null \
        || echo "opencode-forge: could not chown /workspace (continuing)" >&2
    chown "${PUID}:${PGID}" /tmp/opencode 2>/dev/null \
        || echo "opencode-forge: could not chown /tmp/opencode (continuing)" >&2
    # setpriv drops by number only, leaving no passwd entry — and ssh refuses
    # to run for a uid that isn't in /etc/passwd ("No user exists for uid N").
    # Create the entries if PUID/PGID (or the opencode name) aren't already mapped.
    getent group "$PGID" >/dev/null 2>&1 || getent group opencode >/dev/null 2>&1 || \
        echo "opencode:x:${PGID}:opencode" >> /etc/group
    getent passwd "$PUID" >/dev/null 2>&1 || getent passwd opencode >/dev/null 2>&1 || \
        echo "opencode:x:${PUID}:${PGID}:OpenCode service user:/home/opencode:/bin/sh" >> /etc/passwd
    export HOME=/home/opencode
    export FORGE_DROP_PRIV=1
    echo "opencode-forge: dropping privileges to uid=${PUID} gid=${PGID}"
    exec setpriv --reuid "$PUID" --regid "$PGID" --clear-groups /entrypoint.sh "$@"
fi

# --- 2. password gate ---------------------------------------------------------
# Only enforced for `serve`: debugging commands (docker run --entrypoint bash,
# opencode --version, ...) must not require a password.
if [ "${1:-}" = "serve" ]; then
    if [ -z "${OPENCODE_PASSWORD:-}" ]; then
        echo "opencode-forge: OPENCODE_PASSWORD is not set; refusing to start" >&2
        exit 1
    fi
fi

# --- 3. mise config resolution --------------------------------------------------
# Effective config: MISE_CONFIG_FILE if set, baked-in fallback otherwise (so a
# plain `docker run` never crash-loops). Copy it to the standard user config
# location: the [tools] section there IS mise's global default and what shims
# resolve against. MISE_CONFIG_FILE alone isn't visible to `docker exec`
# shells, so copying makes tool resolution identical for server shells, the
# TUI, and exec shells alike.
# An explicitly set MISE_CONFIG_FILE must exist: fail loudly instead of
# silently serving without toolchains (only the baked default may be missing,
# so a plain `docker run` with a stripped image doesn't crash-loop).
if [ -n "${MISE_CONFIG_FILE:-}" ]; then
    config="$MISE_CONFIG_FILE"
    if [ ! -f "$config" ]; then
        echo "opencode-forge: MISE_CONFIG_FILE is set to '$config' but it is not a file" >&2
        exit 1
    fi
else
    config=/mise/mise.toml
fi
mise_user_config="${HOME:-/root}/.config/mise/config.toml"
if [ -f "$config" ]; then
    mkdir -p "${HOME:-/root}/.config/mise"
    cp -f "$config" "$mise_user_config"
else
    # Remove any stale copy from a previous start so it is not installed
    # while the log claims a config that doesn't exist this time.
    rm -f "$mise_user_config"
fi
# Drop MISE_CONFIG_FILE so downstream processes (server, agent shells, exec
# shells) resolve tools from the copied user config and can't mask `mise use -g`.
unset MISE_CONFIG_FILE

# Keep mise shims on PATH even when MISE_DATA_DIR is overridden at runtime.
shims="${MISE_DATA_DIR:-/mise/data}/shims"
case ":${PATH}:" in
    *":${shims}:"*) ;;
    *) PATH="${shims}:${PATH}"; export PATH ;;
esac

# --- 4. toolchain install --------------------------------------------------------
if [ -f "$mise_user_config" ]; then
    echo "opencode-forge: running mise install (config: $config)"
    mise install
else
    echo "opencode-forge: WARNING: no mise config found ($config); skipping mise install" >&2
fi

# --- 5. tool env best-effort ------------------------------------------------------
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