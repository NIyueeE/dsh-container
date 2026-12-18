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
Access control is enabled only when both variables are set. The supervisor (`dsh-web`) refuses to
start when just one is present, instead of silently leaving the proxy unauthenticated. Set both or
remove both.

**Every request returns 502 after enabling access control**
The proxy-auth service is down, and Caddy fails closed while it is: there is no open fallback.
(The one path that skips the check, `/api/remote.mux`, still answers `401` without dsh's own
cookie, and a Host outside the allowlist still gets `403`.) `dsh-web` restarts the service within
about two seconds, and the container HEALTHCHECK reports unhealthy while it stays down. If it keeps
exiting, the container log carries the `[proxy-auth]` line (an unreadable session secret, for
example).

**The login page says "Too many sign-in attempts in progress"**
Either the global budget of 60 failed sign-ins per minute is used up, or four sign-ins are being
checked at once (the derivation concurrency cap). Both answer `429`; the budget case clears when
the one-minute window rolls over (the right password is refused until then, too), and the
concurrency case clears as soon as a check finishes. Per-source delay tops out at 5 s and never
locks anyone out permanently; the source is the address Caddy sees, so through a published
container port or an outer reverse proxy users often share a gateway/proxy address and the global
budget is the meaningful limit. The container log records every failed attempt with its source
address.

**Signing out, and allowed usernames**
Sign out by sending `POST /logout` while the request carries the `dsh-proxy-session` cookie (a GET
is refused with `405`); it clears the cookie and redirects to `/login`. A request without that
cookie clears nothing, and cross-site POSTs are refused with `403` for both `/login` and
`/logout`. `DSH_PROXY_USER` may only contain `[A-Za-z0-9_.@-]`; the supervisor refuses to start
otherwise. A password shorter than 20 characters logs a startup warning.

**Browser shows "dsh web authentication required"**
The first visit without a `dsh-auth-*` cookie should redirect to `/?token=...`. If you see the 401
page instead, either the launch-token write failed or the redirect was not applied. Check
`docker compose logs dsh | grep -E 'dsh-web|dsh-container-adapt'` (or `journalctl -u dsh.service`
for Quadlet) for `launch token` errors, and confirm `/tmp/dsh-caddy/launch-token` exists inside the
container. The message is expected when dsh's internal port `3080` is hit directly: it is not
published and is loopback-only inside the container. A stale cookie from an old image can produce
401 as well. Clear the site's cookies once, then reload.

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
The `/api` browser-trust fence rejects any `Host` that is neither loopback nor in dsh's trusted
list. Set `DSH_PUBLIC_URL` to the browser-facing URL (the image derives the authority) or add the
authority to `DSH_TRUSTED_HOST`. Caddy's Host allowlist uses the same list. If the settings page
shows `settings are unavailable in this browser`, check the authority again; the image does not
inject `__DSH_TRANSPORT__` or rewrite the index body.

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
`/index.html`) `Cache-Control: no-store`, so fresh loads always fetch the matching frontend. If you
upgraded from an older image, or an outer proxy cached the page, do one hard refresh (Ctrl+F5) or
clear site data for the UI origin. Confirm the running dsh version with
`docker exec dsh dsh --version`.

**dsh web exits with `cannot resolve profile bundle "..."`**
A failed or partial plugin install can leave a bundle listed in
`/home/dsh/.dsh/profiles/<profile>/package.json` (`dsh.profile.bundles`) that no dsh
installation can resolve, for example a package that was never published. dsh refuses to boot
while that entry exists. The profile lives on the persisted `/home/dsh` volume, so the failure
survives image upgrades and `dsh-restart`. Remove the unresolvable entry from the
`dsh.profile.bundles` list (keep the default `@deepseek-ai/dsh-base` / `@deepseek-ai/dsh-web-app`
entries for the `web` profile; back the file up first), then run `dsh-restart`. The entrypoint
does not rewrite profile manifests automatically. User data on the volume is never modified
without your action.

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

**The UI sometimes stutters or freezes**
The container proxy is not where the measurable long tasks are. Comparing
`http://127.0.0.1:3081` with the public URL in Chromium gave the same client main-thread blocks on
both paths on a 20-core host: about 0.84 s on a cold boot, about 0.33 s on a warm reload, and
0.6–0.9 s when opening a session with a loaded history; the WebSocket heartbeat stayed a constant
2.0 s through Caddy and an nginx front-end. dsh 0.3.0-rc.4 ships 95 client plugins (≈10.9 MiB of
JavaScript over two combined bundles) and renders loaded session history in the page, so the
freeze scales with upstream client code and session length, not with the proxy.

What helps in practice:

- Use **Settings → Work details → Compact** for long-running sessions; on a heavy test session that
  reduced the session-open main-thread block from ~0.9 s to ~0.56 s (the rest is upstream).
- Keep one UI tab per deployment; every tab runs its own copy of the client bundle and live render
  loop.
- Archive or delete huge old sessions from the UI and start fresh sessions periodically. Inspect
  data with `du -sh ~/.dsh/sessions ~/.dsh/storages` and
  `find ~/.dsh/sessions -name 'session.v4.jsonl.zstd' -printf '%s %p\n' | sort -nr | head`.
  Do not delete files under a running dsh: use the UI, or stop the container and take a backup
  first. Large histories cost more to load and render on the client.
- If a freeze starts during streaming and only a page reload clears it, that is the external
  proxy path, not this client cost; check the WebSocket upgrade headers and idle timeouts in
  [remote-access.md](remote-access.md#external-reverse-proxy-with-tls-wan).
- Do not patch upstream bundles to mask the cost; report a CPU profile upstream. The image ships
  upstream's build output unmodified, and
  [development.md](development.md#measuring-frontend-performance) shows how to reproduce these
  numbers with the vendored Playwright.

**Remote access feels slow**
The proxy is not the bottleneck: WebSocket streams pass through unchanged and dsh's 2 s heartbeat
arrives with a constant 2001 ms gap (verified through Caddy 2.6 and through an nginx front-end
configured as above). The generated Caddyfile compresses responses itself: it removes
`Accept-Encoding` from the request forwarded to dsh (so dsh returns raw identity bytes and does no
per-request compression on its single Node event loop) and negotiates `zstd`, falling back to
`gzip` when the browser does not accept zstd. The client payload is upstream's own build output,
unmodified by the image: on 0.3.0-rc.4 a cold page load is **≈2.9 MiB on the wire** with zstd
(≈3.3 MiB before moving compression to Caddy), where the two combined client-plugin bundles
`plugins/??…` are **≈1.7 MiB and ≈0.84 MiB zstd (≈6.9 MiB and ≈4.0 MiB raw)** and the Vite shell
adds ≈0.12 MiB zstd. Upstream minifies its bundles (whitespace and comments; identifiers stay
readable) and emits client images as files, so there is no build-time payload step.

Whether a repeat visit is nearly free depends on caching:

- `/` and `/index.html` are `no-store`: the index is the dynamic boot manifest.
- The combined bundle and the plugin chunks carry `immutable` plus a `rev` derived from each
  artifact's mtime/ctime/size, so an image upgrade, or even a metadata-only rewrite of those
  files, invalidates them and the browser re-downloads the bundle.
- The Vite-hashed `/assets/*` tree is served by dsh with `Cache-Control: no-cache`; this image's proxy
  replaces that header with `Cache-Control: public, max-age=31536000, immutable` on the proxied
  response (replacement, not append: appending would leave the combined `no-cache` in force), so a
  repeat navigation re-fetches only the index (a few KiB compressed) instead of ~475 KiB of shell
  assets.
- Client images (≈4.5 MiB in total, under each package's `lib/assets/`) are served by dsh itself
  from `/plugins/<package>/assets/<file>` with `immutable`, and are requested only when the
  account-onboarding screen that uses them opens.

Server-side, Caddy does the zstd/gzip compression in its own process (off dsh's event loop, with
first bytes available immediately) and dsh only serializes the identity body. With access control
enabled, a request that carries a valid `dsh-proxy-session` cookie costs one HMAC check in the
proxy-auth service; only the login itself runs scrypt (about 0.1 to 0.2 s). `curl -u` is verified
once and cached in memory for a minute. For anything beyond the LAN, put an authenticated TLS
reverse proxy in front.

`/api/remote.mux` (the WebSocket upgrade) is deliberately exempt from proxy authentication:
browsers do not reliably attach credentials to WebSocket handshakes. It is authenticated by the
browser's `SameSite=Strict` dsh session cookie, so enable access control without breaking live
agent output. If the WebSocket returns `401`, the browser has no valid session cookie (log in
again); if it returns `403`, the Host is not in the allowlist or the Origin is not the request
authority.
