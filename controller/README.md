# CI Runner Farm controller

The containerized controller and the host package share the same engine
(`runner-farm.sh`). The controller creates runner containers through the
Docker socket provided by its host workload.

## Contract with the plugin

The plugin sets these variables on the workload:

| Variable | Meaning |
| --- | --- |
| `CRF_CFGDIR` | Directory holding `ci-runner-farm.cfg` and the GitHub credential files (`token`, or `github-app-key.pem` with `GH_APP_*` in the config). |
| `CRF_RUNDIR` | The engine's runtime directory. |
| `CRF_CONTROL_DIR` | Control files shared with the plugin. |
| `CRF_CONTAINER_PARENT_LABEL` | `net.unraid.plugin.workload.parent=ci-runner-farm/controller`. Core's broker contract requires this label on every child container; the image's `docker` wrapper adds it to each `docker run` and `docker create`. |

All three sit under Core's plugin runtime root,
`/run/unraid/plugin-workloads/ci-runner-farm`. Core mounts that root at the
same path on the host and in the container. Docker resolves bind sources on
the host, so every path the engine passes to `docker run` must be a host path:
`CACHE_ROOT` comes from a host-storage binding that Core also mounts at the
same path, and the DinD job-completed hook is staged under `CRF_RUNDIR`
(`CRF_JOB_CLEANUP_SCRIPT`).

Control files:

- `control/request`: the plugin writes `stop <id>` to drain the farm. The
  controller stops local replacement, withdraws live organization runners
  from GitHub routing, and waits for jobs to finish before removal. Removing
  the request starts the farm again.
- `control/state`: the controller writes `waiting:configuration`, `starting`,
  `running`, `degraded:<reason>`, `stopping`, `stopped`, `detached` or
  `failed:<reason>`. Core starts the controller as soon as the plugin is
  active, so it waits for the plugin to stage a configuration.
- `control/heartbeat`: seconds since the epoch, written every poll, so the
  plugin can tell a live state from one left by a controller that died.
- `control/stop-result`: the request ID and its `stopped` or `failed`
  result. The plugin checks the ID and heartbeat before reporting completion.

Set `RUNNER_DRAIN_GROUP_ID` to the numeric ID of an organization runner
group with selected repository access and an empty repository list. The
controller verifies this policy before moving each live runner. Use an
organization-scoped GitHub App with write access to self-hosted runners.
Both ephemeral and persistent organization runners can use this group.
During graceful Stop, repository-scoped runners must exit before the
controller can remove them. Multi-repository autoscaling separately withdraws
an idle registration from GitHub and verifies its absence and local worker
state before stopping the listener.
The Stop request also fences creation and restart of any runner while the
controller waits for the fleet lock. For organization runners, Start checks
that the configured drain group currently has no repository access.

Core passes its mounted cache folder as `CRF_BOUND_CACHE_ROOT`. The Docker
wrapper adds that path to the controller-created containers' ownership labels.
If the saved runtime snapshot points elsewhere, restore the previous binding
and Stop before changing the folder. Stop any older fleet with its current
controller before switching images or migrating from the host package.

If the 15-minute drain runs out of time, it keeps the stop request and
leaves unfinished runners in place. Retry Stop after resolving the reported
failure.

Before each start, if the farm uses the built-in runner image
(`IMAGE_SOURCE` is not `remote`) and `ci-runner-farm-runner:latest` is
missing, the controller runs the engine's `build-image` once. On Unraid 7 the
package builds it at install and whenever Docker starts.

A failed start is reported as `failed:<reason>` and retried with backoff (30 s
doubling to 10 minutes), because GitHub or the pool may not be ready at boot.
A partial start keeps what it started; the retry fills the missing slots. If
runners exist without the engine's lifecycle daemon (a scale-up from zero
starts it last), the controller starts it, and reports `degraded:<reason>`
only if that fails. Failures never stop runners; a stop request works from any
state.

## Engine variables the controller sets

The controller runs the engine with these variables. The Unraid 7 package
leaves them unset, so it keeps the defaults.

| Variable | Value | Effect |
| --- | --- | --- |
| `CRF_FIREWALL` | `unmanaged` | The engine never changes iptables rules (the broker grant has no `NET_ADMIN`). Default `managed`. |
| `CRF_HOST_VIEW` | `docker` | The engine learns host facts only through the Docker socket. Default `host`, which reads them directly. See below. |
| `CRF_JOB_CLEANUP_SCRIPT` | `<CRF_RUNDIR>/host-helpers/runner-job-cleanup.sh` | The DinD job-completed hook, on a host-visible path. |
| `CRF_HISTORY_FILE` | `<CACHE_ROOT>/.controller/recommendations.history` | Recommendation history on the bound pool folder. |

Core's broker grant gives the controller the Docker socket, the host network
and the host PID namespace, but no `/dev/kvm` and a private cgroup namespace.
For an organization-scoped GitHub farm, the engine rereads the single-fleet or named-pool
ceiling on each tick. If a lower ceiling leaves a slot above it, the
controller uses the existing GitHub drain group to withdraw that one
registration. It waits for the job to finish before removing the runner.
Other pools and in-range slots keep working. An already withdrawn runner
finishes retirement even if the ceiling rises again. The controller can
then reuse that slot with the current settings. Scale-down keeps the
retired slot's local cache.

With `CRF_HOST_VIEW=docker`:

- **KVM.** For runners with the `kvm` label, the engine runs a short-lived
  probe container, `docker run --rm --pull=never --network=none --device
  /dev/kvm --label net.unraid.ci-runner-farm.role=kvm-probe --entrypoint stat
  <runner image> -c '%a %g' /dev/kvm`, bounded by `CRF_KVM_PROBE_TIMEOUT`
  (120 s, then killed 5 s later; a timed-out or killed probe container is
  removed). Docker creates the device node with the host device's mode and
  group, so the Unraid 7 rule applies: `/dev/kvm` must be group read-write,
  and runners get its group with `--group-add`.
  - **Image.** The controller finds its own image through Core's workload
    labels (`net.unraid.plugin.id`, `net.unraid.plugin.workload.id`) and
    passes it as `CRF_KVM_PROBE_IMAGE`. It is small and already local, and it
    ships `stat`. A runner image can be tens of GB: on a test guest, creating
    a container from the 34 GB built-in runner image took about 40 s, longer
    than any reasonable probe timeout. Without exactly one match, the probe
    falls back to the runner image, which must then provide `stat`; the
    timeout (`CRF_KVM_PROBE_TIMEOUT`, 120 s) allows for that.
  - **Labels.** The probe carries no `net.unraid.ci-runner-farm.managed`
    label, so the engine never treats it as a runner (the docker wrapper still
    adds Core's parent label).
  - **Caching.** A success is reused for `CRF_KVM_PROBE_TTL` (10 minutes) in
    an engine process, so a start probes once however many runners it
    creates, and a long-lived daemon still notices a changed device. A failure
    is reused for `CRF_KVM_PROBE_RETRY` (60 s). A failure stops the runner
    with `runner label kvm requires group-writable /dev/kvm (<probe reason>)`.
  - **Fingerprint.** When the host has no usable `/dev/kvm` (Docker reports no
    such device, or it is not group read-write), the config fingerprint reads
    `missing`, as Unraid 7's host check does. When only the probe itself
    failed (timeout, Docker error, missing image), the fingerprint keeps the
    last group a probe saw (`$RUNDIR/kvm-gid.last`, replaced atomically), so
    healthy kvm runners are not recycled.
- **CPU pinning.** Load-aware placement needs each runner's CPU time. The
  engine reads `cpu_stats.cpu_usage.total_usage` from the Docker Engine API
  (`GET /containers/<id>/stats?stream=false&one-shot=true` with `curl
  --unix-socket` on the socket in `DOCKER_HOST`, default
  `/var/run/docker.sock`) instead of the host's `cpu.stat`. Requests run
  `CRF_DOCKER_STATS_PARALLEL` (8) at a time, each limited to
  `CRF_DOCKER_STATS_TIMEOUT` (3 s); a runner whose stats cannot be read is
  left out of the sample, as an unreadable `cpu.stat` is. The CPU topology
  still comes from `/sys/devices/system/cpu`, which a container can read.

`CFGDIR` is RAM here, so the controller points the engine's recommendation
history (`CRF_HISTORY_FILE`) at `<CACHE_ROOT>/.controller/` on the bound pool
folder. `CACHE_ROOT` must be a folder under `/mnt/<pool>/`, not a `/mnt/user`
share (the engine's own rule).

`SIGTERM` exits without touching the runners. Core gives a workload at most
25 seconds to stop, which is too short to drain a fleet, so a Core stop or
restart leaves ephemeral runners to finish their job, and the next start
adopts them. A full stop goes through `control/request`.

## Build

```sh
docker build --platform linux/amd64 --file controller/Dockerfile \
  --tag ci-runner-farm-controller:dev .
```

`tests/controller-entrypoint.sh` checks the control-file contract with a fake
engine. The `Controller image` workflow publishes
`ghcr.io/unraid/ci-runner-farm-controller:<commit>` from `main`.

## Not supported in the controller yet

The controller reports these settings as unsupported by name.

The controller uses an owned Docker bridge when `NETWORK_ISOLATION=isolate`.
Use this mode for trusted jobs. A bridge does not filter traffic to the
host or LAN. `NETWORK_ISOLATION=strict` requires host firewall access and
is refused by the controller, which runs with `CRF_FIREWALL=unmanaged`.

`STORAGE_START_GUARD=true` requires the host to publish Docker capacity at
`control/docker-capacity` as a single line, `v1 <epoch-seconds> <available-bytes>
<available-inodes>`, where `unlimited` is allowed for inodes. The controller
refuses new runner starts if the sample is missing, invalid, more than 20
seconds old, or below the configured floor. It also checks the actual cache,
workspace and runner backing filesystems before admission.

These would create containers on the host daemon without Core's parent label:

- `SHARE_DOCKER_SOCK`;
- `CI_PROVIDER=gitlab`.

Uninstalling the plugin while the farm runs leaves runners running, because
Core has no uninstall hook distinct from an ordinary unload. Run the plugin's
`stop` first.
