# Troubleshooting

Symptom-first answers for the problems that come up while running this image.

**Permission errors when writing to `/home/dsh`**
If you replace the named `dsh-home` volume with a host bind mount at `/home/dsh`, that host
directory must be owned by uid 1000: `sudo chown -R 1000:1000 <host-home-dir>`. The default named
volume handles ownership automatically.

**Port 3081 already in use**
The exposed port is `3081` (Caddy proxy → dsh's `127.0.0.1:3080` inside the container). Change
the host-side mapping instead: compose `ports: ["4081:3081"]`, quadlet `PublishPort=4081:3081`,
then use the new port. To move dsh's internal port, pass `command: ["--port", "8080"]` /
`Exec=--port 8080`; the proxy follows automatically. The entrypoint accepts an internal port in
`1-65535` and rejects `--port 3081` (proxy conflict), `--port 0` (the proxy needs a fixed internal
port), a missing value, and non-numeric or out-of-range values.

**Container exits with "DSH_PROXY_USER and DSH_PROXY_PASSWORD must be set together"**
Basic auth is enabled only when both variables are set. The supervisor (`dsh-web`) refuses to start
when just one is present, instead of silently leaving the proxy unauthenticated. Set both or remove both.

**Browser shows "dsh web authentication required"**
The first visit without a `dsh-auth-*` cookie should be redirected to `/?token=...`; if you see the
401 page instead, the launch-token write failed or the redirect was not applied: check
`docker compose logs dsh | grep -E 'dsh-web|dsh-container-adapt'` (or `journalctl -u dsh.service`
for Quadlet) for `launch token` errors, and confirm `/tmp/dsh-caddy/launch-token` exists inside the
container. The message is expected when hitting dsh's internal port `3080` directly (not published;
it is loopback-only inside the container). A stale cookie from an old image can also produce 401;
clear the site's cookies once, then reload.

**Account sign-in (the "Sign in" button) fails over a domain or LAN address**
Expected. Upstream only accepts a loopback browser origin for the OAuth callback
(`http://localhost:<port>` / `http://127.0.0.1:<port>` / `http://[::1]:<port>`), so `https://…`,
a LAN IP or a path-based proxy is rejected before the platform is contacted, typically a tab that
opens and stays on `about:blank`. Sign in from `http://localhost:3081` through an SSH tunnel
instead (`ssh -L 3081:127.0.0.1:3081 user@your-host`); see
[DeepSeek account sign-in](#deepseek-account-sign-in-only-works-from-a-loopback-browser-origin).
`DSH_PUBLIC_URL` does not change this: it is advertisement only, not an origin override. This
affects account features (balance, bonuses) only; an API key on the Models page works over any
exposure mode.

**How do I update dsh inside a running container?**
dsh is built into the image and immutable at runtime. Pull/run the image that is tagged with the
desired upstream dsh tag (`dsh-v*`), then recreate the container. `dsh-restart` only restarts the
current dsh web process; it does not change the dsh version.

**Remote access fails with `transport failure for /api/...: HTTP 403`**
The `/api` browser-trust fence is now real: it rejects a `Host` that is neither loopback nor in
dsh's trusted list. Set `DSH_PUBLIC_URL` to the browser-facing URL (the image derives the authority)
or add the authority to `DSH_TRUSTED_HOST`; Caddy's Host allowlist uses the same list. If the
settings page shows `settings are unavailable in this browser`, check the authority again; the
image does not inject `__DSH_TRANSPORT__` or rewrite the index body.

**Podman rootless + bind mounts**
If you bind-mount a host directory at `/home/dsh`, make sure it is owned by your uid and
readable by the container; keep the `:Z` label with SELinux.

**Quadlet: `converting "dsh.container": unsupported key 'AppArmor' in group 'Container'`**
The native `AppArmor=` Quadlet key only exists in podman ≥ 5.8 (the image ships 5.4.x). Use
`PodmanArgs=--security-opt apparmor=unconfined` instead, or drop the line on hosts without
AppArmor. Regenerate after editing with `systemctl daemon-reload`.

**Quadlet: `Failed to resolve unit specifiers in 'DSH_PROXY_PASSWORD=…': Invalid slot`**
The generated unit is a systemd unit, and systemd expands `%` there. A password containing a
percent sign (e.g. a URL-encoded `%7b`) breaks unit loading. Write the value with a doubled sign
(`%%`) in the Quadlet file; systemd turns it back into one `%` for the container.

**UI loads but event streams fail with 502 after an image upgrade**
The browser was holding a cached, pre-upgrade frontend that still calls WebSocket endpoints the
new dsh no longer serves. This image's Caddy proxy marks both index entries (`/` and
`/index.html`) `Cache-Control: no-store`,
so fresh loads always fetch the matching frontend; if you upgraded from an older image (or an
outer proxy cached the page), do one hard refresh (Ctrl+F5) or clear site data for the UI origin.
Confirm the running dsh version with `docker exec dsh dsh --version`.

**dsh web exits with `cannot resolve profile bundle "..."`**
A failed or partial plugin install can leave a bundle listed in
`/home/dsh/.dsh/profiles/<profile>/package.json` (`dsh.profile.bundles`) that no dsh
installation can resolve, for example a package that was never actually published. dsh refuses
to boot while that entry exists, and because the profile lives on the persisted `/home/dsh`
volume the failure survives image upgrades and `dsh-restart`. Remove the unresolvable entry from
the `dsh.profile.bundles` list (keep the default `@deepseek-ai/dsh-base` /
`@deepseek-ai/dsh-web-app` entries for the `web` profile; back the file up first), then run
`dsh-restart`. The entrypoint does not rewrite profile manifests automatically. User data on the
volume is never modified behind your back.

**Some animations look static**
dsh honours the OS/browser `prefers-reduced-motion` preference (85 stylesheets gate animation on
it): under `reduce` the running indicator falls back to a still icon, the run shimmer disappears,
most panel/dialog transitions become instant, and JS-driven animations render their end state. This
is upstream accessibility behaviour, not a proxy or container effect. A *stable* subset of
animations being static points here, whereas streams that freeze mid-run and recover after a reload
point at the proxy path instead (see "External reverse proxy with TLS (WAN)"). Chromium browsers
expose no setting for it: on Windows the value mirrors the system "Animation effects" toggle
(`SPI_GETCLIENTAREAANIMATION`), so Edge reports `reduce` whenever that is off. Remote Desktop
sessions commonly are. Confirm with `matchMedia('(prefers-reduced-motion: reduce)').matches`; the
other sources are DevTools' *Emulate CSS media feature prefers-reduced-motion* and a
`--force-prefers-reduced-motion` launch flag (`edge://version` prints the command line).

**Remote access feels slow**
The proxy is not the bottleneck: WebSocket streams pass through unchanged and dsh's 2 s heartbeat
arrives with a constant 2001 ms gap (verified through Caddy 2.6 and through an nginx front-end
configured as above). Transfer size dominates, and this image shrinks it at build time: a cold page
load measured in a headless browser is **≈1.6 MiB on the wire**, against ≈5.8 MiB for upstream's
unprocessed payload (the client-plugin combos alone: 1187 KiB vs 5394 KiB). Three post-processing
steps run after `pnpm run build:official`: images inlined at ≥ 100 KiB are extracted to
`/container-assets/<content-hash>`, the client bundles are minified with esbuild (whitespace and
syntax only; see below), and the `.dsh-build` record is refreshed to match. The largest remaining
request is the combined client-plugin bundle `plugins/??…` at **≈1.0 MiB gzip (≈3.6 MiB raw, 57
modules)**, down from 5.06 MiB gzip (10.0 MiB raw); on a rate-limited 2 Mbit/s path that request
drops from ≈21 s to ≈4.2 s.

The minifier deliberately stops short of renaming identifiers. dsh concatenates several client
artifacts into **one response** (`plugins/??a/client.js,b/client.js…`) and the browser evaluates
that as a single script, so every artifact's top-level declarations share one scope while the
per-module factories run later. With identifiers renamed, a module body can call a *different*
file's same-named helper and the whole client fails to boot (measured: 58 of 65 entries failed to
activate with `--minify`, zero with `--minify-whitespace --minify-syntax`). Keeping upstream's
identifiers costs ≈0.1 MiB gzip on this bundle and keeps the boot deterministic.

Caching decides whether a repeat visit is nearly free or pays again:

- `/` and `/index.html` are `no-store`: the index is the dynamic boot manifest.
- The combined bundle and the plugin chunks carry `immutable` plus a `rev` derived from each
  artifact's mtime/ctime/size, so an image upgrade, or even a metadata-only rewrite of those
  files, invalidates them and the browser re-downloads the bundle.
- The Vite-hashed `/assets/*` tree gets no cache header from dsh itself; this image's proxy adds
  `Cache-Control: public, max-age=31536000, immutable`, so a repeat navigation re-fetches only the
  index (≈6 KiB gzip) instead of ~475 KiB of shell assets.
- The extracted images (≈3.7 MiB in total) live under `/container-assets/*` (served by the
  container-adapt plugin, not by Caddy's `/assets/*` rule) and are requested only when the
  account-onboarding screen that uses them opens; they are `immutable` from then on.

Server-side, dsh re-gzips the combined bundle on every request (there is no compressed-output
cache): ≈0.2 s of CPU per cold request on a 20-core host before post-processing, proportionally
less at the smaller payload; upstream's unminified JavaScript also costs the client more parse time
than the minified output shipped here. With basic auth enabled, Caddy caches a verified credential,
so steady-state requests cost ~2-3 ms. The first request after a Caddy restart or cache expiry
pays one full bcrypt verification (measured **1.47 s** at the default cost 14, longer on a slow
host), which is why opening the UI can stall for a second or two right after startup. For anything
beyond the LAN, put an authenticated TLS reverse proxy in front.

`/api/remote.mux` (the WebSocket upgrade) is deliberately exempt from basic auth: browsers do not
reliably attach `Authorization` to WebSocket handshakes. It is authenticated by the browser's
`SameSite=Strict` session cookie, so enable basic auth without breaking live agent output. If the
WebSocket returns `401`, the browser has no valid session cookie (log in again); if it returns
`403`, the Host is not in the allowlist or the Origin is not the request authority.
