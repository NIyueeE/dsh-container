# Image Tags & Publishing

## Image tags

Each release pushes one multi-platform image (Linux `amd64` + `arm64`) to
`ghcr.io/niyueee/dsh-container` and mirrors the same manifest list to
`docker.io/niyueee/dsh-container`, with three tags in both registries:

| Tag | Source | Description |
|---|---|---|
| `dsh-v*` (e.g. `dsh-v0.2.1-rc.2`) | upstream dsh tags | the release artifact; image tag, release page tag, and built dsh source tag are all the same upstream tag |
| `latest` | semver-newest `dsh-v*` release | points to the newest release; backfills and repairs of older tags never move it; what the examples pull |
| `<commit-sha>` | release builds | names the image published from that repo commit; releases cut from the same commit share it, and the newer one takes it |

The version tag keeps the full `dsh-` prefix and is not published as a bare `v*` tag, so it never
collides with older container-image tags such as `v0.2.2`.

GHCR is the canonical registry named by the in-image provenance stamp. The Docker Hub copy is
published from the same smoke-tested platform digests, not rebuilt; see
[Docker Hub mirror](#docker-hub-mirror-docker_pat).

A `<commit-sha>` tag points at one digest; it does not make a rebuild bit-identical. The in-image
toolchain floats by design (see [build.md](build.md#toolchain-versions-float-by-design)), so
re-running a publish rebuilds with whatever upstream ships at that moment and produces a new digest.
Two releases cut from the same commit share the alias, and the later publish moves it to its own
digest. Pull the `dsh-v*` tag or the digest when you need one specific release or the exact bytes
that passed the smoke gate.

Re-pushing an **older** `dsh-v*` tag is refused: the publish workflow's guard compares the tag with
the newest existing `dsh-v*` tag and stops before building anything, leaving the tag in place for
inspection. Re-pushing the **newest** tag is allowed (that is how a failed publish is retried). An
older tag whose image tag was lost can still be rebuilt through the manual repair dispatch
(see [Repairing a published image tag](#repairing-a-published-image-tag)). An older tag that was
never mirrored here at all can be published with the backfill dispatch
(see [Backfilling a missed release](#backfilling-a-missed-release)); it leaves `:latest` and the
GitHub Release "Latest" on the semver-newest tag.

## Publish workflow (`.github/workflows/publish.yml`)

A release is a tag push: `on: push: tags: ['dsh-v*']` is the only automatic trigger. Pushing the tag
is the manual path; the watcher below pushes it for you when a new upstream tag appears. The
workflow also accepts a manual `workflow_dispatch` with a `tag` input: by default it rebuilds an
already-published tag in place (repair, see
[Repairing a published image tag](#repairing-a-published-image-tag)); with `backfill=true` it
publishes a missed older tag, creating the missing git tag only after smoke passes (see
[Backfilling a missed release](#backfilling-a-missed-release)).

```text
git push origin dsh-v0.2.1-rc.2
        │
        ▼
guard    refuse tags older than the newest dsh-v* ; a rerun always rebuilds
  │
light    tests/validate-static.sh + tests/validate-workflows.sh   (reuses ci.yml)
  │
build    matrix: amd64 + arm64 on native runners, each pushed BY DIGEST (no tag yet)
  │      build-refs collects both digest artifacts into exact image references
  │
smoke    smoke.yml: both architectures, tests/smoke.sh, pure gate → ok
  │
publish  create the missing git tag (backfill only, after smoke)
         imagetools create → GHCR :<tag> + :<sha> (+ :latest when newest)
         assert the merged manifest lists both real platforms (attestations ignored)
         imagetools create → Docker Hub with the same :<tag> + :<sha> (+ :latest when newest)
         assert the Docker Hub platform digests equal GHCR's
         assert :latest did not move for a non-newest tag
         gh release create/edit (--latest=false for a non-newest tag) → close the tracker issue
```

The smoke run pulls **the exact digests that are about to be merged**, so the tested artifact is the
published one. The Docker Hub mirror reuses those platform digest references and is asserted to serve
the same per-platform digests as GHCR before the Release is created. `smoke.yml` never pushes, tags,
or comments; it only reports `ok`.

Failures do not leave a half-published tag behind: when no image tag was created, the `finalize` job
deletes the git tag (after confirming it still points at the same commit and that `:<tag>` does not
exist in GHCR). Once the image tag exists, the tag is kept and only the missing Release is reported.
The orphan check deliberately looks at GHCR only, which is always written first: a Docker Hub mirror
failure keeps the git tag and the GHCR image, and a repair dispatch re-pushes both registries.

The workflow is idempotent: re-running it for the same tag re-merges the same digests and edits the
existing Release. It refuses tags older than the newest `dsh-v*` tag on the push path, leaving them
in place; the repair and backfill dispatches are the explicit overrides for existing older tags.

### Docker Hub mirror (`DOCKER_PAT`)

Every publish mirrors its image to Docker Hub as `docker.io/niyueee/dsh-container`. The publish job
logs in with the repository owner's namespace (lowercased) and the `DOCKER_PAT` repository secret, a
Docker Hub personal access token with **Read & Write** permission. The guard job fails before the
build when the secret is missing, so a release cannot silently become GHCR-only. A Docker Hub
repository is created on the first push using the namespace's default privacy; set that default to
public (or make the repository public afterwards) so users and the README badge can pull from it.
`maintenance.yml` still prunes GHCR only; Docker Hub image versions are not pruned by this
repository.

### Gates

| Gate | Defined in | What it proves | Cost |
|---|---|---|---|
| light | `ci.yml` / `light` | shellcheck, plugin contract, docs links/images/parity, actionlint + zizmor, compose/quadlet, and no image is built | ~1.5 min |
| heavy | `smoke.yml` | the image actually runs: login redirect, session cookie, `/api` fence, plugin boot row and client payload, telemetry default, provenance/OCI labels/platform, both architectures | ~20 min, 2 builds |

`main` pushes always run the light gate and run the heavy gate only when the diff touches the
runtime surface: `Containerfile`, `container/**`, `tests/smoke.sh`, `tests/semver.mjs`,
`tests/newest-upstream.mjs`, `.github/workflows/smoke.yml`. A diff that cannot be computed (force
push, missing base) forces the heavy gate. Pull requests run the light gate only; every publish runs both.

### Release notes

The Release page body is composed at publish time by the `publish` job and contains only:

1. the upstream release notes for the same tag, quoted verbatim in a collapsed `<details>` block
   (fetched through the GitHub API; if the upstream tag has no Release page, only the link is
   emitted),
2. GitHub's auto-generated commit list for this repository (the generate-notes API); both Release
   creation and updates include it.

The upstream notes are the authority on per-version migrations (session-log format, settings/preset
storage, provider configuration), so this repository does not restate them per release, and keeps
this image's own upgrade guidance in durable documentation instead:
[deployment.md](deployment.md) § 5 (the one-way volume rule) and
[§ Upgrading data volumes to the image-owned toolchain](#upgrading-data-volumes-to-the-image-owned-toolchain)
below (the pre-toolchain-layout cleanup commands).

### Tag alignment

For a tag build, one version string flows through the whole release:

- upstream dsh tag `dsh-v0.2.1-rc.2` → release page `dsh-v0.2.1-rc.2` → image tag
  `ghcr.io/niyueee/dsh-container:dsh-v0.2.1-rc.2` (mirrored as
  `docker.io/niyueee/dsh-container:dsh-v0.2.1-rc.2`)
- `Containerfile` checks out that same tag before `pnpm install` / `pnpm run build:official`
- OCI label `org.opencontainers.image.version` = `dsh-v0.2.1-rc.2`, via the `BUILD_VERSION`
  build arg (`latest` for non-release builds, which are never published)

Releases are created by pushing the matching tag to this repository. The upstream watcher below
does it automatically when `RELEASE_PAT` is configured; otherwise (and whenever you want to cut a
release by hand) the commands are:

```bash
git tag dsh-v0.2.1-rc.2
git push origin dsh-v0.2.1-rc.2
```

For local/manual builds, pin directly with `--build-arg DSH_TAG=dsh-v0.2.1-rc.2` (see
[build.md](build.md)).

## Tracking upstream releases

There is no version pin in this repository to bump: pushing the matching upstream tag here is the
release. One scheduled watcher keeps the tags in sync (plus Dependabot for action pins; the
moving base-image tag is intentional):

### Upstream tag watcher (`.github/workflows/upstream-tag.yml`)

Dependabot cannot watch another repository's git tags, so a small scheduled workflow does it.
Running every 30 minutes (`5,35 * * * *`, offset from the top of the hour where Actions' scheduler
is most congested, plus on manual dispatch), it compares the newest `dsh-v*` tag of
`deepseek-ai/deepseek-harness` with the newest `dsh-v*` tag of this repository (semver-aware, so a
stable tag outranks its pre-releases: `dsh-v0.2.1-alpha.5` < `dsh-v0.2.1`). Only the newest upstream
tag is released automatically. Upstream tags newer than this repository's newest tag that were
skipped in the same poll window are listed on the newest tag's tracker issue with a ready-to-run
`backfill=true` dispatch command, and each skipped tag also gets its own tracker issue that stays
open until the tag has a GitHub Release. A missed tag therefore remains visible instead of
disappearing when the newest release closes its tracker issue; when the tags are equal, the watcher
also checks the most recent transition window (upstream tags absent here and newer than this
repository's previous-newest tag) and opens or keeps those per-tag issues, without rescanning the
whole historical backlog. Actions' `schedule` is best-effort queueing and can be delayed; 48 short
polls a day (plus the offset) keep the detection window short without relying on a single daily
slot.

- When upstream is ahead, the watcher opens one tracker issue ("New upstream dsh release
  available: …") with the release-notes link, the upstream diff, and the manual `git tag` / `git
  push` commands. When `RELEASE_PAT` is configured it also creates that tag at the tip of `main`
  and pushes it, which is what starts the publish pipeline, unless the tag already failed a publish
  within the last 24 hours, in which case the watcher stays quiet (that backoff stops a broken tag
  from rebuilding every 30 minutes). Any skipped intermediate tags in the same window are listed
  there with `gh workflow run publish.yml -f tag=<tag> -f backfill=true` and get their own tracker
  issues;
- When the tags are equal, tracker issues whose tag now has a GitHub Release are closed. The same
  run does a release health check on the newest tag: if there is no Release, it opens or keeps
  "Release pipeline not published: `<tag>`" with the latest tag-push `publish.yml` run link and the
  `gh run download` commands. To stay quiet while a publish is still underway, the check skips a tag whose
  `publish.yml` run is queued or in progress, when any publish run is still underway, when the
  repository was pushed within the last 15 minutes (a retry's run may still be queued), or when the
  tag's tracker issue is newer than 15 minutes (a push-to-run creation delay of 2-6 minutes is
  normal). Once the run finishes without a Release, or a tag's tracker issue is older than 15
  minutes and it still has no run, the issue is opened or kept; the issue also carries the
  latest-safe backfill command.

The upstream repository can be overridden with the `DSH_UPSTREAM_REPO` repository variable
(default `deepseek-ai/deepseek-harness`); the publish workflow uses it for the Release notes too.
To re-check on demand, run "Upstream dsh tag watch" → "Run workflow" from the Actions tab.

### Why the watcher needs a PAT

Pushes made with `GITHUB_TOKEN` or a GitHub App installation token do **not** trigger workflows, so a
tag pushed with the built-in token would never start `publish.yml`. `RELEASE_PAT` (fine-grained:
Contents read/write plus **Workflows read/write**) is what makes the watcher's tag push start the
pipeline. Without the secret the watcher only comments the manual commands. The manual path still
works, it is just not automatic. `.github/workflows/pat-trigger-probe.yml` verifies that credential
on demand.

### Diagnosing a failed publish

Every smoke run uploads `smoke-diagnostic-amd64` / `smoke-diagnostic-arm64` (JSON + Markdown + the
full log, 14 days) and appends the Markdown to the job summary. The JSON carries the failing check
id, its message, per-check timings, the last 60 log lines of each container, and a reproduce command.
Command failures that no assertion named reach the same diagnostic path.
A failed publish downloads the two artifacts into separate directories (never merged), so both
architectures' failed checks appear in the one tracker-issue status comment.

```bash
gh run view <run-id> --log-failed
gh run download <run-id> -n smoke-diagnostic-amd64 -D ./diag
jq '.failed_check, .message' ./diag/smoke-diag/smoke-diagnostic.json
```

A failed tag-push publish also PATCHes one status comment on the tracker issue for that tag ("New
upstream dsh release available: `<tag>`") with the same information, so the issue is the first place
to look; repair and backfill dispatches do not touch the tracker issue and report on the workflow
run instead. CI smoke failures on `main` deliberately post no issue comment. Use the commands
above.

### Retrying a failed publish

Fix the cause, then push the tag again (the cleanup deleted it, so this creates it rather than
force-moving it):

```bash
git tag -f dsh-v0.2.1-rc.2 <fixed-commit>
git push -f origin dsh-v0.2.1-rc.2
```

The watcher's 24-hour backoff only affects its own automatic re-tagging; a manual push always works.
A failed backfill never creates the git tag before smoke passes, so re-dispatching with
`backfill=true` is the retry path.

### Repairing a published image tag

An image tag in GHCR or Docker Hub can be lost while its git tag and GitHub Release stay intact, for
example when a registry cleanup deletes the per-platform manifests of a multi-arch index. The release
can be rebuilt from the same upstream commit through the workflow's manual dispatch:

```bash
gh workflow run publish.yml --repo niyueee/dsh-container -f tag=dsh-v0.2.2-rc.5
```

A dispatch run differs from a tag push on purpose:

- the downgrade guard is skipped, because the tag is named explicitly rather than inferred from the
  pushed ref; the tag must already exist and match `dsh-v*`, otherwise the run fails closed;
- the build checks out **the tag's own commit** (resolved by the guard) instead of the branch the
  dispatch was started from;
- `:<tag>` and `:<sha>` are re-merged in both registries, `:latest` moves only when the repaired tag
  already is the newest, the Release is left untouched, and `finalize` is disabled so a failed repair
  can never delete the git tag.

The rebuilt image is not the artifact that was originally released: the in-image toolchain floats
(see [build.md](build.md#toolchain-versions-float-by-design)), so use it only to restore a tag that
cannot be pulled. A healthy release does not need it.

### Backfilling a missed release

The watcher releases only the newest upstream tag in each poll window, so a tag published in the
same window as a newer one is reported on the tracker issue but not released automatically. Publish
one of those tags later without moving `:latest` or the Release "Latest":

```bash
gh workflow run publish.yml --repo niyueee/dsh-container -f tag=dsh-v0.4.0-rc.2 -f backfill=true
```

A backfill run differs from both a tag push and a repair:

- the tag must exist upstream, but it does not need to exist in this repository yet; the run is
  dispatched from `main`, builds the dispatched `main` commit, and creates the missing git tag only
  **after** both architectures pass smoke, so a failed build leaves no tag behind (a failure in a
  later merge/Release step keeps the tag, and a re-dispatch retries from its commit);
- if the tag already exists (for example after a partial failure, or to add a missing Release to an
  older tag), the run builds **the tag's own commit** instead and simply creates or updates the
  Release;
- the same light + build + smoke gates run, `:<tag>` and `:<sha>` are merged, the Release gets the
  usual upstream notes, and the tracker issue is closed;
- `:latest` and the GitHub Release "Latest" move only when the backfilled tag is actually the
  semver-newest `dsh-v*` tag. The workflow asserts that both are unchanged before it succeeds, so a
  `dsh-v0.4.0-rc.2` backfill leaves them on `dsh-v0.4.1-alpha.1`.

Because the missing tag is created from the dispatched `main` commit, its `:<sha>` alias belongs to
that commit. If that commit already owns a `:<sha>` alias from an earlier release, the backfill moves
it under the same accepted shared-commit rule as any re-publish from that commit; dispatch after
`main` has advanced when you need a distinct alias. A tag push for an older tag is still refused;
backfill is the explicit, latest-safe override.

### Dependabot (`.github/dependabot.yml`)

Weekly version updates for the dependencies that are pinned in this repository:

- `github-actions`: the action pins in every workflow (`actions/checkout`, `actions/cache`,
  `docker/*`, `actions/upload-artifact`, `actions/download-artifact`).

The base image deliberately follows the moving `debian:13-slim` tag and lives behind an `ARG`, which
Dependabot's `docker` ecosystem cannot update; there is intentionally no `docker` update entry.
Pass `BASE_IMAGE` as an explicit digest when you need a one-off forensic rebuild; reproducible
builds are not a goal of this repository (see
[build.md](build.md#toolchain-versions-float-by-design)). uv switched to the official installer
script, so it is likewise not managed by Dependabot.

Upstream dsh tags are intentionally *not* covered by Dependabot. It has no ecosystem for watching
another repository's git tags; that is the watcher workflow's job.

## Upgrading data volumes to the image-owned toolchain

The image carries the whole toolchain (uv/pnpm in `/usr/local/bin`, Rust toolchains in
`/opt/rust`, dsh in `/opt/deepseek-harness`) and the `/home/dsh` volume holds only data and caches.
Volumes created by older images still hold seeded toolchain copies (`~/.local/bin` uv/uvx, the
pnpm prefix under `~/.local/share/pnpm`, rustup proxies in `~/.cargo/bin`, and the `~/.rustup`
tree). They are inert: PATH prefers the image-owned binaries, so the copies can never shadow them.
They do waste space (~1GB for `~/.rustup`). Remove them manually inside the container if desired:

```bash
rm -rf ~/.local/bin/uv ~/.local/bin/uvx ~/.local/bin/pnpm \
       ~/.local/share/pnpm/lib/node_modules/pnpm ~/.local/share/pnpm/bin/pnpm
# only if you keep no custom toolchains (~/.rustup is ~1GB):
rm -rf ~/.rustup ~/.cargo/bin/cargo ~/.cargo/bin/rustc ~/.cargo/bin/rustdoc \
       ~/.cargo/bin/rustup ~/.cargo/bin/rust-gdb ~/.cargo/bin/rust-lldb \
       ~/.cargo/bin/rust-lldb-server
```

Caches (`~/.cargo/registry`, `~/.local/share/uv`, the pnpm store), `~/.dsh`, and user-installed
tools stay on the volume unchanged.

## Cleaning up published images

Deleting package versions requires the `read:packages` / `delete:packages` scopes on the token
(`gh auth refresh -h github.com -s read:packages,write:packages,delete:packages` to add them):

```bash
# 1. list all versions (confirm before deleting)
gh api /user/packages/container/dsh-container/versions \
  --jq '.[] | "\(.id)  \(.name)  tags=\([.metadata.container.tags[]] | join(","))"'

# 2. delete every version
gh api /user/packages/container/dsh-container/versions --jq '.[].id' | while read -r id; do
  gh api --method DELETE "/user/packages/container/dsh-container/versions/$id" >/dev/null \
    && echo "deleted version $id"
done
```

- Deleting **versions** keeps the package; the next release tag recreates `dsh-v*` + `<sha>` +
  `latest`.
- Deleting the **whole package** removes its settings too; after recreating the package, set its
  visibility in the GitHub package settings if public pulls are needed.

These commands cover GHCR only. Docker Hub tags are not removed by `maintenance.yml` or by this
cleanup recipe; delete them in Docker Hub (or through its API) when they are no longer needed.
