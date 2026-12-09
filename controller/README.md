# Unraid 8 controller

On Unraid 8 the farm runs as the `ci-runner-farm` Core plugin
(unraid/core-plugins). The plugin declares this image as a container workload
with Core's `docker_session_broker` runtime-ownership grant. The container
runs the same engine as the Unraid 7 package (`runner-farm.sh`) and creates
the runner containers itself, through the Docker socket Core gives it.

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

- `control/request`: the plugin writes `stop` to drain and remove every
  runner (the engine's `stop`, which also deregisters them from GitHub).
  Removing the file starts the farm again.
- `control/state`: the controller writes `waiting:configuration`, `starting`,
  `running`, `stopping`, `stopped`, `detached` or `failed:<reason>`. Core
  starts the controller as soon as the plugin is active, so it waits for the
  plugin to stage a configuration.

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
