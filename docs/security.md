# Security Notes

dsh's agents can execute arbitrary commands inside the container; remote code execution is their
day job. Follow this baseline when running it:

## Networking & exposure

`dsh web` listens on `127.0.0.1` by default, and upstream dsh rejects `--host 0.0.0.0` by design:
without an auth layer that flag would expose remote code execution to the network. This image
exposes the UI through a Caddy reverse proxy (`0.0.0.0:3081` → `127.0.0.1:3080`), and the
orchestration examples publish the proxy on host loopback (`127.0.0.1:3081`). LAN or public exposure
is an explicit step: change the publish line, or put a host-side proxy in front. The proxy passes
SSE/WebSocket streams through unbuffered, negotiates zstd/gzip compression itself (it removes
`Accept-Encoding` from the upstream request so dsh returns identity bytes; apart from the auth
branch's `X-Forwarded-Proto` preservation this is the only `header_up` in the generated Caddyfile),
and restarts itself if it crashes (the container HEALTHCHECK marks it unhealthy while the proxy
stays down).

### The proxy preserves dsh's security fence

Caddy forwards the browser's `Host` and `Origin` unchanged, so dsh's `/api` fence still applies: an
external authority is accepted only when it is declared with `DSH_TRUSTED_HOST` (or derived from
`DSH_PUBLIC_URL`), and Caddy's Host allowlist rejects every other Host with `403` before the request
reaches dsh. That Host check stops DNS rebinding. `DSH_TRUSTED_HOST` is the deployment's explicit
trust declaration.

Upstream also requires a browser session: `dsh web` prints a one-time `?token=...` login URL and
mints a signed session cookie from it (30 days by default, backed by a signing secret persisted in
`~/.dsh`). The container-adapt plugin writes the process launch token to
`/tmp/dsh-caddy/launch-token`, and Caddy redirects a browser that has no `dsh-auth-*` cookie to
`/?token=...`. dsh then sets `HttpOnly; SameSite=Strict` on the cookie and the browser sends it on
every later request; the proxy never injects or rewrites the session. A still-valid browser
cookie survives `dsh-restart` and container restarts because the signing secret lives on the
volume. When the 30-day cookie expires, the next visit is redirected to the launch token again.

The launch token is a process credential and is also printed by `dsh web` into the container log;
treat container logs as sensitive. Caddy's startup-failure path does not print the Caddyfile,
because that file contains the token.

Access control still lives at the proxy/network edge:

- anyone who can reach port `3081` can complete the login and gets a fully authenticated session;
  enable access control (`DSH_PROXY_USER` + `DSH_PROXY_PASSWORD`, set together or the supervisor
  refuses to start) for any non-loopback deployment, or put the port behind a VPN/authenticated
  proxy;
- `/api/remote.mux` (the WebSocket upgrade) is exempt from proxy authentication because browsers do
  not reliably attach credentials to WebSocket handshakes; it is authenticated by the browser's
  `SameSite=Strict` session cookie, which a cross-site page cannot send. Every other path goes
  through the proxy session check when access control is configured, except `/login` and `/logout`,
  which the auth service serves itself;
- dsh itself binds `127.0.0.1:3080`, and that port is not published. Caddy on `0.0.0.0:3081` is the
  only path into the container; a direct request to `127.0.0.1:3080` from inside the container
  still gets `401` without the session cookie;
- `3081` is plain HTTP. Terminate TLS in front of it (the docs include an nginx example) and forward
  `X-Forwarded-Proto: https`; dsh's own cookie also needs `Secure` from the outer proxy
  (`proxy_cookie_flags ~ secure`), because dsh sees HTTP.

### Access control is a login page, not a browser dialog

With `DSH_PROXY_USER` and `DSH_PROXY_PASSWORD` set, a browser without a session is redirected to
`/login`, an account/password page served by the proxy-auth service (`container/proxy-auth.mts`, a
separate process on a unix socket, never a published port, so nothing outside the container can
connect to it). The page has no scripts and no external resources, sends
`Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; form-action 'self';
base-uri 'none'; frame-ancestors 'none'`, and follows the browser's light or dark preference. A
correct login sets
`dsh-proxy-session` (`HttpOnly; SameSite=Lax; Path=/`) and redirects back to the address the browser
asked for. The "Keep me signed in on this machine" box chooses the lifetime: 30 days with a
persistent cookie, or a browser-session cookie signed for 12 hours.

- The session value is `v1.<payload>.<HMAC-SHA256>`. The signing key is derived from a 32-byte secret
  in `$DSH_HOME/container-proxy-auth/secret` (mode 0600) and the current credentials, so changing the
  password invalidates every session, and so does deleting the secret file.
- Passwords are checked with scrypt and a constant-time comparison. The username and password are
  compared as one value, so a wrong username and a wrong password look identical.
- Failed logins are slowed per source (250 ms, doubling up to 5 s) and counted against a global
  budget of 60 failures per minute; past that every sign-in attempt answers `429` until the window
  rolls over (at most a minute), even with the right password. Nothing is locked out permanently,
  and the per-source delay tops out at 5 s. The source is the client address Caddy observes (it
  replaces any client-supplied `X-Forwarded-For`); through a published container port or an outer
  reverse proxy that is usually a gateway/proxy address shared by all users, so the global budget
  is the meaningful limit there. A sustained flood of wrong passwords can make the login page
  briefly unavailable, which is the price of bounding the guess rate.
- The post-login redirect accepts only a path on this origin; anything else lands on `/`.
- Scripts and API clients can still send `Authorization: Basic` on every request; verified results
  are cached in memory for a minute.
- When the proxy-auth process is down, Caddy answers `502` for every request that goes through the
  auth check: there is no open fallback. (`/api/remote.mux` still reaches dsh, which answers `401`
  without its own session cookie; a Host outside the allowlist still gets `403`.) `dsh-web`
  restarts the process, and the container HEALTHCHECK fails while it stays down.
- Sign out by sending `POST /logout` while your browser sends the proxy session cookie (a plain
  GET is refused). It clears that cookie and redirects to `/login`. A request that did not carry a
  cookie clears nothing, and cross-site POSTs (a different `Sec-Fetch-Site`) are refused for both
  `/login` and `/logout`, so a form on another site can neither sign you in nor sign you out.
- The credentials never reach the Caddyfile or any argv. Both processes inherit the container
  environment, but Caddy only ever talks to the auth service over the unix socket.
- `DSH_PROXY_USER` may only contain `[A-Za-z0-9_.@-]`; the supervisor refuses to start otherwise.
  A `DSH_PROXY_PASSWORD` shorter than 20 characters logs a startup warning; its entropy is the
  first line of defense against online guessing.

`DSH_PUBLIC_URL` is advertisement only: it sets the printed/agent-visible URL and the initial
launch-token URL, and it grants no trust. The browser-visible authority must still be named by
`DSH_TRUSTED_HOST` (the image derives it from `DSH_PUBLIC_URL` when the variable is unset).

The settings-document affordance is gated on the page authority: the browser creates its
controller only when `$host.isLoopback` is true (loopback access such as an SSH tunnel). On such a
page the container-adapt plugin forces `hasDocument: false`, and remote authorities do not create
the controller at all. The proxy preserves Host/Origin and does not inject `__DSH_TRANSPORT__`.

The same plugin keeps the headless-hostile settings-document affordance out of the UI:
upstream's "Open config file" would spawn the native text-editor command into nothing in a
container. The plugin wraps the settings controller's `describe` method so `settings/describe`
reports `hasDocument: false`, so the browser never renders the button. No download endpoint exists.
Settings live on the mounted volume under `~/.dsh` (upstream v0.1.7+ keeps them in the active
profile's plugin configuration, `~/.dsh/profiles/<profile>/cordis.patch.yml`, with the legacy
`settings.yaml` imported once), and only the user who mounts the volume and uid 1000 can read it.

Consequences:

- Enable access control on the proxy for any non-loopback deployment, and set both variables: a
  half-configured auth block must never silently start open. Without it, anyone who can reach
  `3081` can log in.
- Keep the host firewall closed for `3081` unless LAN access is actually needed; for anything beyond
  the LAN, put an authenticated TLS reverse proxy (nginx or Caddy with its own auth) or an SSH tunnel in
  front. There is still no TLS on `3081` itself.
- DeepSeek account sign-in still requires a loopback browser origin. The browser hands
  `window.location.origin` to dsh, and the platform only accepts `http://localhost:<port>`,
  `http://127.0.0.1:<port>`, or `http://[::1]:<port>`; a public `https://` hostname is rejected
  before the platform is contacted. Use an SSH tunnel ending at `http://localhost:3081` for
  account sign-in; API-key/model use works over any exposure. `DSH_PUBLIC_URL` does not change this.
- Keep the host-side exposure minimal: the examples already bind to host loopback
  (`127.0.0.1:3081:3081`). Don't loosen that unless you mean to expose the port.

## Telemetry is off by default

dsh ships OTel-based uploaders. Upstream's defaults enable them: clicking 👍/👎 on a message exports
the complete canonical session prefix up to that feedback (message text, tool arguments and
results, workspace paths included) to `https://dsh-otel-collector.deepseeksvc.com/v1/logs`,
regardless of the model provider (current releases default to `FEEDBACK_ONLY`; newer releases also
upload product-analytics events under a `FEEDBACK,PRODUCT` default).

This image defaults to `DSH_TELEMETRY_MODE=DISABLED` (set by the entrypoint): nothing leaves the
container through these upload paths, and clicking feedback records it in the session log while
printing a one-line "not uploaded through OpenTelemetry" warning. To opt back in, pass the upstream
mode you want: `FEEDBACK_ONLY` on releases that only know that value, or a comma-separated channel
list such as `FEEDBACK,PRODUCT` on newer releases; `DSH_TELEMETRY_OTLP_URL` can point at your own
collector. A non-empty `DSH_TELEMETRY_DISABLED` is an independent hard-disable (both channels on
newer releases); unsupported `DSH_TELEMETRY_MODE` values such as `FULL` are rejected (newer
releases warn and disable telemetry instead).

This switch does not cover the DeepSeek session-log contributor. Upstream ships
`session-log-deepseek` mounted with `enabled: true`, independently of `DSH_TELEMETRY_MODE`. When you
talk to the DeepSeek API (the default provider), complete unaccepted session-log suffixes (message
text, tool arguments and results, workspace paths) are attached to those requests, including through
a configured gateway. If you use a non-DeepSeek provider it never fires; if you want it off while
using DeepSeek, set `enabled: false` on the `session-log-deepseek` entry in the active profile's
plugin configuration (`~/.dsh/profiles/<profile>/cordis.patch.yml`) and restart dsh web. The image
does not disable it for you: it is part of the DeepSeek API protocol, and upstream's own docs
describe it as default-on.

## Don't mount host credentials

Avoid bind-mounting `~/.ssh`, `~/.aws`, `~/.config/gh`, cloud vendor credentials, etc.
(see the [official Claude Code container security warning](https://code.claude.com/docs/en/devcontainer)).
Agents can read everything reachable inside the container, including mounted credentials.
For the same reason, don't bind-mount the host Docker socket (`/var/run/docker.sock`), and run the
container with `--privileged` only when in-container podman requires it (see "In-container
rootless podman"): either gives the agent a straightforward path to the host's root account.

## Container-internal privileges

The Debian slim image gives uid 1000 passwordless `sudo` via the `sudo` group
(`%sudo ALL=(ALL) NOPASSWD:ALL`), so `USER 1000` is not a privilege boundary inside the container.
Treat the container root as reachable by the agent; for stricter sandboxes, remove that sudoers
entry or use an additional isolation layer (user namespace, VM, etc.).

## In-container rootless podman

The image installs podman with subuid/subgid mapped for uid 1000 and presets `containers.conf`;
the entrypoint provisions `XDG_RUNTIME_DIR`. The inner podman runs the standard rootless flow
(`unshare` + `newuidmap`); the image deliberately does *not* set `_CONTAINERS_USERNS_CONFIGURED`,
which on podman 5.x would skip user-namespace creation and leave the runtime half-initialized. The
host must allow unprivileged user namespaces, `/dev/fuse`, `/dev/net/tun`, and a `/proc` with no
masked or read-only submounts (`--security-opt unmask=ALL`). Rootful podman cannot run nested
containers here; Docker Desktop cannot at all. Those flags weaken the container boundary, so enable
them only where nested containers are needed: [in-container-podman.md](in-container-podman.md).

## `~/.dsh` holds API keys

The persisted `/home/dsh` volume contains `~/.dsh` (model API credentials, profiles and
session data), plus `~/.cargo`, pnpm store/cache, dotfiles, and folders created by dsh under `$HOME`.
Mind the volume's access permissions and backups; don't share it with untrusted containers.

## Only run trusted repositories

Even with the approval mechanism in place, don't let agents process untrusted code repositories.

## Build-time source trust

The image builds dsh from the official `deepseek-ai/deepseek-harness` repository at a pinned
`dsh-v*` tag. Runtime updates happen only by replacing the image; the container does not run a
boot-time package update. Treat the upstream repository and its pnpm dependency tree as the
supply-chain trust boundary.

## Remote access

The proxy is published on host loopback only (`127.0.0.1:3081`); serving other machines is an
explicit step. LAN publishing (`"3081:3081"`) needs access control and a closed host firewall. Public
HTTPS keeps the port on loopback with nginx in front, which handles rate limiting, the upgrade
headers and the idle timeouts. An SSH tunnel or VPN is strongest for one user, and the only
mode where DeepSeek account sign-in works: dsh takes a loopback browser origin only, so the tunnel
ends at `http://localhost:3081`. See [remote-access.md](remote-access.md).
