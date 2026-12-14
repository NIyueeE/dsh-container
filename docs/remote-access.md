# Remote Access

Serving the UI beyond the host's loopback is an explicit step: pick an exposure mode, then decide
whether a host-side proxy terminates TLS in front of it.

By default the proxy is published on host loopback only (`127.0.0.1:3081`), so the UI is reachable
from the host itself and from a host-side reverse proxy, but not from other machines. When you do
serve other devices, treat it like any network service:

- Plain LAN publishing (`"3081:3081"` / `PublishPort=3081:3081`): set
  `DSH_PUBLIC_URL=http://<host>:3081/`, **enable access control** (`DSH_PROXY_USER` /
  `DSH_PROXY_PASSWORD`), and keep the port behind the host firewall when unused. Anyone reaching
  `3081` can complete the login and control the agent;
- Public HTTPS (a host-side nginx in front, TLS at nginx): keep the container port on loopback and
  see "Public deployment (nginx in front)" below. Access control stays mandatory, and nginx adds
  rate limiting / banning;
- Anything beyond that: use an SSH tunnel instead (`http://localhost:3081`, not the LAN address or
  the public name; DeepSeek account sign-in only works from a loopback origin, see below):

```bash
ssh -L 3081:127.0.0.1:3081 user@your-host
# open http://localhost:3081 in your local browser
```

The proxy preserves the browser authority; there is no Host/Origin rewriting. Set
`DSH_PUBLIC_URL` to the browser-facing URL (the image derives the trusted authority from it), or
set `DSH_TRUSTED_HOST` explicitly when more than one authority is used. Caddy's Host allowlist and
dsh's fence share that list; any other Host gets `403`. The container-adapt plugin writes dsh's
launch token, Caddy redirects the first visit to `/?token=...`, and dsh sets the browser-held
session cookie. There is no server-side cookie injection. **Access control
(`DSH_PROXY_USER` / `DSH_PROXY_PASSWORD`) is still the network access control** for any
non-loopback deployment (see [security.md](security.md)): browsers get an account/password page at
`/login` and a signed `dsh-proxy-session` cookie, while scripts can keep sending
`Authorization: Basic`. `/api/remote.mux` is exempt and uses dsh's session cookie because browsers
do not reliably attach credentials to WebSocket upgrades.

The settings-document affordance is gated on the page authority: a loopback page (an SSH tunnel)
creates its controller, and the plugin reports `hasDocument: false` so the button never renders;
remote authorities do not create it. The plugin also serves the extracted images.

The settings-document button is hidden. "Open config file" (Settings) has no headless fallback
upstream and would spawn `xdg-open` into nothing in a container. The plugin makes
`settings/describe` report `hasDocument: false`, so upstream's own UI never renders the button.
Settings still live on the mounted volume under `~/.dsh`: upstream v0.1.7+ stores form values in
the active profile's plugin configuration (`~/.dsh/profiles/<profile>/cordis.patch.yml`, e.g.
`profiles/web/`) and imports the legacy `~/.dsh/settings.yaml` **once**, renaming it to
`settings.yaml.imported`; provider credentials stay in `~/.dsh/.credentials.yaml`. That import
runs only *after* the loader has settled, that is, after the start that found the file has already
resolved its configuration. A hand-written `settings.yaml` therefore takes effect from the
**next** `dsh` start, not the current one (on a fresh home with a single start, never). Read or
edit them from the host, or inside the container (`docker exec dsh cat
~/.dsh/profiles/web/cordis.patch.yml`).

### DeepSeek account sign-in only works from a loopback browser origin

"Sign in" failing comes from an upstream constraint that the proxy cannot lift. The account
"Sign in" button runs an OAuth authorization-code flow with PKCE: the browser hands its own origin
(`window.location.origin`) to dsh, dsh registers `/oauth/callback` and passes that origin to the
platform as `redirect_uri`, and the browser is redirected there to finish. Upstream accepts only
three shapes for that origin: `http://localhost:<port>`, `http://127.0.0.1:<port>` and
`http://[::1]:<port>`. Anything else (a remote domain, an `https://` origin, a path-based proxy) is
rejected before the platform is even contacted
(`packages/credentials/deepseek-account-platform/src/protocol.ts`, `loginOrigin()`). The observable
symptom is a sign-in dialog that opens a tab and leaves it on `about:blank` while the popup stays
empty.

The platform enforces the same policy on its own side, so patching the upstream check would buy
nothing. `POST https://platform.deepseek.com/auth-api/v0/dsh/auth_init` rejects a public
`redirect_uri` with `50005 PAYLOAD_SCHEMA_MISMATCH` *before* any authorization happens. Measured
against the live endpoint (no account, no consent screen involved):

| `redirect_uri` | Platform |
|---|---|
| `http://localhost:3080/oauth/callback` | accepted (`code: 0`, returns `authorize_url`) |
| `http://localhost:3081/oauth/callback` | accepted; any port, any path, query/fragment allowed |
| `http://127.0.0.1:3080/…`, `http://[::1]:3080/…` | accepted |
| `http://localhost/oauth/callback` (no port) | rejected `50005` |
| `https://localhost:3080/…` (https loopback) | rejected `50005` |
| `https://<your-domain>/oauth/callback` | rejected `50005` |
| `http://<public-ip>:3081/oauth/callback` | rejected `50005` |

The accepted shape is *http + loopback host + explicit port*. That is the same policy upstream's
`loginOrigin()` encodes client-side, and it is why the proxy cannot substitute for the tunnel: the
callback only has an effect where `localhost:<port>` actually reaches the container.

So the tunnel has to run in the **browser's** direction, and the sign-in browser has to be on a
machine that can reach the dsh host's own loopback:

```bash
# on the machine running the browser (not on the dsh host)
ssh -L 3081:127.0.0.1:3081 user@your-host
# then sign in from http://localhost:3081
```

Use `127.0.0.1` as the forward's *destination*, not `localhost`: the proxy listens on IPv4
(`0.0.0.0:3081`), and an SSH client that resolves the destination to `::1` forwards into a port
nothing is listening on. Do not add `-g`; that would expose the authenticated proxy to the
browser's whole network. Access control applies inside the tunnel too when
`DSH_PROXY_USER`/`DSH_PROXY_PASSWORD` are set.

`http://localhost:3081` and `http://<host>:3081` are different origins, so the session cookie is
**not** shared: the public name keeps its own, un-signed-in session, and account surfaces
(balance, bonuses, account-scoped models) only show data in the tunneled session. Signing in from a
remote browser that cannot reach the host's loopback is not supported.

Account sign-in and model access are independent: to use DeepSeek models without account features,
set an API key on the Models page (or in `~/.dsh/.credentials.yaml`), which needs no loopback origin
and therefore works over any of the exposure modes above.

Note the container needs outbound access to `platform.deepseek.com` too, because `auth_init` is a
server-side request. That endpoint sits behind a WAF that filters by client, so a container forced
through a proxy or an unusual egress path can fail sign-in with a *network* error before the
platform ever sees the request; a `curl` probe from inside the container reproduces it as an HTML
`429 Request Blocked` page with curl's default User-Agent and `HTTP 200` with a browser
User-Agent. If sign-in fails while the platform is otherwise reachable, check which side is failing
before assuming the loopback constraint.

### External reverse proxy with TLS (WAN)

`3081` is plain HTTP, so for anything beyond the LAN, terminate TLS in front of the container with
an authenticated reverse proxy (nginx, Caddy, Traefik, ...). Two common mistakes silently break the
Web UI's event streams while the page itself still loads:

- Missing WebSocket upgrade headers. The UI streams agent events over WebSocket
  (`/api/remote.mux`). Without `Upgrade`/`Connection` the handshake is answered with a plain
  `404 Not Found` (older dsh tags answered `426 Upgrade Required`), and proxies that strip these
  hop-by-hop headers (nginx's default) kill the streams outright. The page itself still loads and
  renders, because an unauthenticated `GET /` is a normal `200`, so the deployment *looks* healthy
  while **every live element is frozen**: streaming output never appears, and running indicators,
  tool spinners, job progress and approval prompts never update until a manual refresh. Measured
  through a naive nginx in front of the container: `GET /` → `200`, `GET /api/remote.mux` → `404`,
  and 0 % of a 15 s probe window had a live event socket.
- Buffering and short idle timeouts. dsh sends a WebSocket ping every 2 s, so a proxy that idles
  streams out after 60 s (nginx's default `proxy_read_timeout 60s`) is already too aggressive:
  a stream that sits quiet (agent thinking, no output) can still be cut, and an idle timeout
  *shorter* than the heartbeat cuts every connection in a loop. Measured with
  `proxy_read_timeout 1s`: 7 disconnects in 15 s and ≈23 % of the time with no live socket. The UI
  intermittently freezes for the reconnect window (0.5-10 s backoff), and the container log fills
  with periodic `aborting with incomplete response ... context canceled` errors. Disable response
  buffering and raise the timeouts well above the heartbeat (`proxy_read_timeout 3600s`).

A minimal nginx example that works:

```nginx
location / {
    proxy_pass http://127.0.0.1:3081;       # container's exposed port
    proxy_http_version 1.1;                 # WebSocket requires HTTP/1.1
    proxy_set_header Upgrade $http_upgrade; # required for the UI's WebSocket streams
    proxy_set_header Connection "upgrade";  # required for the UI's WebSocket streams
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    # dsh sees HTTP and sets the session cookie without Secure; add it on the TLS leg
    proxy_cookie_flags ~ secure;            # nginx >= 1.19.3
    proxy_buffering off;                    # stream agent output without buffering
    proxy_read_timeout 3600s;               # don't cut quiet (idle) streams
    proxy_send_timeout 3600s;
}
```

Caddy and Traefik forward WebSocket upgrades and stream responses by default; with those you only
need the raised idle timeouts (Caddy's defaults are already unlimited).

On the container side, set `DSH_PUBLIC_URL` to the browser-facing URL (for example
`https://dsh.example.com/`) and add `DSH_TRUSTED_HOST=dsh.example.com` if you also use another
authority; the image derives the trusted authority from `DSH_PUBLIC_URL` when the variable is
unset. nginx must preserve the browser `Host` (`proxy_set_header Host $host`, already in the block)
so dsh's fence sees the trusted authority, and it must add `Secure` to the dsh cookie on the TLS
leg because dsh itself sees HTTP; `proxy_cookie_flags ~ secure` above does that. The
`X-Forwarded-Proto $scheme` line also tells the container's login page to mark its own session
cookie `Secure`. If you prefer nginx to own authentication, configure it there and leave
`DSH_PROXY_USER`/`DSH_PROXY_PASSWORD` unset.

Verify the whole path (outer proxy → container) in ten seconds. The handshake must come back
`101 Switching Protocols`; `404` means an intermediary swallowed the upgrade headers, and a
connection that opens but closes within a few seconds means an idle timeout below the 2 s
heartbeat. Add your proxy's credentials when it authenticates:

```sh
# 101 = the event stream survives the hop; 404 = upgrade headers stripped; 401 = auth.
curl -sS -i --max-time 5 \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
  -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
  http://your-host:3081/api/remote.mux | head -n 1
```

For a continuous check, connect a real WebSocket client and confirm a ping frame roughly every
2 s with no disconnects over a minute. A client that only sees closes every couple of seconds is
talking through a too-short read timeout, not to a broken container.

### Public deployment (nginx in front)

Serving dsh over the public internet means exposing an agent that executes arbitrary commands
behind one authentication factor:

- Keep the container port on loopback. With `127.0.0.1:3081:3081` (the examples' default) the only
  path in is nginx; with `3081:3081` scanners can hit the plain-HTTP Caddy directly and skip your
  TLS layer entirely.
- Access control stays on (`DSH_PROXY_USER`/`DSH_PROXY_PASSWORD`). nginx has no auth in this
  topology, so the container's login page is the single authentication factor. Use a long random
  password (20+ chars): the image slows and budgets failed logins, but password entropy is what
  actually stops online brute force.
- Rate-limit and ban at nginx. A wrong password on the login form is answered `200` (the form is
  re-rendered with an error) and an exhausted failure budget is `429`, so a fail2ban jail has to
  match repeated `POST /login`, not 401s (401 only comes from `Authorization: Basic` and from
  API calls without a session). A `limit_req` zone on `/login` is the simpler first step.
- The nginx → container hop is plain HTTP on host loopback. That is fine when nginx runs on the
  same host; across machines it must be encrypted or on a private network.
- Consider mTLS (`ssl_verify_client on` + client certs on your devices) or a VPN
  (WireGuard/Tailscale). For a single-user deployment both are strictly stronger than a password
  factor on the public internet.

A public-exposure server block (TLS termination, HSTS, rate limiting) around the `location /` block
above:

```nginx
limit_req_zone $binary_remote_addr zone=dsh:10m rate=10r/s;

server {
    listen 443 ssl;
    http2 on;                             # nginx >= 1.25.1; older: listen 443 ssl http2;
    server_name dsh.example.com;

    ssl_certificate     /etc/letsencrypt/live/dsh.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/dsh.example.com/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

    location / {
        limit_req zone=dsh burst=20 nodelay;
        # ... the location / block above (proxy_pass 127.0.0.1:3081,
        # Upgrade/Connection headers, buffering off, raised timeouts) ...
    }
}

server {
    listen 80;
    server_name dsh.example.com;
    return 301 https://$host$request_uri;
}
```
