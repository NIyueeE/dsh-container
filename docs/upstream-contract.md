# Upstream Contract

This document states **what this image depends on from upstream dsh** and how each dependency is
enforced. There is exactly one executable gate: [`tests/smoke.sh`](../tests/smoke.sh), run by
[`smoke.yml`](../.github/workflows/smoke.yml) on both architectures before anything is published.
The repository has no separate static contract checker and no CI agent. The items below are
verified through the behavior they produce inside a running container (login flow, fence responses,
proxy behavior, plugin assets, telemetry default), which is stronger than grepping upstream for a
symbol.

The table is also the **review checklist** a human works through when a release fails: an item whose
behavior is no longer observable in the smoke output is the first thing to inspect.

**The image follows upstream's newest `dsh-v*` tag.** Releases are cut from the newest upstream
tag, and `tests/smoke.sh` is the only gate that decides whether a tag may be published, so the
build deliberately carries no version floor. The watcher releases only the newest tag automatically;
an older tag is published only through an explicit latest-safe backfill, which passes the same
smoke gate. Older tags that were never published or backfilled carry no guarantee:
`dsh-v0.2.1-alpha.1` and `alpha.2` still gate settings persistence on `$host.isLoopback`, and the
image no longer injects the `__DSH_TRANSPORT__` row that used to lift it, so those two tags lose
settings over non-loopback access. Upstream removed the gate itself in `0.2.1-alpha.3`. The
contract was written against `dsh-v0.2.1-rc.2`; its anchors were re-checked against
`dsh-v0.4.1-alpha.1` during the latest review, and it stays valid for later tags unless a check
reports drift. Item 5 changed shape in `0.2.3-alpha.1`, where the launch URL moved from
`Connection` to the `host-authentication-token` plugin. The container plugin reads that event
only: `Connection` dropped `authenticatedUrl()` in 0.3.0.

When a contract item changes, update this document and the affected enforcement point in
`container/*.sh`, and adjust `tests/smoke.sh` when the behavior itself changed. The smoke suite is
human-owned: it is the gate that decides whether a tag may be published, so it is never relaxed to
make a failing release pass.

## Critical items (enforced by `tests/smoke.sh`)

| # | Item | Upstream location (anchor paths; re-checked at `dsh-v0.4.1-alpha.1`) | Why this image needs it | Enforcement |
|---|---|---|---|---|
| 1 | Header-based `/api` trust fence (checks `Host`/loopback/`trustedHosts`, `Origin`, `sec-fetch-site`) | `packages/client/connection/src/api-request-trust.ts` | Caddy preserves the browser `Host`/`Origin` and is the only exposure path; `dsh-web` passes `--trusted-host` for the authorities derived from `DSH_PUBLIC_URL`/`DSH_TRUSTED_HOST`, and Caddy rejects any other Host with `403` before the request reaches dsh. The index token exchange itself does not apply the API fence, so the proxy-side Host allowlist is mandatory. The image never rewrites Host/Origin or injects dsh's session cookie; with access control enabled the proxy sets its own `dsh-proxy-session` cookie | smoke: 302 login redirect, 200 with session cookie, 401 without, untrusted `Host` 403, untrusted `Origin` 403, `Sec-Fetch-Site: cross-site` 403, trusted `Host` 200 |
| 2 | `dsh web` accepts `--port`, `--trusted-host`, and `--public-url` | `apps/cli` arg pass-through + `packages/bundle/web-app/src/startup.ts` | `container/entrypoint.sh` parses `--port`; `container/dsh-web.sh` adds `--trusted-host` for each configured authority and always passes `--public-url` (the flag exists from 0.2.1-alpha.3 on). dsh still binds `127.0.0.1`; upstream rejects `--host 0.0.0.0` by design | smoke: the stack starts with `--port`/`--trusted-host`/`--public-url`; a trusted host answers 200 |
| 3 | `dsh web` accepts `--no-open` | same | `container/dsh-web.sh` appends `--no-open` (the container has no browser) | smoke: the container starts headless and prints the login URL (no browser is launched) |
| 4 | `dsh` launcher accepts root `--patch <file>` and `--profile web` before the app's flags | `apps/cli/src/args.ts` | `container/dsh-web.sh` mounts the plugin overlay as `--patch <overlay> --profile web`; the launcher consumes its own flags up to the first token it does not own and forwards the rest to the app, so launcher flags must precede `--public-url`/`--trusted-host`/app flags. The `web` shorthand also accepts `--patch` (the old `rejectParentOptions` check no longer exists) | smoke: `dsh --patch <overlay>` boots (the image always starts with the container overlay) |
| 5 | A `webserver/entry-url` entry carrying the process launch token | `packages/host/authentication-token/src/index.ts` (0.2.3+; `Connection.authenticatedUrl()` was removed in 0.3.0) | The container-adapt plugin reads the process launch token from the login URL `host-authentication-token` contributes as the `dsh web` entry, then writes `/tmp/dsh-caddy/launch-token`; Caddy redirects a browser without a session cookie to `/?token=...`, and dsh sets the browser-held session cookie | smoke: Caddy redirects to the plugin-written token, the exchange sets the session cookie |
| 6 | `settings/describe` hardcodes `hasDocument: true`, and the browser `SettingsDocumentAction` renders nothing unless its describe mirror reports `hasDocument: true` | `packages/api/settings-controller/src/index.ts` + `packages/client/ui-settings-general/src/client/SettingsDocumentAction.tsx` | The container-adapt plugin wraps the `settingsController` instance's `describe` so it reports `hasDocument: false` (Gateway resolves remote methods dynamically at invoke time, via `Reflect.get(callReceiver, 'describe')` + `Reflect.apply`, so an instance property shadowing the prototype works). The headless-hostile "Open settings document" button (no upstream fallback; would spawn the native text-editor command into nothing) never renders. No client code, no download endpoint | smoke: `settings/describe` reports `hasDocument:false`, the settings download endpoint is gone, `__DSH_TRANSPORT__` is absent |
| 7 | Telemetry respects `DSH_TELEMETRY_MODE` at launch: current releases read it in `session-telemetry-otel`; newer launchers resolve it (plus the `DSH_TELEMETRY_DISABLED` kill switch) and patch telemetry and the web product-analytics rows. Upstream default is `FEEDBACK_ONLY`, then `FEEDBACK,PRODUCT` on newer releases | `packages/bundle/base/cordis.patch.yml`; newer releases resolve it in `packages/boot/app-boot/src/profile-context.ts` + `apps/cli/src/profile-boot.ts` | `container/entrypoint.sh` defaults `DSH_TELEMETRY_MODE=DISABLED` so nothing leaves the container unless the user opts in; if upstream renames the variable or stops wiring it, that default silently stops working and the upstream default (upload the session prefix on explicit feedback, plus product analytics on newer releases) applies | smoke: the dsh process runs with `DSH_TELEMETRY_MODE=DISABLED` |

Notes:

- Upstream has **no literal `PRIVILEGED_METHODS` identifier**. The current fence is
  authority-based, not method-based: `--trusted-host` admits an external authority for every
  `/api` method, and the proxy does not bypass the fence by rewriting Host/Origin. The behavior
  is verified by smoke (200 with a browser cookie + trusted Host, 401/403 without).
- The index token exchange (`/?token=...`) does not run the `/api` fence. Caddy's Host allowlist
  therefore rejects an untrusted Host **before** the login redirect; without that, a DNS-rebinding
  page could obtain a cookie for its own authority (useless for the API, but still a credential).
- The remaining plugin dependencies are upstream API shapes, not built bundle strings. The client
  bundles are upstream's own build output: the image applies no post-processing, so the delivered
  `.dsh-build` record matches the delivered artifacts by construction. Upstream already minifies its
  client bundles (whitespace and comments; identifiers stay readable) and emits client images under
  `packages/*/*/lib/assets/`, served by its `/plugins/<package>/assets/...` route.

## Warning-level items (never fail the check)

| Item | Meaning when present |
|---|---|
| `web.token_url` (`token=` in source) | Informational; the one-time login URL flow is verified behaviorally by smoke (token extraction → `303` Set-Cookie → browser session works) |
| `client.ui_card` (`plugins.item` + `dsh.client`) | UI-only built-in card in the Plugins page; smoke asserts the boot row and `tests/plugin-unit.mjs` executes the bundle and renders the copy. A missing card does not break the container's core paths |

## Behavioral contract (verified by `tests/smoke.sh`, not statically checkable)

1. `dsh web` prints a one-time `?token=...` login URL. The container-adapt plugin (mounted via
   `dsh --patch /opt/dsh-container-plugin/overlay.yml --profile web`) reads that token from the
   `webserver/entry-url` event (0.2.3+; older tags are unsupported) and writes it to
   `/tmp/dsh-caddy/launch-token` as a state file. `dsh-web.sh` waits only for that file,
   generates a Caddyfile whose Host allowlist/redirect uses it, and `caddy reload`s when the token
   changes. Caddy redirects a request without a `dsh-auth-*` cookie to `/?token=...`; dsh mints the
   `HttpOnly; SameSite=Strict` cookie and the browser holds it. A still-valid browser cookie
   survives `dsh-restart` and `docker restart` because the signing secret persists in the volume;
   the new process token only seeds the next login. The smoke test covers `dsh-restart`, a
   `docker restart`, old-cookie survival, token rotation, and a 130 s liveness window (issue #12).
2. With a browser-held cookie, `/` and `/api/settings/describe` return `200` through `:3081`;
   without a cookie they return `401`; a Host outside the allowlist returns `403`; an Origin that
   is not the request authority returns `403`; direct `:3080` without a cookie returns `401`.
   The index is served at **two** entry paths, the dist root `/` and the configured index path
   `/index.html`, and both must carry `Cache-Control: no-store` (the served index is the dynamic
   boot manifest: its inline bundle URLs and `rev` change every image upgrade, so a cached entry
   would run the old frontend against the new server).
3. Nothing in the served index is rewritten. The image does **not** inject
   `__DSH_TRANSPORT__`; upstream removed the settings-persistence gate in 0.2.1-alpha.3, and the
   only remaining `isLoopback` consumer is the settings-document controller, which
   `hasDocument: false` already hides. Upstream's own insecure-context `randomUuid()` is used
   as-is; no polyfill is injected.
4. The served client bundles are upstream's build output, unmodified, and contain no inline image
   ≥ 100 KiB: the account-onboarding illustrations are real files under
   `packages/*/*/lib/assets/`, served from `/plugins/<package>/assets/<content-hash>` with
   `immutable` caching, and the delivered `.dsh-build` record matches the delivered artifacts
   (the image has no post-processing step). Transport compression is the container proxy's job:
   the Caddyfile removes `Accept-Encoding` from the upstream request and compresses the identity
   response with zstd/gzip, never rewriting the bundle bytes.
5. `settings/describe` reports `hasDocument: false` (the plugin wraps the controller's
   `describe`), so the browser never renders the "Open settings document" button;
   `/download/settings.yaml` is served by nothing; the path falls through to the SPA fallback
   (HTML, never an attachment).
6. Data lives at upstream's default `~/.dsh`; the agent workspace is the process cwd
   (`$HOME` in the container).
7. The served boot graph includes `@dsh-container/adapt`; the Plugins page shows a built-in
   "Container adaptation" card (no enable/disable switch) whose detail page carries the summary
   and project link. It registers with `order: 0`, ahead of the official items that start at `10`.
   The client half also swaps this item's Plugins-page artwork (detail hero and navigation entry)
   for the packaged product mark with a scoped stylesheet keyed to the page's
   `data-plugin-item(-detail)` attributes and the `_identity`/`_icon` class suffixes; if upstream
   renames any of those, the icon falls back to the default artwork. Smoke asserts the boot row
   and the product-mark assets; the visual card is covered by the headless browser check.

## Anticipated tightening scenarios

The remote-access model depends on one invariant: **the proxy preserves the browser
`Host`/`Origin`, and dsh admits the browser-visible authority through `--trusted-host`; the browser
holds the session cookie.** If upstream evolves its security design in ways that attack that
invariant, the response is a design negotiation (an upstream issue/PR or an image-side redesign),
never a patch. Review the rows below whenever upstream ships a breaking release.

| Upstream tightening | Detection layer | Automated response | Resolution owner |
|---|---|---|---|
| New explicit trust switch / deployment-mode env | smoke: untrusted `Host`/`Origin` must still 403 | publish refuses (smoke red) → diagnostics on the tracker issue | human (entrypoint + `dsh-web.sh` + this document) |
| CLI flags / ports / login-flow changes | smoke: the stack must start and the login redirect must work | publish refuses; the failing check names the broken step | human (security posture: no workaround) |
| Fence moves to transport-level trust (unix socket, `SO_PEERCRED`, shared secret) | smoke 200/401/403 assertions | publish refuses → tag deleted by cleanup → diagnostics artifact | human (redesign: Caddy mTLS / unix socket, or an upstream trusted-proxy proposal) |
| Client bundle integrity checks (SRI / startup checksum) | smoke payload assertions | publish refuses | human (the image ships upstream artifacts unmodified, so the check must hold on upstream's own output) |
| Session cookie bound to client fingerprint | smoke session assertions | publish refuses | human |

Notes:

- A fence that moves to **TCP source-address checking** does *not* break this image: Caddy and dsh
  share the container network namespace, so Caddy's connection to `127.0.0.1:3080` originates from
  loopback and passes source-address checks unchanged. Cryptographic binding (signed cookies tied
  to non-forwardable state, mTLS, per-request HMAC) is different: the browser-held cookie is still
  the browser's credential, but the proxy would have to carry whatever proof the design adds; that
  is a redesign, not a header fix.
- Tightening of this kind is upstream's security intent evolving. The proxy now preserves the
  browser authority and the browser holds the session, which is the upstream model; a design that
  requires the proxy to forge or rewrite auth is exactly what this image no longer does. Patching
  around it would be a security anti-pattern; the correct paths are an upstream trusted-proxy
  proposal or an image-side redesign.
- Detection coverage: every behavioral assertion the smoke suite makes today (302 login redirect /
  cookie 200 / direct 401 / untrusted-Host 403 / untrusted-Origin 403, payload size and no large
  inline image,
  session survival, `no-store`) maps to a row above. If a future tightening affects behavior
  outside these assertions, neither detection layer sees it, which is why a human reviews this
  matrix.

## Simplification triggers

The image keeps its adaptation surface (the hack layer) as small as upstream allows. **A human
reviews this table against the upstream diff on every upstream tag.** The release pipeline has no
agent, so the review happens when the tracker issue is opened or when a publish fails. A
simplification opportunity is taken whenever an upstream change makes one of these hacks redundant;
the outcome is recorded in the commit and in the Adaptation review log below.

| Our adaptation | Upstream change that simplifies it | How to detect | Simplification action |
|---|---|---|---|
| ~~Build post-processing~~ (fired at `dsh-v0.3.0-rc.1`) | Upstream emits large image assets as files instead of inlining them **and** minifies its own client bundles | grep an upstream client bundle for `data:image/…;base64` blobs; check the client build config for a minifier | Done: the three scripts, their Containerfile step, the `/container-assets` route and the esbuild pin are deleted; the smoke "no inline image ≥ 100 KiB" assertion stays as a regression guard on upstream's output |
| Caddy launch-token login redirect (plugin `launch-token` writer + Caddy `redir`) | Upstream ships a headless/auto-login session mechanism (static cookie file / `--session-cookie`-style flag / pre-seeded signing secret), or a stable login URL that needs no token file | grep upstream CLI flags and connection startup for non-browser auth entry points | Drop the token writer and Caddy redirect; let users open the printed token URL (or the official mechanism); simplify `dsh-web.sh` state/reload |
| Hidden settings-document button (`describe` wrapper in the plugin) | Upstream adds a headless fallback for `openSettingsDocument` (`{opened:false, path}` like `openAgentPresetDirectory`), a config knob to hide the action, or moves the document into the right-sidebar preview (`dsh-resource://file/...` infrastructure already exists) | read upstream `settings-controller` return types and `SettingsDocumentAction` client code | Delete the wrapper (`forceNoSettingsDocument`) from the plugin; adjust contract item 6 and the smoke describe assertions |
| Plugins page card (client half `lib/client.js` + `dsh.client`) | Upstream auto-lists non-bundle/overlay plugins in the built-in section, or provides a metadata/card API for them | inspect `plugins.item`, the plugin inventory, and the overlay entry's package metadata | Delete the client half and its `dsh.client`/`plugins.item` metadata; keep the host half |
| Custom `ctx.logger.exporter` for the plugin's own log lines (`exportOwnLogs`) | Upstream mounts a console exporter in the base/web composition (for example a `logger-console` row in `packages/bundle/base/cordis.patch.yml`, or exporter wiring in `dsh web` startup) | grep the bundle patches and `apps/cli` for `logger-console` / `ctx.logger.exporter`; confirm a plugin `ctx.logger.info` line reaches container stdout without this exporter | Delete `exportOwnLogs` from the plugin; update `tests/plugin-unit.mjs` and the smoke log-line assertion (`tests/smoke.sh`) |
| Caddy Host allowlist + `--trusted-host` plumbing | Upstream adds a proxy-aware/dynamic trust source or wildcard trust that makes the static allowlist unnecessary. Not expected (the fence is deliberately authority-based) | smoke host/trusted-host assertions | No action (expected to stay) |
| `DSH_TELEMETRY_MODE=DISABLED` default in entrypoint | Upstream defaults telemetry to `DISABLED` | read `packages/bundle/base/cordis.patch.yml` telemetry row default | Drop the env default from `container/entrypoint.sh` |

When a trigger fires: implement the simplification, update `docs/upstream-contract.md`, and adjust
`tests/smoke.sh` if the behavior it asserts changed. When none fires, say so explicitly in the
commit. "No simplification opportunity in this tag" is a valid and expected outcome.

## Adaptation review log

Earlier releases carried an agent-written Adaptation review on the tracker issue. The pipeline is
now tag-driven and has no agent, so the review is recorded here by hand whenever a tag is released
(the historical entries below stay as the decision log).

| Tag | Scope | Outcome |
|---|---|---|
| *(pre-tag)* `master` after `dsh-v0.3.0-rc.4` | 162-commit diff vs `dsh-v0.3.0-rc.4`; contract anchors re-checked against raw `master` files | **No simplification fires.** Telemetry env resolution moved into the app-boot launcher (`profile-context.ts`): the launcher now reads `DSH_TELEMETRY_MODE` (new default `FEEDBACK,PRODUCT`; `FEEDBACK_ONLY` and `DISABLED` still accepted) plus the `DSH_TELEMETRY_DISABLED` kill switch and patches telemetry/product-analytics rows, so the entrypoint's `DISABLED` default still works; item 7 and `security.md` updated. `plugins.item` slot still present (`ui-plugin-manager/src/client/config-ledger.ts`, card registrations), `webserver/entry-url` event and token format, `settings-controller.describe`, Gateway reflection, CLI flags, `api-request-trust` fence, Node engines, pnpm version and `build:official` are unchanged or comment-only. |
| `dsh-v0.1.7-alpha.1` | 1299-commit diff vs `dsh-v0.1.6-alpha.2`; all simplification triggers re-checked by hand (`tests/contract.sh`: 9 pass / 0 miss / 1 warn) | **No simplification fires at the time.** The browser-side loopback gate was still patched then; the transport row and the `documentPath` flip described in that review are historical and were removed when the support floor moved to 0.2.1-alpha.3; no headless `openSettingsDocument` fallback landed; `DSH_TELEMETRY_MODE` still gates `session-telemetry-otel`; upstream still rejects `--host 0.0.0.0`. Two gaps found and closed: the index is also served at `/index.html` (the Caddy `@index` rule matches both entries) and the telemetry mapping had no static anchor (the telemetry item above) |
| `dsh-v0.3.0-rc.1` | 2652-commit diff vs `dsh-v0.2.3-alpha.2`; all simplification triggers re-checked by hand | **Three simplifications fire.** Upstream minifies its client bundles (tsdown `minify: { compress: false, mangle: false }`, since 0.2.3-alpha.1) and emits client images as `lib/assets` files served from `/plugins/<package>/assets/...`, so `extract-inline-assets.js`, `minify-client.mjs`, `refresh-build-record.mjs`, the `/container-assets` route and the esbuild pin are deleted; `Connection.authenticatedUrl()` is gone, so the pre-0.2.3 token fallback and the `connection` inject are deleted too. **Not fired:** no headless `openSettingsDocument` fallback, no settings-document config knob, no non-browser login mechanism, and no automatic Plugins card for overlay entries (the client half stays). Doc correction: upstream rejects only the wildcard `--host`; concrete non-loopback literals are supported (the image still listens on loopback behind Caddy by design) |
| `dsh-v0.4.1-alpha.1` | anchor re-check at `dsh-v0.4.1-alpha.1`; 1658 commits since the last logged review (`dsh-v0.3.0-rc.1`) and 356 since `dsh-v0.4.0-rc.1`; simplification triggers and contract anchors re-checked by hand | **No simplification fires.** `settings/describe` still hardcodes `hasDocument: true` and `openSettingsDocument` still has no headless fallback (`packages/api/settings-controller/src/index.ts:106,171`); the launch token is still exposed only through `webserver/entry-url` (no non-browser login mechanism), so the token writer and Caddy redirect stay; overlay plugins are still not auto-listed and no metadata/card API was added, so the client card stays; the web composition still mounts no console exporter (Cordis only buffers in memory), so `exportOwnLogs` stays; `DSH_TELEMETRY_MODE` still defaults to `FEEDBACK,PRODUCT` and the web product-analytics rows are still enabled, so the entrypoint default stays. Upstream moved internal callers to Cordis `ctx.use` / `Fiber.isDisposed`/`isReady`; the plugin's `name`/`inject`/`Config`/`ctx.logger.exporter`/`webserver/entry-url` anchors are unchanged. Doc correction: `rejectParentOptions` no longer exists (removed before `dsh-v0.4.0-rc.1`), so the "`web` alias rejects parent flags" rationale in contract item 4, `container/dsh-web.sh` and `AGENTS.md` was stale; invocation order remains required because launcher flags must precede app flags. Added a simplification trigger for `exportOwnLogs`; `dsh-v0.4.0-rc.1` and `dsh-v0.4.0-rc.2` were released without a logged review. Same-commit plugin cleanups: token-write retries now cover disk writes only, and `settingsController` attaches through `ctx.inject` so token writing no longer depends on that service's activation |

## Update protocol

When a publish fails, or a smoke run reports a failing check, work through:

1. Read the upstream diff (`git diff --name-only <old>..<new>`) and identify which contract item
   changed and why. The failing check id in `smoke-diagnostic.json` names the assertion.
2. For the plugin's upstream API anchors (items 5-6), re-anchor the dependency against the new
   contract. Nothing in the image rewrites upstream build artifacts: the client payload is upstream's
   own output, so a payload regression is fixed upstream or by an explicitly agreed image-side step,
   never by an improvised patch.
3. For items 1-4 and 7, do **not** improvise a workaround; report the drift for human review.
   These define the image's security posture, CLI contract, or telemetry default.
4. Update this document so it describes the new reality, and adjust `tests/smoke.sh` if the
   behavior itself changed. Re-push the tag to retry; the publish pipeline is the only gate.
5. `tests/smoke.sh` is the final gate: nothing is tagged, merged, or released until both
   architectures pass it.
