# Deployment & Maintenance

This guide covers running the dsh container on your own host: Docker or Podman, Linux preferred.
The Compose example also works on Docker Desktop for macOS and Windows.

## 1. Prerequisites

- Linux host (Docker Engine ≥ 24, or Podman ≥ 5.x for the Quadlet example; on 4.4.x every
  native key that needs 5.x has to become its `PodmanArgs=--security-opt ...` equivalent), or
  Docker Desktop for the Compose example
- Access to `ghcr.io` or `docker.io` (the image is published to GHCR and mirrored to Docker Hub)
- Port `3081` free (the exposed port; dsh itself listens on `127.0.0.1:3080` inside the container)
- In-container rootless podman needs a host runtime that allows nested user namespaces and fuse
  (Docker's default seccomp profile may block it). The image side is fully configured; see
  [in-container-podman.md](in-container-podman.md) and [security.md](security.md)

## 2. Configuration

These environment variables and the container command are the supported runtime configuration
surface. Other paths and defaults are fixed by the image.

| Variable | Default | Description |
|---|---|---|
| `DSH_PROXY_USER` / `DSH_PROXY_PASSWORD` | *(empty)* | Enables the account/password login page on the proxy. Set both or neither; `dsh-web` refuses to start with only one. `/api/remote.mux` stays exempt and uses dsh's session cookie. See [security.md](security.md#access-control-is-a-login-page-not-a-browser-dialog). |
| `DSH_PUBLIC_URL` | `http://127.0.0.1:3081/` | Browser-facing root used in the advertised URL and the launch-token URL. Set it to the external URL for LAN or public deployments. It grants no trust; the browser authority must still be named by `DSH_TRUSTED_HOST` or derived from this value. |
| `DSH_TRUSTED_HOST` | *(empty; derived from `DSH_PUBLIC_URL`)* | Comma-separated authorities (host or host:port) accepted by dsh's `/api` fence and Caddy's Host allowlist. |
| `DSH_TELEMETRY_MODE` | `DISABLED` | Telemetry policy. `DISABLED` turns off feedback and product-analytics uploads and works on every supported release; newer releases also accept `FEEDBACK_ONLY` or a comma-separated channel list such as `FEEDBACK,PRODUCT` ([security.md](security.md#telemetry-is-off-by-default)). It does not control the DeepSeek session-log contributor. |

The container command accepts `--port <N>` or `--port=<N>` for dsh's internal port. The exposed port
stays `3081`; see [troubleshooting.md](troubleshooting.md) for the accepted range and rejected values.

Paths follow the image layout. dsh data and scratch files live under `~/.dsh` (scratch in
`~/.dsh/tmp`), writable caches under `~/.cargo` and `~/.local/share`, and user-installed tools under
`~/.local/bin`. The image owns `/usr/local/bin` and `/opt/rust`, and `/home/dsh` is the single
persistence boundary. [build.md](build.md) explains the toolchain and data split; the two deployment
sections below cover the volume mounts.

## 3. Docker Compose deployment

```bash
docker compose -f examples/compose.yaml up -d
docker compose logs dsh | grep 'dsh web:'
```

Open `http://127.0.0.1:3081/` and follow the Web UI wizard to configure a model (API key) and pick
a working directory under `/home/dsh` (dsh creates folders there as needed). No dsh account is needed
for this step. The first visit is redirected to dsh's launch token, dsh sets an `HttpOnly;
SameSite=Strict` session cookie, and the browser holds it. The network edge can still require an
account/password login (`DSH_PROXY_USER`/`DSH_PROXY_PASSWORD`); see [security.md](security.md).

Images are published by `dsh-v*` release tags that match upstream dsh tags; `:latest` points to
the most recent release. The same image and tags are mirrored to Docker Hub as
`docker.io/niyueee/dsh-container`; the examples pull GHCR, so replace the image reference if you
prefer Docker Hub.

- `compose.yaml` publishes the proxy on host loopback (`ports: ["127.0.0.1:3081:3081"]`), so it is
  reachable from the host itself and from a host-side reverse proxy, but not from other machines.
  Inside the container, Caddy listens on `0.0.0.0:3081`, preserves the browser `Host`/`Origin`,
  and forwards to dsh on `127.0.0.1:3080`. dsh's `/api` fence accepts loopback and the authorities
  named by `DSH_TRUSTED_HOST` (the image derives it from `DSH_PUBLIC_URL`); Caddy rejects any other
  Host with `403`. For LAN/public, set `DSH_PUBLIC_URL` to the browser-facing URL, add
  `DSH_TRUSTED_HOST` if you use more than one authority, and enable access control (see
  [security.md](security.md)):
  - plain LAN publishing: change the mapping to `"3081:3081"` (access control is mandatory once the
    port leaves loopback; see security.md);
  - container-only (not reachable from the host): just don't publish the port.
- Data persistence: the `dsh-home` volume is mounted on the whole `/home/dsh` directory. The volume
  holds data only: `~/.dsh` (profiles / sessions / plugins / credentials), writable caches
  (`~/.cargo` registry, uv data, pnpm store), dotfiles, and anything the user installs under
  `$HOME`. All of it survives image upgrades. The toolchain belongs to the image: uv, pnpm, and the
  Rust toolchain live in the system layer (`/usr/local/bin`, `/opt/rust`) and are upgraded together
  with the image. The one writable exception is rustup's home `/opt/rust/rustup`, which rustup
  needs to write at runtime; the image builds it `dsh`-owned and the entrypoint repairs its
  ownership on every start. A volume can therefore never shadow a newer image's tools. dsh's
  source tree and built artifacts live in `/opt/deepseek-harness`, so an empty or fresh `/home/dsh`
  volume never hides dsh. To access user files directly from the host, switch the volume to a bind
  mount at `/home/dsh` and keep it owned by uid 1000; on SELinux hosts keep `:Z` in that bind-mount
  definition. Because all tools are image-owned, an empty bind mount loses nothing and no seeding
  step is needed. dsh/agent temporary files default to `~/.dsh/tmp` (`TMPDIR`), so scratch files
  also survive container recreation and can be cleared with `rm -rf ~/.dsh/tmp/*`. `/tmp` itself
  stays ephemeral: the launch token, Caddyfile, `dsh-web` PID file and the `XDG_RUNTIME_DIR`
  fallback are deliberately not persisted.

## 4. Podman Quadlet deployment (recommended)

```bash
sudo mkdir -p /etc/containers/systemd
sudo cp examples/dsh.container /etc/containers/systemd/
sudo systemctl daemon-reload
sudo systemctl enable --now dsh.service

systemctl status dsh.service
journalctl -u dsh.service -f | grep 'dsh web:'
```

Open `http://127.0.0.1:3081/` (default `PublishPort=127.0.0.1:3081:3081`). The first visit is
redirected to dsh's launch token, and the browser keeps the session cookie from then on.

- `PublishPort=127.0.0.1:3081:3081` is the loopback default from §3; for plain LAN publishing use
  `PublishPort=3081:3081` and enable access control.
- The `dsh-home` volume covers the whole `/home/dsh` (same persistence model as Compose); for
  host-visible storage replace it with a bind mount owned by uid 1000. For user-level rootless
  podman, put the file in `~/.config/containers/systemd/` and set `WantedBy=default.target`.

## 5. Updating dsh and the image

dsh is built into the image at `/opt/deepseek-harness` and there is no runtime npm auto-update.
To run a different dsh version, publish or use an image built from that upstream tag. The build
accepts any tag you pass, but only tags that passed the smoke gate are published: the watcher
publishes the newest upstream tag automatically and can backfill older tags on demand (see
[releasing.md](releasing.md)); tags older than `dsh-v0.2.1-alpha.3` that were never published or
backfilled remain unverified, and `alpha.1`/`alpha.2` lose settings over non-loopback access.

Upgrading from v0.2.x images: those images npm-installed dsh into the persisted volume
(`~/.local`). PATH is image-first, so the image-provided dsh always wins and the stale copy is
inert, but it still wastes space and is confusing. Remove it manually with the commands in
[releasing.md](releasing.md) § Upgrading data volumes to the image-owned toolchain. Toolchain
copies seeded into volumes by even older images are likewise inert (PATH prefers the image-owned
binaries); remove them the same way to reclaim space. After upgrading and restarting the
container, verify with `docker exec dsh dsh --version` (or `podman exec dsh dsh --version`); it
must print the version matching the image tag. To inspect an image's provenance stamp:
`docker exec dsh cat /etc/dsh-container/provenance.json`.

Volume migration is one-way. A release may migrate data under `~/.dsh` **forward**: session-log
format, settings/preset storage, provider configuration. The upstream release notes quoted on each
Release page are the authority on what a version changes. Do not roll the image back to an older
`dsh-v*` tag after upgrading a volume.

- Quadlet already sets `Pull=newer` (pulls on restart when a newer remote image exists) and
  `AutoUpdate=registry`; combine with `systemctl enable --now podman-auto-update.timer` to
  periodically pull new images and restart the container.
- Compose: `docker compose pull && docker compose up -d` achieves the same manually.

### 5.1 Restart dsh web without restarting the container

`dsh web` runs under a small supervisor (`dsh-web`) that restarts it automatically if it exits. To
force a restart from inside the running container:

```sh
docker exec dsh dsh-restart
# or: podman exec dsh dsh-restart
```

This sends `SIGTERM` to the current `dsh web` process; the supervisor starts it again with the same
container command arguments. Use it after manually changing dsh config/files that need a reload,
without bouncing Caddy or the whole container.

### 5.2 Keeping the UI responsive

The container proxy is not the source of UI stutter: measured main-thread blocks (≈0.8 s cold
boot, ≈0.33 s warm reload, 0.6 to 0.9 s opening a session with a 500-message loaded history) come
from upstream dsh client rendering (0.3.0-rc.4 ships 95 client plugins, ≈10.9 MiB of JavaScript)
and are the same on loopback and through a public reverse proxy. The proxy affects transfer
time only: Caddy negotiates zstd/gzip upstream of the browser (`Accept-Encoding` is removed from
the request it sends to dsh) and immutable assets are cached by the browser. Diagnosis and measured
baselines are in [troubleshooting.md](troubleshooting.md) and
[development.md](development.md#measuring-frontend-performance).

Practical maintenance:

- After an image upgrade, do one hard refresh if the UI looks stale; the index is `no-store` and
  plugin asset URLs carry a revision, so a normal refresh picks up the new build.
- For long-running sessions, set **Settings → Work details → Compact** (measured to reduce the
  session-open main-thread block on a heavy session from ~0.9 s to ~0.56 s).
- Session logs grow under `~/.dsh/sessions` (zstd-compressed); large histories cost both disk and
  client render time. Archive or delete old sessions from the UI and start fresh sessions
  periodically. Inspect data with `du -sh ~/.dsh/sessions ~/.dsh/storages` and
  `find ~/.dsh/sessions -name 'session.v4.jsonl.zstd' -printf '%s %p\n' | sort -nr | head`; never
  delete session files while dsh is running (stop the container and back up first).
- `~/.dsh/tmp` is persisted scratch space (`TMPDIR`); clear it with `rm -rf ~/.dsh/tmp/*` while
  dsh is stopped if it grows. Do not patch upstream client bundles to chase UI cost; profile and
  report upstream instead.

## 6. Offline use

The running image does not contact the npm registry, and there is no boot-time dsh update to
disable. The common agent CLI tools (`python3`, `rg`, `fd`, `ssh`, `zip`, ...) are built in, so a
fresh container works without any runtime downloads. Build the image once from the desired upstream
tag (pin `DSH_TAG`), then run it on hosts that only need access to `ghcr.io` (or `docker.io`) for
image pulls:

```bash
podman build --format docker \
             --build-arg DSH_TAG=dsh-v0.2.1-rc.2 \
             -t dsh-container .
```

## Where to next

| Topic | Page |
|---|---|
| Exposing the UI beyond the host, TLS proxies, account sign-in | [remote-access.md](remote-access.md) |
| Built-in tools and installing more | [tools.md](tools.md) |
| Nested rootless podman and its host requirements | [in-container-podman.md](in-container-podman.md) |
| Version policy, build arguments, image layers | [build.md](build.md) |
| Tags, publishing, release automation | [releasing.md](releasing.md) |
| Security model and hardening | [security.md](security.md) |
| Symptoms and fixes | [troubleshooting.md](troubleshooting.md) |
