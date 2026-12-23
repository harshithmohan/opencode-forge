# opencode-forge

Generic opencode v2 development-service image. Runs `opencode serve` as a long-lived service that other systems connect to, with full dev toolchains (node, python, java, dotnet) managed by [mise](https://mise.jdx.dev) and the agent's workspaces bind-mounted from the host.

Everything host-specific is injected at runtime via env and mounts. No user paths are baked into the image.

## What's in the image

- `debian:bookworm-slim` base (glibc — required by mise-managed runtimes)
- Base tools: git, curl, jq, ripgrep, build-essential, openssh-client, tzdata, libicu72, unzip, xz-utils, file, procps
- `mise` pinned via `ARG MISE_VERSION` (default 2026.12.15), installed to `/usr/local/bin/mise`
- opencode v2 — floating 2.x: the newest stable 2.x release is resolved from the npm registry **at build time** (prereleases excluded). Upgrading opencode = rebuild + redeploy; a future 3.x line is not picked up automatically
- Baked fallback toolchain config at `/mise/mise.toml` (node lts, python 3.12, java lts, dotnet lts), used only when no `MISE_CONFIG_FILE` is mounted

## Runtime configuration

| Env | Required | Meaning |
| --- | --- | --- |
| `OPENCODE_PASSWORD` | yes (for `serve`) | HTTP basic-auth password. The entrypoint refuses to start `serve` when it's unset. Debug commands (`docker run --entrypoint sh ...`) are exempt. |
| `MISE_CONFIG_FILE` | no | Path to the host's `mise.toml` (toolchain list). Defaults to `/mise/mise.toml` (the baked-in fallback config). |
| `MISE_DATA_DIR` | no | Where mise installs toolchains. Defaults to `/mise/data`, which is ephemeral (container layer); deployments should mount over it for persistence. |
| `TZ` | no | Passed through to the container (tzdata is installed). |

## Recommended mounts

- **Workspaces**: the directories the agent should operate on, e.g. `/workspace/agent-workspace` and `/workspace/code-workspace`. Working directory is `/workspace`.
- **`mise.toml`** → mount over `/mise/mise.toml` (the default config path) on persistent storage.
- **mise data** → mount over `/mise/data` so installed toolchains survive container recreation.
- **opencode state**: `/root/.local/share/opencode` (sessions, SQLite) and `/root/.config/opencode` (config) → mount both for persistence.

Keep all of these on real (non-network, non-FUSE) storage: opencode's state is SQLite (WAL) and mise-data is thousands of small files.

## Startup sequence

1. **Password gate** — aborts `serve` without a valid `OPENCODE_PASSWORD`.
2. **Config resolution** — copies the active `mise.toml` (`MISE_CONFIG_FILE` or baked fallback) to `~/.config/mise/config.toml`, mise's standard global-default location, so shims resolve identically for the server, the TUI, and `docker exec` shells.
3. **PATH/symlink fixes** — symlinks `/mise/data → $MISE_DATA_DIR` when overridden, and puts `${MISE_DATA_DIR}/shims` on PATH.
4. **`mise install`** — installs any tools not yet present; a no-op when everything is already installed. Fails loudly on network/integrity problems so `restart: always` retries instead of serving degraded.
5. **Exec** the command (default `serve`) as PID 1 child, with `JAVA_HOME`/`DOTNET_ROOT` exported best-effort.

## Toolchain management

- **Change tool versions**: edit the mounted `mise.toml`, then restart the container. Startup re-runs `mise install` and picks up the change. No rebuild needed.
- **`lts` aliases**: node/java/dotnet resolve to the current LTS at install time (java → Temurin, dotnet → newest SDK in the active LTS line per Microsoft's release index). python has no `lts` alias upstream — it's pinned to `3.12`.
- **Upgrade opencode itself**: rebuild the image (the floating 2.x selector re-resolves), then redeploy.

## Build

Build on a machine with docker and network access, tagging for your registry:

```sh
docker build -t <registry>/opencode-forge:latest .
docker push <registry>/opencode-forge:latest
```

Because the tag floats, **pull the new image before redeploying** — redeploying without pulling re-uses the old local image.

## Usage

- **API**: port `4096` with HTTP basic auth, username `opencode`, password = `OPENCODE_PASSWORD`. OpenAPI spec at `/openapi.json`.
- **Health**: `GET /api/info` — requires basic auth (used by the Docker healthcheck). `/global/health` and friends are SPA catch-alls, not real health endpoints.
- **TUI**: `docker exec -it <container> opencode` — runs in the mounted workspaces.
- **Shells**: `docker exec <container> sh -c 'node --version'` works out of the box (shims + global defaults are set up at startup). For `JAVA_HOME`/`DOTNET_ROOT` in an interactive shell use a login shell: `docker exec -it <container> sh -l`. Agent subprocesses spawned by the server inherit both from the server process.

## Security notes

- The password is visible via `docker inspect` to anyone with docker access on the host — standard for homelab LAN services, but use scoped/spend-capped provider API keys rather than broad ones.
- The container runs as root. It has no extra capabilities; deploy with `cap_drop: ALL` + `no-new-privileges`.
- The SPA catch-all routes (`/global/health`, `/health`, `/healthz`) answer unauthenticated with 200 HTML but prove nothing about API health; every `/api/*` endpoint requires the password.

## Backup

The mounted opencode state contains SQLite databases. Stop the container before file-level backups (rsync/borg), or snapshot with `sqlite3 ... ".backup ..."`, to avoid copying a half-written WAL.
