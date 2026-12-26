# opencode-forge

Docker image that runs `opencode serve` (opencode v2) with a full dev toolchain provisioned by [mise](https://mise.jdx.dev). Agents connect from other systems over HTTP basic auth; host-specific paths/config are injected at runtime via env and mounts (nothing user-specific is baked into the image).

## Layout

- `Dockerfile` — `debian:bookworm-slim` base (glibc, required by mise-managed runtimes); installs base dev tools and the GitHub CLI (`gh`) via the official apt repo (version floats; signing keyring SHA256-pinned, repo+keyring removed after install); pins mise via `ARG MISE_VERSION`; resolves the newest stable opencode **2.x** from npm at build time (prereleases excluded; 3.x is not picked up automatically); adds `safe.directory '*'` for bind-mounted repos; `WORKDIR /workspace`; `HEALTHCHECK` probes authenticated `/api/info` (600s start period); `ENTRYPOINT ["/entrypoint.sh"]`, `CMD ["serve", "--hostname", "0.0.0.0", "--port", "4096"]`.
- `entrypoint.sh` — POSIX `sh`; symlinks `/mise/data → $MISE_DATA_DIR` when overridden (before any uid drop, since `/mise` is root-owned); defaults `DNS_SEARCH=localdomain` (override via env, empty disables) and appends a `search` line to `/etc/resolv.conf` when Docker supplied no real search list (before the uid drop; fixes short-name resolution when host systemd-resolved search domains are dropped); validates `PUID`/`PGID` (both-or-neither, numeric); optional uid drop: when `PUID`/`PGID` are set and we start as root, chowns `/home/opencode`, `$MISE_DATA_DIR`, and the `/workspace` top dir (tolerant — paths root can't traverse are already PUID-owned), adds `/etc/passwd`/`/etc/group` entries when unmapped, then re-execs itself via `setpriv` as that uid (`FORGE_DROP_PRIV=1` prevents a loop); then password gate for `serve` only; resolves `mise.toml` (explicit `MISE_CONFIG_FILE` must exist or exit 1; baked `/mise/mise.toml` fallback), copies it to `~/.config/mise/config.toml` (removes a stale copy if no config exists), puts shims on PATH, unsets `MISE_CONFIG_FILE`, runs `mise install` (no-op when cached; fails loudly so `restart: always` retries), exports `JAVA_HOME`/`DOTNET_ROOT` best-effort, then `exec opencode "$@"`.
- `opencode-forge.sh` — POSIX `sh`; installed as `/etc/profile.d/opencode-forge.sh`; re-adds mise shims to PATH and exports `JAVA_HOME`/`DOTNET_ROOT` for login/interactive shells.
- `opencode-pair-link.sh` — POSIX `sh`; installed as `/usr/local/bin/opencode-pair-link`; creates a fresh one-time pairing code via authenticated `POST /api/pair` on `localhost:4096` and prints the web-login link.
- `mise.toml` — fallback toolchain config (node lts, python 3.12, java lts, dotnet lts); only used when nothing is mounted at `/mise/mise.toml`.
- `docker-compose.example.yaml` — generic example; `README.md` — user-facing docs.
- No build system or test suite; CI (`.github/workflows/docker-publish.yml`) builds and publishes the image to GHCR on `main`/`v*` tags; verification is building/running the image or running `opencode serve` directly.

## Build and test

```bash
docker build -t opencode-forge:test .
docker run --rm -e OPENCODE_PASSWORD=testpw -p 4096:4096 opencode-forge:test
```

Verify with `curl -fsS -u "opencode:testpw" http://127.0.0.1:4096/api/info`. Rebuild only for base-image, Dockerfile/entrypoint, or opencode changes; toolchain versions live in the mounted `mise.toml`.

## Runtime contract

- `OPENCODE_PASSWORD` must be set (any length) for `serve`; the entrypoint refuses to start without it. Debug commands (`docker run --entrypoint sh …`) are exempt.
- API is on port `4096`; HTTP basic-auth username is `opencode`, password is `OPENCODE_PASSWORD`.
- Toolchain versions are controlled by the mounted `mise.toml`: edit it on the host and restart the container — no image rebuild needed for version bumps. Rebuild for base-image or entrypoint changes, and to upgrade opencode itself.
- `MISE_DATA_DIR` defaults to `/mise/data` (ephemeral container layer) — mount it persistently in deployments. OpenCode state lives under the service user's home: `/home/opencode/.local/share/opencode` (sessions, SQLite) and `/home/opencode/.config/opencode` when the PUID drop is active (the deployment convention); `/root/...` for plain root runs. Keep these and mise-data on real (non-network, non-FUSE) storage.

## Pitfalls (verified, do not re-learn the hard way)

- `/global/health`, `/health`, `/healthz` are SPA catch-all routes: any path returns 200 + HTML, so they prove nothing. `/api/health` does not exist (404 after auth; 401 unauthenticated). The real health probe is authenticated `/api/info` (401 without basic auth), which the Dockerfile `HEALTHCHECK` uses.
- `/etc/profile` resets PATH for root, wiping the image's shim PATH — login shells only find tools because `opencode-forge.sh` re-adds shims. Non-login shells (`docker exec sh -c`, agent subprocesses) don't read profile.d; they inherit PATH/`JAVA_HOME`/`DOTNET_ROOT` from the server process instead (use `docker exec -it <container> sh -l` for those vars interactively).
- `MISE_CONFIG_FILE` is not visible to `docker exec` shells; hence the entrypoint copies the active config to `~/.config/mise/config.toml` (mise's global default) and unsets `MISE_CONFIG_FILE` downstream.
- Testing `serve` by hand: `docker run IMAGE serve` replaces the CMD and binds `127.0.0.1` — pass `--hostname 0.0.0.0 --port …` yourself or use the default CMD.

## Conventions

- Commits are user-gated: never commit or push without an explicit request.
- Keep `README.md` repo-generic: the published GHCR image reference is fine (it's part of the repo's artifact), but no deployment targets (hosts, ports, secrets, host paths) — those live in docker-stacks.
