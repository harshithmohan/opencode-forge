# opencode-forge

Generic opencode v2 development-service image. Runs `opencode serve` as a long-lived service that other systems connect to, with full dev toolchains (node, python, java, dotnet) managed by [mise](https://mise.jdx.dev) and the agent's workspaces bind-mounted from the host.

Everything host-specific is injected at runtime via env and mounts. No user paths are baked into the image.

Prebuilt image (public, no login needed): `ghcr.io/harshithmohan/opencode-forge:latest`.

## Why

A shared opencode agent service for the homelab. Instead of running opencode separately on each machine, `opencode serve` runs as one long-lived container that other systems connect to over the LAN. The workspaces the agent operates on live on the host and are bind-mounted into the container, so every connected client works on the same files with the same toolchain. Use it through the web UI, or connect with the opencode CLI from any machine. The image stays generic — everything host-specific (toolchains, config, credentials) is injected at runtime via mounts and env.

## What's in the image

- `debian:bookworm-slim` base (glibc — required by mise-managed runtimes)
- Base tools: git, curl, jq, ripgrep, build-essential, openssh-client, tzdata, libicu72, unzip, xz-utils, file, procps, gh
- `mise` pinned via `ARG MISE_VERSION` (default 2026.12.15), installed to `/usr/local/bin/mise`
- opencode v2 — floating 2.x: the newest stable 2.x release is resolved from the npm registry **at build time** (prereleases excluded). Upgrading opencode = rebuild + redeploy; a future 3.x line is not picked up automatically
- Baked fallback toolchain config at `/mise/mise.toml` (node lts, python 3.12, java lts, dotnet lts), used only when no `MISE_CONFIG_FILE` is mounted

## Runtime configuration

| Env | Required | Meaning |
| --- | --- | --- |
| `OPENCODE_PASSWORD` | yes (for `serve`) | HTTP basic-auth password. The entrypoint refuses to start `serve` when it's unset. Debug commands (`docker run --entrypoint sh ...`) are exempt. |
| `GH_TOKEN` | no | GitHub CLI auth. gh reads it from the env directly — no on-disk state, no HOME dependence. Prefer this over `gh auth login`: that writes to `$HOME/.config/gh`, which is unmounted (evaporates on recreation) and differs between `docker exec` shells (`HOME=/root`) and the agent (`HOME=/home/opencode`, when `PUID`/`PGID` are set; otherwise everything runs as root). Use a narrowly-scoped PAT — fine-grained preferred; a classic PAT with minimal scopes also works. gh API commands work with the env token; pushing over HTTPS additionally needs `gh auth setup-git` (as the service user) or a mounted SSH key. |
| `MISE_CONFIG_FILE` | no | Path to the host's `mise.toml` (toolchain list). Defaults to `/mise/mise.toml` (the baked-in fallback config). If set explicitly, the file must exist — the entrypoint exits rather than serving without toolchains. |
| `MISE_DATA_DIR` | no | Where mise installs toolchains. Defaults to `/mise/data`, which is ephemeral (container layer); deployments should mount over it for persistence. |
| `PUID` / `PGID` | no | Fleet-style uid/gid to run as. Must be set together and numeric (partial or non-numeric values abort startup). When set and the container starts as root, the entrypoint chowns the opencode-owned dirs (`/home/opencode`, `$MISE_DATA_DIR`, `/workspace` top), adds `/etc/passwd`/`/etc/group` entries if unmapped, and re-execs as that user — `mise install`, the server, and agent shells all run as it. Requires `cap_add: SETUID, SETGID, CHOWN` (deploy with `cap_drop: ALL` plus those three). Unset → runs as root, as before. |
| `TZ` | no | Passed through to the container (tzdata is installed). |
| `DNS_SEARCH` | no | Space-separated DNS search domains appended to `/etc/resolv.conf` at startup. Defaults to `localdomain`, so short names resolve (e.g. `atlantis` → `atlantis.localdomain`) when Docker's generated `resolv.conf` has no search line (common when the host uses systemd-resolved). Set a custom value to override, or an empty string to disable. A real search list supplied by Docker (e.g. compose `dns_search:`) is left untouched unless `DNS_SEARCH` is set explicitly. |

## Recommended mounts

- **Workspaces**: the directories the agent should operate on, e.g. `/workspace/agent-workspace` and `/workspace/code-workspace`. Working directory is `/workspace`.
- **`mise.toml`** → mount over `/mise/mise.toml` (the default config path) on persistent storage.
- **mise data** → mount over `/mise/data` so installed toolchains survive container recreation.
- **opencode state**: `$HOME/.local/share/opencode` (sessions, SQLite) and `$HOME/.config/opencode` (config) → mount both for persistence. With `PUID` set, mount under `/home/opencode/...` — the service user cannot traverse `/root`.
- **plugin cache**: `$HOME/.cache/opencode` → mount for persistence; without it, container recreation re-installs every plugin (~1 min). With a warm cache, startup reuses installed plugin versions — clear the mounted dir to force a refresh after plugin updates.

Keep all of these on real (non-network, non-FUSE) storage: opencode's state is SQLite (WAL) and mise-data is thousands of small files.

## Startup sequence

1. **Data-dir symlink** — when `MISE_DATA_DIR` is overridden, symlinks `/mise/data → $MISE_DATA_DIR`. Runs before the uid drop because `/mise` is root-owned.
2. **DNS search** — defaults the search domain to `localdomain` (overridable via `DNS_SEARCH`, empty disables) by appending a `search` line to `/etc/resolv.conf` when Docker provided none; runs before the uid drop because the file is root-owned.
3. **PUID/PGID validation + uid drop** (only when `PUID`/`PGID` are set) — validates both are set and numeric; chowns the opencode-owned dirs, adds `/etc/passwd`/`/etc/group` entries if unmapped, sets `HOME=/home/opencode`, and re-execs as that uid via `setpriv`. Everything below then runs as the service user.
4. **Password gate** — aborts `serve` without `OPENCODE_PASSWORD` set (any non-empty value).
5. **Config resolution** — an explicitly set `MISE_CONFIG_FILE` must exist (otherwise exit 1); copies the active `mise.toml` (`MISE_CONFIG_FILE` or baked fallback) to `~/.config/mise/config.toml`, mise's standard global-default location, so shims resolve identically for the server, the TUI, and `docker exec` shells. Removes any stale copy when no config exists.
6. **PATH fix** — puts `${MISE_DATA_DIR}/shims` on PATH.
7. **`mise install`** — installs any tools not yet present; a no-op when everything is already installed. Fails loudly on network/integrity problems so the restart policy (`restart: always` / `unless-stopped`) retries instead of serving degraded.
8. **Exec** the command (default `serve`) as PID 1 child, with `JAVA_HOME`/`DOTNET_ROOT` exported best-effort.

## Toolchain management

- **Change tool versions**: edit the mounted `mise.toml`, then restart the container. Startup re-runs `mise install` and picks up the change. No rebuild needed.
- **`lts` aliases**: node/java/dotnet resolve to the current LTS at install time (java → Temurin, dotnet → newest SDK in the active LTS line per Microsoft's release index). python has no `lts` alias upstream — it's pinned to `3.12`.
- **Upgrade opencode itself**: rebuild the image (the floating 2.x selector re-resolves), then redeploy.

## Build

A public image is published to GHCR by `.github/workflows/docker-publish.yml`: every push to `main` rebuilds and tags `latest`, `v*` tags get version tags, and every build also gets a `sha-<short>` tag. No registry login is needed to pull:

```sh
docker pull ghcr.io/harshithmohan/opencode-forge:latest
```

The image is `linux/amd64` only: the opencode package installed is `@opencode/cli-linux-x64`.

To build locally (e.g., testing changes before pushing):

```sh
docker build -t opencode-forge:test .
```

Because the `latest` tag floats, **pull the new image before redeploying** — redeploying without pulling re-uses the old local image.

## Usage

- **API**: port `4096` with HTTP basic auth, username `opencode`, password = `OPENCODE_PASSWORD`. OpenAPI spec at `/openapi.json`.
- **Health**: `GET /api/info` — requires basic auth (used by the Docker healthcheck). `/global/health` and friends are SPA catch-alls, not real health endpoints.
- **TUI**: `docker exec -it <container> opencode` — runs in the mounted workspaces.
- **Web UI login**: sign in with a pairing link. `docker exec -it <container> opencode-pair-link [base-url]` creates a fresh one-time code via the API and prints `<base-url>/auth/connect/<code>` (default base `http://localhost:4096`; pass your reverse-proxy URL to use it from a browser). Codes expire after 5 minutes — generate a new one as needed. Avoid `opencode pair` against a remote `serve`: it issues codes against its own ephemeral instance, so the link won't redeem.
- **Shells**: mise's global tool config lives under the service user's home (`/home/opencode/.config/mise/`), and `docker exec` shells inherit `HOME=/root` — so resolve tools with the service home set: `docker exec -it <container> env HOME=/home/opencode sh -lc 'node --version'` (login shell also sets `JAVA_HOME`/`DOTNET_ROOT`). Agent subprocesses spawned by the server already inherit `HOME`, `JAVA_HOME`, and `DOTNET_ROOT` from PID 1. Note: `docker exec` shells run as the image user (root), not the `PUID` — to debug as the service user: `docker exec -it <container> setpriv --reuid <PUID> --regid <PGID> --clear-groups env HOME=/home/opencode bash -l` (substitute your configured IDs; works because the stack keeps `CAP_SETUID`).

## Security notes

- The password (and `GH_TOKEN`, if set) are visible via `docker inspect` to anyone with docker access on the host — standard for homelab LAN services, but use scoped/spend-capped provider API keys rather than broad ones.
- With `PUID`/`PGID` set the service runs as that uid (recommended — files it creates are owned correctly on the host). Deploy with `cap_drop: ALL` + `cap_add: SETUID, SETGID, CHOWN` (the entrypoint's uid drop) + `no-new-privileges`. `DAC_OVERRIDE` stays dropped, so root in the container cannot bypass file permissions — chown host-side state/config dirs to the `PUID:PGID` (the sync command does this).
- The SPA catch-all routes (`/global/health`, `/health`, `/healthz`) answer unauthenticated with 200 HTML but prove nothing about API health; every `/api/*` endpoint requires the password.
- `git config --system safe.directory '*'` is set in the image so git accepts bind-mounted repos owned by another uid; it disables dubious-ownership protection for every repo inside the container. Acceptable for this single-service shared-workspace model, but run untrusted repos/code in a separate container.

## Backup

The mounted opencode state contains SQLite databases. Stop the container before file-level backups (rsync/borg), or snapshot with `sqlite3 ... ".backup ..."`, to avoid copying a half-written WAL.

## Open items

- [ ] Add `arm64` support — the image is currently `linux/amd64` only (Dockerfile hardcodes `@opencode/cli-linux-x64`; the publish workflow builds only `linux/amd64`).
