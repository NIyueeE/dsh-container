# In-Container Podman

Running nested rootless containers inside the dsh container: what the image prepares, what the host
must allow, and which limits do not apply.

The image installs podman with `crun`, `fuse-overlayfs`, `slirp4netns` and `uidmap` and prepares
the runtime for **rootless podman as the `dsh` user**. That is the supported path, and it needs no
privileges beyond the container's own:

- **subuid/subgid carry the `dsh` range exactly once.** Duplicate lines make `newuidmap` build an
  overlapping mapping, which the kernel rejects with `Invalid argument`, and rootless podman
  cannot create its user namespace at all.
- **The image does *not* set `_CONTAINERS_USERNS_CONFIGURED`.** On podman 5.x that variable makes
  the inner podman skip user-namespace creation while its runtime still requires one (`euid != 0`
  → `needsUserns`). The image store and the network backend are never initialized, and every
  store-touching command dies on a nil-pointer panic. Without the variable the inner podman runs
  the standard rootless flow: `unshare` plus setuid `newuidmap` over the subuid range, then a
  fully initialized runtime inside that user namespace.
- **Storage** is fully specified in `/etc/containers/storage.conf`: `driver = "overlay"` together
  with `mount_program = "/usr/bin/fuse-overlayfs"` and explicit `graphroot`/`runroot`. All four
  keys matter, because podman falls back to its compiled-in defaults only while the file is
  *absent*. Once the file exists, a missing key becomes a failure. Without `driver` every single
  podman invocation warns `The storage 'driver' option should be set …`, and without
  `graphroot`/`runroot` *rootful* podman cannot even load its configuration (`runroot must be set`,
  podman 5.4.2). Rootless is unaffected either way. It keeps its own XDG paths (the system
  `graphroot`/`runroot` are ignored for a rootless user) and runs nested containers with working
  outbound networking. Pinning `driver` has one trade-off: the silent fall back to `vfs` is gone.
  On a host where no overlay flavour works, podman now reports an error instead of silently
  turning slow. `mount_program` still covers kernels without user-namespace overlay, and
  `policy.json` accepts any registry.
- **Rootful podman (`sudo podman`) can load its configuration and pull images, but cannot *run*
  containers.** That is a host-invocation limit, not image configuration. crun creates the
  container's device nodes with `mknod`, which needs `CAP_MKNOD`. That capability is missing from
  the container's *bounding* set (`CapBnd`), so it cannot be acquired from inside (`sudo mknod`
  fails with `Operation not permitted`). Rootful then also hits cgroup v2's no-internal-process
  rule, because the container gets its own cgroup namespace, and `--cgroups=disabled` clears that
  step. Enabling rootful would therefore take a host-side `--cap-add=MKNOD` (a genuine privilege
  increase) plus cgroup handling, and that combination is **not** verified end to end. Rootless
  podman needs none of it and is the path this image supports.
- **`/etc/containers/containers.conf`** presets `default_rootless_network_cmd = "slirp4netns"`
  and empties `default_sysctls`. The image does not ship `pasta`, podman 5's preferred rootless
  network command. Debian's default `net.ipv4.ping_group_range` write fatally fails inside a nested
  rootless container, where the nested `/proc/sys` is read-only, and the failure aborts container
  creation.
- **`XDG_RUNTIME_DIR` is provisioned by the entrypoint** (`/run/user/<uid>`, owned by the runtime
  user). Rootless podman cannot start without a writable runtime dir, and a container has no
  login session that would create one. `/etc/bash.bashrc` exports the same default for
  **interactive** `docker exec` shells, which bypass the entrypoint. Non-interactive exec
  (`docker exec dsh sh -c '...'`) does *not* read that file, so scripts must set the variable
  themselves:
  `docker exec dsh bash -lc 'export XDG_RUNTIME_DIR=/run/user/$(id -u); podman run --rm …'`.

What the **host** must still allow (the image cannot do this part):

- `seccomp=unconfined` (+ `apparmor=unconfined` on AppArmor hosts): the inner podman must be able
  to `unshare(2)` a new user namespace, and Docker's and Podman's default seccomp profiles filter
  the relevant `clone`/`unshare` flags. The host kernel must also allow unprivileged user
  namespaces (the default on mainstream distros).
- `/dev/fuse` for the `fuse-overlayfs` storage driver.
- `/dev/net/tun` for the default rootless networking (slirp4netns/pasta open the tap device).
  Without it, run nested containers with `--network=host` or `--network=none`. On the host:
  `ls -l /dev/net/tun` and `modprobe tun` if it is missing.
- **No masked or read-only `/proc` submounts in the dsh container.** Podman 5.x requires this, and
  it is easy to miss. crun mounts a fresh `/proc` inside every nested container, and the kernel
  only allows that inside a user namespace when the container's own `/proc` is fully visible.
  Docker's/Podman's default masked and read-only paths (`/proc/kcore`, `/proc/sys`, …) break that,
  and the nested container fails with `crun: mount proc to proc: Operation not permitted`. Clear
  them on the outer container: Podman `--security-opt unmask=ALL` (Quadlet `Unmask=ALL`), Docker
  `--security-opt systempaths=unconfined`. The same flags keep `/proc/sys` writable, which the
  nested network setup needs.
- `CAP_SYS_ADMIN` + `CAP_NET_ADMIN` are *not* needed by the rootless flow itself (its user
  namespace carries the capabilities). They only matter for the rootful fallback below.

| Host runtime | Working configuration |
|---|---|
| Docker (default, no userns) | `--cap-add=CAP_SYS_ADMIN --cap-add=CAP_NET_ADMIN --security-opt seccomp=unconfined --security-opt apparmor=unconfined --security-opt systempaths=unconfined --device /dev/fuse --device /dev/net/tun`, or `--privileged` |
| Docker with `userns-remap` | same as above (the remapped userns fixes file ownership, not the missing visibility) |
| Podman (rootless host) | `--userns=keep-id --security-opt unmask=ALL --security-opt seccomp=unconfined --device /dev/fuse --device /dev/net/tun`; then run `podman run …` as the `dsh` user inside, with no `sudo` needed |
| Podman (rootful host) | `--security-opt unmask=ALL --cap-add=CAP_SYS_ADMIN --cap-add=CAP_NET_ADMIN --device /dev/fuse --device /dev/net/tun --security-opt seccomp=unconfined --security-opt apparmor=unconfined`, or `--privileged`. **Do not use `--userns=keep-id` here**: as root, keep-id overrides the image's `USER` and runs the container as root, so dsh data lands in `/root/.dsh` (container layer, lost on recreate) instead of the `/home/dsh` volume |
| Quadlet | `Unmask=ALL` (native key, podman 5.x; older podman: `PodmanArgs=--security-opt unmask=ALL`), `AddCapability=CAP_SYS_ADMIN CAP_NET_ADMIN`, `AddDevice=-/dev/fuse`, `AddDevice=-/dev/net/tun`, `SeccompProfile=unconfined`, `PodmanArgs=--security-opt apparmor=unconfined` (the native `AppArmor=` key needs podman ≥ 5.8; `PodmanArgs=--privileged` replaces the whole set); see `examples/dsh.container` |

Verify inside the running container (see also the `XDG_RUNTIME_DIR` note above):

```bash
docker exec dsh bash -lc 'export XDG_RUNTIME_DIR=/run/user/$(id -u); podman run --rm docker.io/library/alpine:3.20 echo nested-ok'
```

Every one of these flags weakens the container boundary (see [security.md](security.md)), so enable
them only where nested containers are needed. Compose/Quadlet snippets are pre-commented
in `examples/compose.yaml` and `examples/dsh.container`. Docker Desktop (macOS/Windows) does not
support nested user namespaces at all, so in-container podman is a Linux-host feature.

Fallbacks when the host cannot provide the above:

- **`sudo podman ...`** (rootful inside the container) skips `newuidmap` entirely, but it still
  needs the unmasked `/proc` and `/dev/fuse` above. Nested containers then hit the outer
  container's own limits: `/sys/fs/cgroup` is read-only (add `--cgroups=disabled`), and the default
  bridge network needs a writable `/proc/sys` (use `--network=host`/`--network=none`). The outer
  container's device cgroup policy can additionally deny device nodes inside the nested container.
  Prefer the rootless flow wherever the host allows user namespaces.
- **`podman --storage-driver vfs ...`** works without `/dev/fuse` (skips fuse-overlayfs) at the
  cost of speed and disk space.

Two limits apply. In single-uid mode everything inside a nested container runs as one uid, so
images that rely on multiple `USER` directives are not mapped correctly. In-container podman is
also a development convenience, not an isolation boundary, and the host flags that enable it
(`--privileged`, unconfined seccomp) weaken the container boundary itself. Turn them on only when
nested containers are needed (see [security.md](security.md)).

### Resource limits inside nested containers

`--memory`, `--cpus`, `--pids-limit` and friends are **not enforced** inside nested containers.
`podman run --memory 64m ...` starts and runs, but the limit is silently ignored, and no compose
or Quadlet flag changes that. A cgroup v2 rule causes this rather than a configuration gap: a
cgroup can either host member processes or distribute controllers to its children, never both.
Every process of this container lives in the root of the container's cgroup namespace, including
everything `docker exec`, the healthcheck and the dsh agent place into it. That root can never
enable controllers, and every cgroup libpod could create below it inherits the same restriction.

The image deliberately does not work around this by emptying and re-seeding the namespace root
(relaying the stack into a child cgroup so the root can distribute controllers). That variant was
implemented and measured end to end. It does make nested `--memory` OOM-kill correctly, but it
also makes the kernel reject every process placement into the namespace root (`EBUSY`), which
breaks `docker exec`, the healthcheck and any host-side `run`/`attach` for as long as it is
enabled. That is an unacceptable trade for unflagged resource limits. Lifting the constraint
requires host-side setup instead: run the outer container with `--cgroupns=host` plus a
delegated, controller-enabled cgroup subtree that the `dsh` user owns. No in-image change can
provide that, so the docs promise the graceful degradation (containers run, limits are ignored)
rather than limits that only work on some hosts.

