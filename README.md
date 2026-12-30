<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="container/plugin/lib/assets/container-adapt-icon-dark.svg">
  <img src="container/plugin/lib/assets/container-adapt-icon-light.svg" alt="dsh-container product mark" width="72" height="72">
</picture>

# dsh Container Image

**[DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) (`dsh`) as a batteries-included
container: agent, full toolchain, and reverse proxy in one image, built from the official source tags.**

[![Release](https://img.shields.io/github/v/tag/NIyueeE/dsh-container?filter=dsh-v*&label=release&sort=semver)](https://github.com/NIyueeE/dsh-container/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/NIyueeE/dsh-container/publish.yml?label=CI)](https://github.com/NIyueeE/dsh-container/actions/workflows/publish.yml)
[![GHCR](https://img.shields.io/badge/ghcr.io-niyueee%2Fdsh--container-2088FF?logo=docker&logoColor=white)](https://github.com/NIyueeE/dsh-container/pkgs/container/dsh-container)
[![Docker Hub](https://img.shields.io/badge/docker.io-niyueee%2Fdsh--container-2496ED?logo=docker&logoColor=white)](https://hub.docker.com/r/niyueee/dsh-container)
[![Upstream dsh](https://img.shields.io/github/v/tag/deepseek-ai/deepseek-harness?filter=dsh-v*&label=upstream%20dsh&sort=semver)](https://github.com/deepseek-ai/deepseek-harness)
[![License](https://img.shields.io/github/license/NIyueeE/dsh-container)](LICENSE)

English | [中文](README.zh.md)

</div>

## Quick start

### Docker Compose (Linux)

```bash
docker compose -f examples/compose.yaml up -d
docker compose logs dsh | grep 'dsh web:'
# open http://127.0.0.1:3081/ in your local browser (the proxy redirects to dsh's launch token)
```

### Podman Quadlet (Linux, recommended)

```bash
sudo mkdir -p /etc/containers/systemd
sudo cp examples/dsh.container /etc/containers/systemd/
sudo systemctl daemon-reload
sudo systemctl enable --now dsh.service
```

Both examples publish `127.0.0.1:3081` and mount one volume at `/home/dsh`. The user layer
(`~/.dsh`, caches, user-installed tools) survives image upgrades; the system layer comes from
the image. The first visit is redirected to dsh's launch token, and the browser keeps the session
cookie from then on. Access control, when enabled, adds a separate account/password page in front of it.

## What's inside

| Component | Description |
|---|---|
| Base image | `debian:13-slim` (moving tag; pass `BASE_IMAGE` to pin a digest) |
| Toolchain | Node.js 24 LTS, pnpm, uv, Rust/cargo (+ rustfmt/clippy), git + git-lfs, build-essential + musl-tools, Caddy, podman + crun, gh, yq. These are image-owned real binaries and upgrade with the image |
| Agent CLI tools | ripgrep, fd, python3, zip/unzip, tmux, sqlite3, ssh, editors, `jq`, and a diagnostics set (`dig`/`nc`/`socat`/`strace`/`nft`), baked into the system layer, so a fresh container never re-downloads them; the full inventory and the persistence rules are in [docs/tools.md](docs/tools.md) |
| Nested containers | podman in-container (rootless) with `XDG_RUNTIME_DIR`, subuid/subgid and the network/sysctl defaults preconfigured; the host runtime must allow unprivileged user namespaces + `/dev/fuse` + `/dev/net/tun` and must not mask the container's `/proc` (`--security-opt unmask=ALL`, Quadlet `Unmask=ALL`, Docker `systempaths=unconfined`); resource limits (`--memory`/`--cpus`) inside nested containers are not enforced (cgroup v2 constraint); see [docs/in-container-podman.md](docs/in-container-podman.md) |
| dsh | Built from the official source tag into `/opt/deepseek-harness` (`DSH_TAG` pinnable; `latest` builds the newest upstream tag, and every published tag, including explicitly backfilled older ones, passes the smoke gate); no runtime auto-update |
| Exposure | Caddy reverse proxy (`0.0.0.0:3081` → dsh's `127.0.0.1:3080`); preserves the browser `Host`/`Origin`, redirects the first visit to dsh's login token, and keeps an optional account/password login page |
| Supervisor | `dsh web` auto-restarts on exit; `docker exec dsh dsh-restart` restarts it manually |
| Remote compatibility | One container-adapt plugin (`container/plugin/`, mounted via `dsh --patch`): writes dsh's launch token for the proxy login redirect (the browser holds the session cookie), hides the headless-hostile "Open config file" button (`describe` reports no local document), and registers a built-in card on the Plugins page |
| Observability | OCI labels, `HEALTHCHECK` (validates expected unauthenticated statuses on 3080 + 3081) |
| Runtime user | uid 1000 (`dsh`), passwordless sudo; `/home/dsh` is the persisted user layer |

## Container-adapt plugin

Container-side adaptation of upstream dsh (0.2.3 and newer) is one Cordis plugin, shipped at
`/opt/dsh-container-plugin` and mounted into the web profile with `dsh --patch`:

- Launch-token redirect: the plugin writes dsh's launch token to `/tmp/dsh-caddy/launch-token`; Caddy
  302s a browser without a session cookie to `/?token=...`, dsh sets `HttpOnly; SameSite=Strict`, and
  the browser holds the session.
- Hidden settings-document button: `settings/describe` reports `hasDocument: false`, so upstream's own
  UI logic never renders "Open config file"; settings persist on the mounted volume under `~/.dsh`.
- Plugins page card: a small client half registers a built-in `plugins.item` card, with no
  enable/disable switch, plus a detail page that links the project repository.
- Client payload: the image ships upstream's client build unmodified. Upstream already minifies its
  bundles and emits client images as files, so there is no build-time post-processing.

Anything upstream makes redundant is deleted in the commit after its tag; the contract and
simplification triggers are in [docs/upstream-contract.md](docs/upstream-contract.md).

## Networking & security

- Port model: `dsh web` listens on `127.0.0.1:3080` (upstream rejects `--host 0.0.0.0`); the exposed port is `3081`, published on host loopback by the examples.
- Host/Origin fence: Caddy forwards the browser `Host`/`Origin` unchanged, so dsh's `/api` fence is real. External authorities must be listed in
  `DSH_TRUSTED_HOST` (or derived from `DSH_PUBLIC_URL`), and Caddy 403s every other Host, which stops DNS rebinding.
- Access control: anyone who can reach `3081` can log in, so set `DSH_PROXY_USER`/`DSH_PROXY_PASSWORD` together and keep the port firewalled.
  Browsers then get an account/password page at `/login` and a signed session cookie ("Keep me signed in on this machine" = 30 days, otherwise a 12-hour browser-session cookie);
  scripts can still send `Authorization: Basic`. `/api/remote.mux` is exempt and authenticates on dsh's `SameSite=Strict` session cookie.
- Session held by the browser: a first visit without a cookie is 302'd to dsh's launch token; dsh sets the cookie and nothing is injected
  server side. DeepSeek account sign-in still needs a loopback origin (an SSH tunnel), see [docs/remote-access.md](docs/remote-access.md).
- Streams and payload: SSE/WebSocket pass through unbuffered (verified against Caddy 2.6) with the 2 s heartbeat intact. The proxy negotiates
  zstd/gzip itself (it removes `Accept-Encoding` from the upstream request so dsh serves identity bytes): a cold 0.3.0-rc.4 page load is
  **≈2.9 MiB on the wire**, with the two combined client-plugin bundles at ≈1.7 MiB and ≈0.84 MiB zstd (≈6.9 and ≈4.0 MiB raw); the image
  ships upstream's client build unchanged. The index is `no-store`; `/assets/*` and `/plugins/??…` are `immutable`.
- Telemetry: `DSH_TELEMETRY_MODE=DISABLED` in the entrypoint keeps upstream telemetry uploads silent unless you opt back in; upstream's
  DeepSeek session-log contributor is on by default and attaches session-log suffixes to DeepSeek API requests, see [docs/security.md](docs/security.md).
- Extra args: `["--port", "8080"]` in the container command moves the internal port only; `3081` stays exposed.

For WAN access, terminate TLS in front of `3081`; [docs/remote-access.md](docs/remote-access.md) has an
nginx config with WebSocket headers and raised timeouts, and [docs/security.md](docs/security.md)
covers the rest.

## Environment variables

| Variable | Default | Description |
|---|---|---|
| `DSH_PROXY_USER` / `DSH_PROXY_PASSWORD` | *(empty)* | Account/password login page on the exposed proxy (recommended for any non-loopback deployment); set both or neither. `/api/remote.mux` is exempt and uses the dsh session cookie |
| `DSH_PUBLIC_URL` | `http://127.0.0.1:3081/` | Browser-facing root advertised to dsh/agent context and used by the launch-token URL. Set it to the real external URL for LAN/public; it grants no trust |
| `DSH_TRUSTED_HOST` | *(empty; derived from `DSH_PUBLIC_URL`)* | Comma-separated extra authorities (host or host:port) accepted by dsh's fence and Caddy's Host allowlist |
| `DSH_TELEMETRY_MODE` | `DISABLED` | Telemetry policy: `DISABLED` keeps feedback and product-analytics uploads off and is accepted by every supported release; newer dsh releases also accept `FEEDBACK_ONLY` or a comma-separated channel list such as `FEEDBACK,PRODUCT` ([security.md](docs/security.md)). It does **not** control the DeepSeek session-log contributor |

Everything else uses built-in defaults: dsh data at `~/.dsh`, cwd `$HOME`, writable caches under
`~/.cargo` / `~/.local/share`, image-owned tools in `/usr/local/bin` and `/opt/rust`. dsh/agent
temporary files default to `~/.dsh/tmp` (`TMPDIR`); `/tmp` itself stays ephemeral for the launch
token, Caddyfile and `dsh-web` PID. The whole `/home/dsh` is the persistence boundary: mount it as
one volume; image upgrades replace the toolchain, never the data. Details in
[docs/build.md](docs/build.md) and [docs/deployment.md](docs/deployment.md).

## Documentation

| Document | Contents |
|---|---|
| [docs/deployment.md](docs/deployment.md) | Deployment & maintenance: Compose, Quadlet, updating, offline use |
| [docs/remote-access.md](docs/remote-access.md) | Exposing the UI beyond loopback: TLS reverse proxies, nginx, account sign-in |
| [docs/tools.md](docs/tools.md) | Built-in tools, persistent installs, global agent instructions |
| [docs/in-container-podman.md](docs/in-container-podman.md) | Nested rootless podman and the host requirements it needs |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Symptom-first answers to the problems that come up |
| [docs/security.md](docs/security.md) | Security notes: network exposure tradeoff, credentials, trusted workloads |
| [docs/build.md](docs/build.md) | Build configuration: build args, source tag pinning, and why the toolchain floats |
| [docs/releasing.md](docs/releasing.md) | Releasing: tag-triggered publish, light/heavy gates, upstream tag watcher, failure diagnostics |
| [docs/upstream-contract.md](docs/upstream-contract.md) | The upstream behaviors this image depends on, and how each one is enforced |
| [docs/development.md](docs/development.md) | Directory structure and local development |

## License

[MIT](LICENSE)
