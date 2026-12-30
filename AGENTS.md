# AGENTS.md: dsh Container Image

Guidelines for AI agents (and humans) editing this repository: the invariants that must hold, the
upstream constraints behind them, and the conventions that keep docs and examples in sync.

## What this repository is

A container image for [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) (`dsh`), built
on `debian:13-slim` and published to GHCR as `ghcr.io/niyueee/dsh-container`, mirrored to Docker Hub
as `docker.io/niyueee/dsh-container`; users pull it and run it with Docker/Podman. The published image
is the product; the git tag that triggers a build is only a release label.

**The image follows upstream's newest `dsh-v*` tag.** There is no version floor in the build;
`tests/smoke.sh` decides which tags may be published. A missed intermediate tag can be backfilled
explicitly through the latest-safe `publish.yml` dispatch.

- **`README.md` is the single source of truth**; `README.zh.md` must mirror its structure exactly: heading,
  link and code-fence counts equal, prose translated only, never code, commands, URLs, env vars or paths.
- **Global agent instructions** (`~/.dsh/AGENTS.md`, `$DSH_HOME`; `~/.agents/AGENTS.md`, `$DSH_AGENTS_HOME`) load
  before any project file; the image deliberately ships **no** default ([docs/tools.md](docs/tools.md#global-agent-instructions)).

## Repository map

| Path | Purpose |
|---|---|
| `Containerfile` | Image build: Debian slim base, Node 24 + pnpm, static `landlock-run`, image-owned rust/uv toolchain, podman/crun/Caddy/gh, baked agent CLI + diagnostics tools, source-built dsh (`/opt/deepseek-harness`), entrypoint |
| `container/` | `entrypoint.sh`, the `dsh-web` supervisor, `dsh-restart.sh`, `healthcheck.sh`, `proxy-auth.mts` + `proxy-auth-brand.mts` (the proxy login page and session check, TypeScript, a separate process), and `plugin/`: the single in-process adaptation point (launch token, hidden settings-document button, Plugins card; no build-time post-processing) |
| `tests/` | `smoke.sh` (**the only heavy gate**, fails closed), `validate-static.sh` (single-source light gate), `validate-docs.py`, `plugin-unit.mjs`, `proxy-auth-unit.mts`, the shared semver helpers |
| `.github/workflows/` | `ci.yml` (light gate + heavy admission), `smoke.yml` (**the only heavy gate**; never tags, pushes, comments, or writes the repository), `publish.yml` (`push: tags: ['dsh-v*']` is the **only** automatic release trigger; mirrors the same manifest list to Docker Hub with `DOCKER_PAT`; `workflow_dispatch` repairs or backfills), `upstream-tag.yml` (30-minute watcher), `maintenance.yml` |
| `docs/`, `examples/` | User-facing guides (English) and the Compose/Quadlet deployment examples; per-file roles in [docs/development.md](docs/development.md#directory-structure) |

**Never prune untagged image versions with `actions/delete-package-versions`**: a multi-arch image keeps
its per-platform and attestation manifests as untagged versions, so that action deletes them and leaves
every tagged index dangling (2026-11-23: 24 child manifests deleted, every `podman pull` returned
`manifest unknown`). `maintenance.yml` avoids it with the multi-arch-aware `dataaxiom/ghcr-cleanup-action`
and fails unless every remaining tag and child manifest resolves (`validate-static.sh` guards the option).

## Runtime invariants (understand before editing)

`container/entrypoint.sh` and then the `dsh-web` supervisor, in order:

1. Restore `HOME` from passwd (`USER 1000` is numeric, so Docker does not set it; npm/uv/cargo need it).
2. Keep the three-zone layout: the image owns the toolchain (dsh in `/opt/deepseek-harness`, uv/pnpm and the
   rustup proxies in `/usr/local/bin`, Rust in `/opt/rust`); `/home/dsh` holds only data (`~/.dsh`, no
   `DSH_HOME` override; scratch in `~/.dsh/tmp` via `TMPDIR`; cwd `$HOME`), and a volume can never shadow
   image-provided tools (PATH is image-first). The four user directories (`~/.local/bin`, `~/.cargo/bin`, `$PNPM_HOME/bin`) must lead the
   `PATH` in the same order in `Containerfile`'s `ENV PATH`, `entrypoint.sh` and `dsh-web.sh`; each
   layer adds its own system directories around them, so the strings differ by design. `DSH_TELEMETRY_MODE=DISABLED`
   is the entrypoint default (overridable), **OTel path only**: upstream still mounts `session-log-deepseek` with
   `enabled: true`, so never describe the image as "no data leaves the container" ([docs/security.md](docs/security.md)).
3. Parse `--port <N>`/`--port=<N>` (default 3080): integer in 1-65535, rejecting `0`/`3081`; `dsh-web` enforces
   the same range.
4. Prepare the in-container podman runtime: provision `XDG_RUNTIME_DIR` (`/run/user/<uid>`, `/tmp` fallback),
   without which rootless podman cannot start. Never set `_CONTAINERS_USERNS_CONFIGURED` (podman 5.x then skips
   user-namespace creation while its runtime still needs it, and every store-touching command panics on a nil
   pointer); `/etc/subuid`/`/etc/subgid` must carry the `dsh` range exactly **once** (duplicates make the kernel
   reject the overlapping mapping). `/etc/bash.bashrc` re-exports `XDG_RUNTIME_DIR` for **interactive** `docker
   exec` shells; host requirements (nested user namespaces, `/dev/fuse` + `/dev/net/tun`, unmasked `/proc`) are in
   [docs/in-container-podman.md](docs/in-container-podman.md).
5. Run the stack through `dsh-web`: `dsh web` on `127.0.0.1:$DSH_WEB_PORT` with the plugin overlay (`dsh
   --patch …/overlay.yml --profile web …`; launcher flags must precede the app's flags, so `--patch` and
   `--profile` stay first), then Caddy on `0.0.0.0:3081`, which **preserves the browser `Host`/`Origin`** and forwards
   to dsh without rewriting headers or injecting cookies. The plugin writes the launch token to
   `/tmp/dsh-caddy/launch-token`; `dsh-web` waits only for that file, then regenerates the Caddyfile and
   `caddy reload`s only when the token rotated (content change, not mtime; issue #12). The Caddyfile lives in
   `/tmp/dsh-caddy/Caddyfile` (mode 600; it holds the token, so failure paths must not print
   it). `dsh web` is restarted when it exits, the browser cookie survives (signing secret on the volume),
   `--no-open` is appended unless passed, and `dsh-restart` restarts it without restarting the container.
6. With `DSH_PROXY_USER` + `DSH_PROXY_PASSWORD` set (both or neither), `dsh-web` first starts
   `node /opt/dsh-container-proxy-auth/proxy-auth.mts` on `/tmp/dsh-caddy/proxy-auth.sock` and waits for its
   `/health`, then generates a Caddyfile that routes `/login` and `/logout` to it and puts every other path
   (except `/api/remote.mux`) behind `forward_auth`. A browser without a session is redirected to `/login`;
   `Authorization: Basic` still works. When that process is down Caddy answers **502** for every request that
   goes through the auth check (`/api/remote.mux` still reaches dsh, and a Host outside the allowlist is still
   403): never add an open fallback. It is proxy-layer code, not a `container/plugin/` plugin.

### Performance and compression invariants

- **Compression is Caddy's job, once**: the generated Caddyfile carries `encode zstd gzip` and the main
  reverse_proxy removes `Accept-Encoding` upstream (`header_up -Accept-Encoding`), so dsh returns identity
  bytes and its single Node event loop does not compress 11 MB bundles. The only other `header_up` lines are
  the auth branch's `X-Forwarded-Proto` preservation. Do not add/remove header_up lines casually; smoke
  asserts zstd/gzip negotiation and the header_up allowlist. Never make the image rewrite or post-process
  upstream client artifacts (the contract and simplification triggers live in
  [docs/upstream-contract.md](docs/upstream-contract.md)).
- **Cache header replacement, not append**: `/assets/*` is served by dsh with `Cache-Control: no-cache`;
  the Caddyfile's dedicated reverse_proxy for `@assets` uses `header_down Cache-Control
  "public, max-age=31536000, immutable"` so the upstream value is replaced. A plain `header @assets` adds
  a second Cache-Control line and the combined `no-cache` makes browsers revalidate every asset on each
  navigation; smoke asserts exactly one Cache-Control line on the asset.
- **Frontend long tasks are upstream client rendering, not the proxy**: on 0.3.0-rc.4 a cold boot blocks
  the main thread ≈0.8 s, a warm reload ≈0.33 s, and opening a loaded 500-message session ≈0.6–0.9 s on both
  loopback and public nginx paths; WebSocket pings stay at 2 s. The measured baseline, mitigations
  (compact work details, session hygiene, one tab), and the Playwright/CPU-profile recipe are in
  [docs/troubleshooting.md](docs/troubleshooting.md) and
  [docs/development.md](docs/development.md#measuring-frontend-performance). Re-measure when upstream tags
  change; do not patch upstream bundles to hide it.

### Hard constraints from upstream dsh (do not fight these)

- **Upstream dsh (tags and `master`) rejects `--host 0.0.0.0`** (intentional safety design): dsh always
  listens on `127.0.0.1` here, and the Caddy proxy is the exposure mechanism.
- **The `/api` browser-trust fence checks headers only** (`Host`/`Origin`/`sec-fetch-site`), never the TCP
  source address: Caddy **preserves** the browser `Host`/`Origin` and rejects any Host not named through
  `--trusted-host` with `403`. Never present this as "secure by default"; the proxy login page is the recommended control.
- **The settings-document affordance is gated on the page authority**: the browser creates its controller only
  when `$host.isLoopback` is true, and the plugin hides the button everywhere by wrapping
  `settingsController.describe` so `settings/describe` reports `hasDocument: false`. The change needs no
  client code, no download endpoint, and no `settings-controller` row override, and it modifies no upstream
  build artifact.
- dsh's agent workspace is the process cwd, so the entrypoint must `cd "$HOME"` (or the configured test dir).

Contract and enforcement points: [docs/upstream-contract.md](docs/upstream-contract.md); when an item changes,
follow its [update protocol](docs/upstream-contract.md#update-protocol) (document + `container/*.sh` + smoke).

## Release identity and version policy

- **Identity lives in the tag name, and nowhere else**: the watcher creates the tag at the tip of `main`
  (`git tag "$upstream_tag" "$main_sha"`), named identically to the upstream tag and only when newer than this
  repository's newest; a `backfill=true` dispatch creates a missing older tag at the dispatched `main`
  commit only after smoke passes. `publish.yml` passes `DSH_TAG`/`BUILD_VERSION` from the guard's resolved
  `tag`, so the `Containerfile` checks out that exact tag and provenance/OCI label carry it (never the
  literal `latest`); `tests/smoke.sh --expect-dsh-tag` asserts that chain before anything is merged.
- **The commit carries no identity, and neither does the build**: two tags may point at the same commit (each
  publish builds from its own `DSH_TAG` and merges under its own `:<tag>`, so concurrent publishes race safely);
  the watcher tags only the newest upstream tag; intermediate tags in the same window get their own tracker
  issues for explicit latest-safe backfill (`publish.yml` with `backfill=true`) and stay open until the tag has
  a Release (a bounded recent-window check keeps already-skipped tags visible after the newest release).
- **Version policy: build upstream's newest tag and let `tests/smoke.sh` decide.** There is deliberately no
  version floor; `tests/semver.mjs` is the only tag ordering (shared by the `latest` default, the watcher and the
  publish guard), so a contract break is a smoke red with a diagnostic. Backfilled older tags pass the same
  smoke gate; other older tags are unverified: `dsh-v0.2.1-alpha.1`/`alpha.2` lose settings over non-loopback
  access (no `__DSH_TRANSPORT__` row injected).
- **`latest` follows semver, not publish time**: `:latest` and the GitHub Release "Latest" move only when the
  published tag is the semver-newest `dsh-v*`; a repair or backfill of an older tag leaves both untouched, and
  `publish.yml` asserts that for `:latest`, the merged manifest, and the Release.
- **GHCR is canonical; Docker Hub mirrors the same manifest list**: `publish.yml` merges the
  smoke-tested platform digests into GHCR first, then pushes those same digests to
  `docker.io/niyueee/dsh-container` with `DOCKER_PAT` and asserts the per-platform digests match. The
  guard fails before building when `DOCKER_PAT` is missing; Docker Hub creates the repository on the
  first push with the namespace's default privacy; `maintenance.yml` prunes GHCR only.
- One accepted ambiguity: the `:<commit-sha>` alias comes from the release commit, so releases from the same
  commit share it and the newer one takes it. Do not redesign the alias without a user decision.

Image tags, gates, repair/backfill dispatch, release notes: [docs/releasing.md](docs/releasing.md).

## Push & release discipline

- **Never push.** The agent works in the local working tree only; pushing branches, tags, or main is
  **not allowed** without an explicit user instruction for that push.
- **Never tag or release on your own.** Creating/moving git tags and triggering release pipeline runs (publish
  builds, GitHub Releases) are user-only actions: the user decides when and how; a change is reported as local commits.
- Before implementing a user-facing change, **present the approach first** (what will change, why, its cost)
  and wait for approval. Do not research-and-build-and-ship in one pass.

## Conventions

- **Runtime user is fixed** to `dsh` (uid 1000), and build steps may use `/home/dsh` directly. **Layer defaults are
  fixed, not configurable surface**: `~/.dsh`, `TMPDIR=~/.dsh/tmp`, cwd `$HOME`, and the writable user areas
  (`~/.cargo`, `~/.local/bin`, `~/.local/share/pnpm`); do not turn these into entrypoint configuration variables,
  and never upgrade tools by mutating the volume; the image owns the toolchain.
- **In-image toolchain versions float on purpose. Do not pin them.** Do not add `pkg=version` pins, a Node patch
  pin, a `yq==` constraint, installer checksums, or a Dependabot `docker` entry as "hardening", and do not describe
  builds as bit-reproducible (rebuilds are not). Keep the three deliberate image-build pins: `DSH_TAG` (release
  identity), action commit SHAs, and the actionlint/zizmor image digests; `BASE_IMAGE`/`RUST_TOOLCHAIN`/`UV_VERSION`
  stay one-off build args, not CI surface ([docs/build.md](docs/build.md#toolchain-versions-float-by-design)).
  The one pin outside the image is the light gate's `typescript` + `@types/node` pair in
  `tests/validate-static.sh`: it must not drift with a registry release, it never enters the image, and it is the
  reason a first `just lint` needs the npm registry.
- **The proxy login page follows upstream, not taste.** `container/proxy-auth.mts` is TypeScript with no
  hand-written framework: the page is server-rendered HTML with inline CSS, like upstream's own pre-login pages
  (`remote-connection/src/login-page.ts`, `anonymous/`), the CSS uses upstream's `--dsw-*` tokens with their real
  values from `ui-theme`, the checkbox rules come from `ui-primitives`, and the wordmark is copied verbatim from
  `ui-primitives/BrandWordmark.tsx`. Do not invent a logo, a slogan, or new colors; copy upstream.
- **`dsh` has passwordless sudo** (`%sudo ALL=(ALL) NOPASSWD:ALL`): uid 1000 can reach root, so treat the
  container root as reachable by the agent.
- **podman serves in-container rootless work**: subuid/subgid carry the `dsh` range exactly once per file, with
  `crun`, an entrypoint-provisioned `XDG_RUNTIME_DIR`, a `containers.conf` preset (`slirp4netns`, `default_sysctls`
  emptied), and a `storage.conf` that **must spell out all four keys** (`driver`, `graphroot`, `runroot`,
  `mount_program`); podman applies compiled-in defaults only while the file is *absent*, so a missing key becomes
  a failure once it exists. Never set `_CONTAINERS_USERNS_CONFIGURED` anywhere, and **nested containers never
  enforce cgroup resource limits** (`--memory`/`--cpus` are silently ignored): the relay workaround was measured
  and reverted (`EBUSY` breaks `docker exec` and the healthcheck), so do not re-attempt it, and do not let the
  docs promise `podman run` always works here ([docs/in-container-podman.md](docs/in-container-podman.md)).
- **Ports**: the exposed port is `3081`; `127.0.0.1:3080` is dsh's internal port only; keep them distinct
  everywhere. The proxy binds `0.0.0.0:3081` because it differs from dsh's port; do not reintroduce container-IP
  binding tricks. The examples publish host loopback (`127.0.0.1:3081:3081`); LAN/public exposure is explicit.
- **Remote access is proxy-only**: Caddy is the only exposure path. Do not add host-trust bypasses or reintroduce
  Host/Origin rewriting; the proxy login page (`DSH_PROXY_USER` + `DSH_PROXY_PASSWORD`, set together or the supervisor
  refuses to start) is the access control, external authorities are named by `DSH_TRUSTED_HOST` or derived from
  `DSH_PUBLIC_URL`, and Caddy's Host allowlist rejects everything else. The credentials stay out of the Caddyfile,
  the session secret lives in `$DSH_HOME/container-proxy-auth/secret` (0600), and failed logins are delayed and
  budgeted rather than locked out. DeepSeek account sign-in still requires a
  loopback browser origin (SSH tunnel), so do not promise otherwise; [docs/remote-access.md](docs/remote-access.md).
- **Keep examples and docs in sync with code.** Changing ports, env vars, defaults, or entrypoint behavior
  requires updating `container/entrypoint.sh` header, `Containerfile` comments, `examples/compose.yaml` +
  `examples/dsh.container`, `README.md` + `README.zh.md`, `docs/deployment.md`, `docs/security.md`, `tests/smoke.sh`.
- Code comments are Chinese (`Containerfile`, `container/`); docs are English; commits use `feat:`/`fix:`/`docs:`/`ci:`.

## Build, test and common tasks

```sh
just build / debug / restart-dsh   # local image, foreground run, in-container dsh restart
just test IMAGE TAG [PLATFORM]     # smoke-test a built image (needs its build tag and platform)
just lint / lint-workflows         # tests/validate-static.sh --no-runtime / actionlint + zizmor
```

`just lint` runs the same gate as CI minus the docker/systemd-only compose/quadlet checks and needs `shellcheck`
locally plus, on the first run, the npm registry for the TypeScript pair (both fail loudly). Releasing is tag-driven: a `dsh-v*` push is the automatic path, and `workflow_dispatch` repairs an existing tag or backfills a missed one; see [docs/releasing.md](docs/releasing.md).

## Validation checklist before committing

1. `just lint` (`tests/validate-static.sh --no-runtime`): shell syntax, `shellcheck`, plugin contract + JS syntax,
   proxy auth strict type-check (`tsc`, `tsconfig.json`) and unit test,
   docs links/images/parity, removed auto-update remnants (CI runs it without `--no-runtime`, adding compose/quadlet).
   `shellcheck --severity=warning` must be zero output; annotate a false positive with `# shellcheck disable=`.
2. `just lint-workflows`: actionlint and zizmor must both be zero output. Do not silence workflow errors; use
   env indirection for untrusted `${{ ... }}` values instead of inline interpolation.
3. Examples parse (`docker compose -f examples/compose.yaml config --quiet`, or podman-compose);
   `python3 tests/validate-docs.py parity` for README/README.zh.
4. `just --list` parses with both the podman and docker branches in mind; Docker-only hosts must not get podman-only flags.
5. If you changed networking/trust behavior, verify end to end in a container: the first visit without a cookie must
   be **302** to `/?token=...` (matching `dsh web`'s printed token), following it must set an `HttpOnly;
   SameSite=Strict` cookie and return **200**, `POST /api/settings/describe` must return **200 with the cookie and
   401 without it**, a `Host` outside the allowlist and a foreign `Origin` must return **403**, a trusted Host must
   return 200. With access control set, the same flow must redirect a browser to `/login`, return **401 without a
   session** (with no `WWW-Authenticate`), succeed after the form login and also with `curl -u`,
   `/api/remote.mux` must still answer `101` with only the cookie, setting one auth variable must exit nonzero, and
   one container with `HTTP_PROXY`/`NODE_USE_ENV_PROXY=1` must prove the `--noproxy` probes. Always test in the built image.
6. If you touched the container-adapt plugin (the `Config` field, the client half, the overlay), run
   `node tests/plugin-unit.mjs`, and in the built image the smoke assertions: no `__DSH_TRANSPORT__` row and the
   `@dsh-container/adapt` boot row in the served index, the Plugins card and project link rendering (headless
   browser; [docs/development.md](docs/development.md#verifying-a-plugin-change-in-a-headless-browser)), the
   plugin's `ctx.logger` line in the container log, and no inline image ≥ 100 KiB in the combined bundle.
7. If you touched `container/proxy-auth.mts` or the access-control branch of `dsh-web.sh`, run
   `just lint` (it type-checks and runs `tests/proxy-auth-unit.mts`), and in the built image the smoke `auth.login` assertions: `/login` 200 with
   the three form fields and a CSP, a wrong password sets no cookie, a correct one sets an `HttpOnly;
   SameSite=Lax; Path=/` cookie, no response carries `WWW-Authenticate`, an off-site `next` lands on `/`, `curl -u`
   still works, and killing the auth process makes every request that goes through the auth check **502** until the
   supervisor restarts it (`/api/remote.mux` keeps its own dsh session check); cross-site `POST /login` and
   `/logout` are refused (`403`), and a cookie-less `POST /logout` clears nothing.
8. Full gate: `just test IMAGE TAG [PLATFORM]` wraps `tests/smoke.sh` (needs the image's build tag and platform).
