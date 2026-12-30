# Development

## Directory structure

```
AGENTS.md                # guidelines for agents working on this repo
Containerfile            # image build (Debian slim + node/pnpm + rust/uv + podman/crun/caddy/gh + baked agent CLI tools + source-built dsh + entrypoint)
tsconfig.json            # strict TypeScript config for container/proxy-auth*.mts + tests/proxy-auth-unit.mts
container/
  entrypoint.sh          # entrypoint: HOME restoration, rustup-home ownership self-heal, XDG_RUNTIME_DIR provisioning, --port parsing, then exec dsh-web
  dsh-web.sh             # stack supervisor: starts dsh web with the container-adapt plugin overlay, waits for/reconciles the launch token, runs the Caddy proxy with login redirect, auto-restarts both
  dsh-restart.sh         # restart dsh web inside the container, installed as /usr/local/bin/dsh-restart
  healthcheck.sh         # container HEALTHCHECK: dsh web + Caddy expected unauthenticated statuses, installed as /usr/local/bin/healthcheck
  proxy-auth.mts         # proxy login page and session check (TypeScript, run by node), installed as /opt/dsh-container-proxy-auth/proxy-auth.mts: a separate process on a unix socket, asked by Caddy's forward_auth when DSH_PROXY_USER + DSH_PROXY_PASSWORD are set
  proxy-auth-brand.mts   # the upstream wordmark and check icon, copied verbatim from ui-primitives (path data unchanged); imported by proxy-auth.mts
  plugin/                # container-adapt plugin at /opt/dsh-container-plugin: host half (launch-token writer, settings-document button hide) and client half (built-in Plugins page card); lib/assets holds the README product mark
examples/
  compose.yaml           # Docker Compose example (pulls the image)
  dsh.container          # systemd Quadlet example (pulls the image)
tests/
  smoke.sh               # the heavy gate: end-to-end image test, writes smoke-diagnostic.{json,md} (also `just test`)
  plugin-unit.mjs        # container-adapt plugin contract (launch token, Config, logger, client card execution)
  proxy-auth-unit.mts    # proxy auth contract on a temporary unix socket (login page, sessions, Basic, next validation, throttling)
  validate-static.sh     # single-source light gate (shellcheck, plugin, proxy-auth type-check + unit test, docs, compose/quadlet) used by CI + publish + just lint; provisions typescript/@types/node on first run
  validate-workflows.sh  # actionlint + zizmor in digest-pinned containers
  validate-docs.py       # doc link/image resolution + README/README.zh parity
  semver.mjs             # shared semver key for dsh-v* tags
  newest-upstream.mjs    # newest dsh-v* tag from stdin (shared key; the Containerfile's `latest` default)
  newest-tag.mjs         # semver-aware "is this the newest dsh-v* tag" helper (publish downgrade guard)
  compare-tags.mjs       # upstream-vs-this-repo tag comparison (newest + skipped tags) for the watcher and CI
docs/
  deployment.md          # deployment guide (configuration, Compose, Quadlet, updates, offline)
  remote-access.md       # exposure modes, TLS reverse proxies, account sign-in
  tools.md               # built-in tools, persistent installs, global agent instructions
  in-container-podman.md # nested rootless podman and host requirements
  troubleshooting.md     # symptom-first FAQ
  security.md            # security notes
  build.md               # build configuration & version policy
  releasing.md           # image tags, publishing & release automation
  upstream-contract.md   # the upstream contract and its behavioral enforcement points
  development.md         # this file
  images/                # README preview images (proxy login page, plugin card)
justfile                 # build / debug / restart / test / lint recipes
.github/
  dependabot.yml         # Dependabot: weekly github-actions updates only (moving base image is intentional)
.github/workflows/
  ci.yml                 # light gate (static, cached TypeScript toolchain) on push/PR; heavy gate on main when the diff hits the runtime surface
  smoke.yml              # the only heavy gate: builds/pulls both architectures and runs tests/smoke.sh
  publish.yml            # tag-triggered publish: guard -> light -> build matrix (both arches by digest) -> digest refs -> smoke -> GHCR merge -> Docker Hub mirror -> Release; plus manual repair (existing tag) and latest-safe backfill dispatches
  upstream-tag.yml       # 30-min watcher: reports skipped tags + publish health, opens the tracker issue and pushes the tag (RELEASE_PAT)
  maintenance.yml        # weekly cache + multi-arch-aware image version cleanup, then a resolve check
  pat-trigger-probe.yml  # on-demand verification that RELEASE_PAT's push triggers workflows
```

Required repository secrets: `DOCKER_PAT` for the Docker Hub mirror in `publish.yml` (the guard fails
early when it is absent), and `RELEASE_PAT` for the watcher's tag push.

The login previews in the README, `docs/images/proxy-login-light.png` and
`docs/images/proxy-login-dark.png`, are 860x920 crops of a 720x640 viewport at 2x, captured from
`/login` with the English copy in light and dark mode. Re-capture both after changing
`container/proxy-auth.mts` or its brand assets, using the Playwright Chromium setup from
[Verifying a plugin change in a headless browser](#verifying-a-plugin-change-in-a-headless-browser).
`docs/images/container-adapt-plugin.png` is a 2340x1060 crop of the Plugins page at 2x, rendered
from an isolated instance with a clean home and the English locale, loading the current
`container/plugin` source through the overlay. This matters because the plugin baked into an older
image still shows the previous card and default icon. The crop drops the workspace and session
sidebar.

## Validation checklist

Run before committing (the CI runs the same checks):

```sh
just lint                     # tests/validate-static.sh --no-runtime (shellcheck, plugin, proxy-auth tsc + unit test, docs; first run needs npm)
tests/validate-static.sh      # full CI static gate (adds compose/quadlet; needs docker + sudo/systemd)
just --list                    # justfile parses
```

## Verifying a plugin change in a headless browser

The container-adapt plugin has a host half (launch token, `settings/describe` wrap) and a client
half (the Plugins page card). `tests/plugin-unit.mjs` executes the client bundle against stubs, but
the card only proves itself once the real page boots, and dsh serves the client artifacts
concatenated into a single response, so a static check cannot replace a browser. Upstream carries
Playwright as a devDependency of `packages/experimental/inspector`, so the browser engine comes from
the install itself, while Chromium's system libraries do not, and `--with-deps` can only add them
with root. Run an isolated second instance so the live one keeps serving:

```sh
# isolated instance: own HOME/DSH_HOME, own launch-token directory via the overlay's
# `config.runtimeDir`, never the live /tmp/dsh-caddy. Run from the repository root and
# mount the working-tree plugin, not the /opt/dsh-container-plugin copy baked into the
# image, so source changes are what the browser sees.
PLUGIN="$(pwd)/container/plugin/index.js"
cat > /tmp/plugin-test-overlay.yml <<YAML
- insert:
    - id: dsh-container-adapt
      name: $PLUGIN
      config:
        runtimeDir: /tmp/dsh-plugin-test
YAML
HOME=/tmp/dsh-plugin-home DSH_HOME=/tmp/dsh-plugin-home/.dsh \
  node /opt/deepseek-harness/apps/cli/lib/bin.js --patch /tmp/plugin-test-overlay.yml \
  --profile web --port 3092 --no-open

# browser: the Playwright already vendored in the install. Resolve the version instead of pinning
# it, because the store directory changes whenever upstream bumps the devDependency. Two constraints
# come from this image: the system libraries are missing, so `--with-deps` needs the NOPASSWD sudo
# the image grants; and `~/.cache` is the data volume, so download to /tmp instead. Point every
# later Playwright run at the same directory or it looks under ~/.cache again.
PW=$(ls -d /opt/deepseek-harness/node_modules/.pnpm/playwright@*/node_modules/playwright | head -1)
sudo env PLAYWRIGHT_BROWSERS_PATH=/tmp/ms-playwright node "$PW/cli.js" install --with-deps chromium
```

Both halves are disposable: `apt` writes the libraries to the container's writable layer and the
browsers land in `/tmp`, so a recreated container has neither (re-run the command). Without `sudo`,
`--with-deps` skips the apt step, Chromium downloads anyway, and every launch then dies on
`libatk-1.0.so.0`, the failure mode that leaves hundreds of megabytes of unusable browser cache
behind.

What must hold: zero console/page errors, every `__DSH_BOOT__.entries` entry activated (a partial
boot logs `web boot: N entries did not activate`), the Plugins page showing the "Container
adaptation" card and its detail page with the project link, and the settings panel opening without
the "Open config file" action (the plugin reports `hasDocument:false`; no `__DSH_TRANSPORT__` row is
injected). With `DSH_PROXY_USER`/`DSH_PROXY_PASSWORD` set on that instance, also open `/login`: the
page renders in the browser's light or dark scheme, a wrong password shows the error line, and a
correct one lands back on the address that was requested.

## Measuring frontend performance

Measure the proxy and the browser separately before changing either layer. The proxy path is
checked with `curl` and a raw WebSocket: the upgrade must answer `101` and dsh's ping must arrive
every 2 s; `Accept-Encoding: zstd` and `Accept-Encoding: gzip` on a static asset must produce the
matching `Content-Encoding` (the generated Caddyfile strips `Accept-Encoding` upstream and
compresses itself; apart from the auth branch's `X-Forwarded-Proto` this is the only `header_up`
allowed there).

For the client, use the Playwright Chromium from the plugin-check section above (`PLAYWRIGHT_BROWSERS_PATH=/tmp/ms-playwright`).
Log in, install a `PerformanceObserver({ type: 'longtask', buffered: true })` via
`context.addInitScript`, and optionally record a CPU profile with CDP `Profiler.start` / `stop`
around navigation or a click. Measure cold load (fresh context), warm reload (same context), and
opening a session from the sidebar. On 0.3.0-rc.4 with a 20-core host the same numbers appear on
loopback and through nginx: ≈0.84 s cold-boot long task, ≈0.33 s warm reload, ≈0.6–0.9 s when
opening a session with a loaded 500-message history; the streaming tail can add ~100 ms tasks.
These are all client-side upstream rendering, not Caddy/auth/nginx.

Do not treat those numbers as fixed: upstream adds client plugins between tags. Re-measure when
the numbers in `docs/troubleshooting.md` or `docs/deployment.md` are updated, and do not post-process
upstream bundle bytes to make the profile look better. The measured baseline and practical mitigations
(compact work details, session hygiene) live in
[troubleshooting.md](troubleshooting.md#the-ui-sometimes-stutters-or-freezes); the smoke gate
asserts the proxy half (zstd/gzip negotiation, immutable assets, no header rewriting).

## CI lanes

Two gates, defined once each and reused everywhere:

- light (`ci.yml` / `light`): `tests/validate-static.sh` + `tests/validate-workflows.sh`. Runs on
  every push to `main`, every pull request, and as part of every publish. It never builds an image.
- heavy (`smoke.yml`): builds or pulls both architectures and runs `tests/smoke.sh` on each. Runs on
  `main` pushes only when the diff touches the runtime surface (`Containerfile`, `container/**`,
  `tests/smoke.sh`, `tests/semver.mjs`, `tests/newest-upstream.mjs`, `.github/workflows/smoke.yml`),
  and on every publish. A diff that cannot be computed forces the heavy gate; PRs never run it. The workflow validates that the two image
  inputs are both empty (build) or both immutable `@sha256:` references (pull) before any runner
  starts building; there is no single-architecture mode.

All workflows pin `ubuntu-24.04` (arm64: `ubuntu-24.04-arm`) instead of `ubuntu-latest`, so a
release gate cannot change operating system under an in-flight release while GitHub migrates the
`ubuntu-latest` label.
