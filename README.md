<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="container/plugin/lib/assets/container-adapt-icon-dark.svg">
  <img src="container/plugin/lib/assets/container-adapt-icon-light.svg" alt="dsh-container product mark" width="72" height="72">
</picture>

# dsh Container Image

**[DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) (`dsh`) in a container: the agent,
its toolchain, and a reverse proxy in one image, built from the official source tags.**

[![Release](https://img.shields.io/github/v/tag/NIyueeE/dsh-container?filter=dsh-v*&label=release&sort=semver)](https://github.com/NIyueeE/dsh-container/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/NIyueeE/dsh-container/publish.yml?label=CI)](https://github.com/NIyueeE/dsh-container/actions/workflows/publish.yml)
[![GHCR](https://img.shields.io/badge/ghcr.io-niyueee%2Fdsh--container-2088FF?logo=docker&logoColor=white)](https://github.com/NIyueeE/dsh-container/pkgs/container/dsh-container)
[![Docker Hub](https://img.shields.io/badge/docker.io-niyueee%2Fdsh--container-2496ED?logo=docker&logoColor=white)](https://hub.docker.com/r/niyueee/dsh-container)
[![Upstream dsh](https://img.shields.io/github/v/tag/deepseek-ai/deepseek-harness?filter=dsh-v*&label=upstream%20dsh&sort=semver)](https://github.com/deepseek-ai/deepseek-harness)
[![License](https://img.shields.io/github/license/NIyueeE/dsh-container)](LICENSE)

English | [中文](README.zh.md)

</div>

## Preview

### Login page

The optional account/password login page, shown in light and dark mode:

| Light | Dark |
|---|---|
| <img src="docs/images/proxy-login-light.png" alt="The optional login page in light mode" width="400"> | <img src="docs/images/proxy-login-dark.png" alt="The optional login page in dark mode" width="400"> |

### Container-adapt plugin

The built-in Container adaptation card on the Plugins page:

<img src="docs/images/container-adapt-plugin.png" alt="The Container adaptation card on the Plugins page" width="900">

## Quick start

Images are published to GHCR (`ghcr.io/niyueee/dsh-container`) and mirrored to Docker Hub
(`docker.io/niyueee/dsh-container`). Both examples pull the GHCR `:latest` tag.

### Docker Compose (Linux)

```bash
docker compose -f examples/compose.yaml up -d
docker compose logs dsh | grep 'dsh web:'
# open http://127.0.0.1:3081/ in your local browser
```

### Podman Quadlet (Linux, recommended)

```bash
sudo mkdir -p /etc/containers/systemd
sudo cp examples/dsh.container /etc/containers/systemd/
sudo systemctl daemon-reload
sudo systemctl enable --now dsh.service
```

Both examples publish the proxy on `127.0.0.1:3081` and keep state in one `/home/dsh` volume. The
first visit redirects to dsh's launch token, and the browser keeps the session cookie from then on.

## Security

The examples publish the proxy on host loopback only. Before exposing port `3081` on a LAN or the
public internet, enable access control (`DSH_PROXY_USER` and `DSH_PROXY_PASSWORD`) and read
[docs/security.md](docs/security.md) and [docs/remote-access.md](docs/remote-access.md).

## What's inside

| Component | Summary |
|---|---|
| dsh | Built from the newest upstream `dsh-v*` tag at image build time. There is no runtime auto-update. [docs/build.md](docs/build.md) |
| Toolchain | Node.js 24, pnpm, uv, Rust, Python, Caddy, podman + crun, gh, yq, and the CLI tools an agent uses every day. [docs/tools.md](docs/tools.md) |
| Proxy | Caddy listens on `0.0.0.0:3081` and forwards to dsh on `127.0.0.1:3080`. `DSH_PROXY_USER` and `DSH_PROXY_PASSWORD` turn on a login page and signed sessions; `/api/remote.mux` uses dsh's own session cookie. [docs/security.md](docs/security.md) |
| Container-adapt plugin | Writes dsh's launch token for the proxy redirect, hides the settings-document button that cannot work headless, and adds a card on the Plugins page. [docs/upstream-contract.md](docs/upstream-contract.md) |
| Nested containers | Rootless podman is preconfigured inside the container. The host must allow user namespaces, `/dev/fuse` and `/dev/net/tun`. [docs/in-container-podman.md](docs/in-container-podman.md) |
| Persistence | Runs as uid 1000 (`dsh`) with passwordless sudo. `/home/dsh` is the single volume and holds `~/.dsh`, caches and user-installed tools. [docs/deployment.md](docs/deployment.md) |

## Documentation

### Using the image

| Document | Contents |
|---|---|
| [docs/deployment.md](docs/deployment.md) | Compose and Quadlet deployment, configuration, updates, offline use |
| [docs/security.md](docs/security.md) | Trust model, login page, sessions, telemetry, credentials |
| [docs/remote-access.md](docs/remote-access.md) | LAN and public exposure, TLS reverse proxies, SSH tunnels, account sign-in |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Symptom-first answers to common failures |

### Image internals

| Document | Contents |
|---|---|
| [docs/tools.md](docs/tools.md) | Built-in tools, persistent installs, global agent instructions |
| [docs/build.md](docs/build.md) | Build arguments, source pinning, toolchain policy |
| [docs/in-container-podman.md](docs/in-container-podman.md) | Nested rootless podman and host requirements |
| [docs/upstream-contract.md](docs/upstream-contract.md) | Upstream behavior the image depends on, with the checks that enforce it |

### Development and releases

| Document | Contents |
|---|---|
| [docs/development.md](docs/development.md) | Repository layout, validation, browser checks, performance work |
| [docs/releasing.md](docs/releasing.md) | Release workflow, gates, upstream tag watcher, repairs and backfills |

## License

[MIT](LICENSE)
