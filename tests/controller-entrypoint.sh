#!/usr/bin/env bash
# Exercises the containerized controller (controller/entrypoint.sh) with a fake
# engine and a fake docker, and the image's docker wrapper:
# 1. waits for a staged configuration, starts, writes a heartbeat; a "stop"
#    request stops through the engine; clearing it starts again; SIGTERM
#    detaches without stopping runners;
# 2. a stop request present at startup stops runners an earlier controller
#    left behind;
# 3. a failed start is retried, never stops runners, and recovers;
# 4. a missing lifecycle daemon is fine with no runners; with runners the
#    controller starts it, and reports degraded only if that does not help;
# 5. settings the controller cannot honour are refused by name, parsed as the
#    engine parses them; CPU pinning and the kvm label start, with the engine
#    told to learn host facts through Docker; a slow engine start keeps the
#    heartbeat fresh;
# 6. the recommendation history moves to the bound cache folder; a missing
#    built-in runner image is built before the start;
# 7. a missing or malformed parent label stops the controller;
# 8. the docker wrapper labels created containers, fails closed without a
#    label, and passes everything else through.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
pid=""
cleanup() { [ -n "$pid" ] && kill "$pid" 2>/dev/null; rm -rf -- "$work"; }
trap cleanup EXIT
printf '#!/bin/sh\necho hook\n' >"$work/hook.sh"
cat >"$work/engine" <<ENGINE
#!/usr/bin/env bash
echo "\$1" >>"$work/calls"
case "\$1" in
  stop-drained)
    printf '%s\n' "\$CRF_CFGDIR" "\${CRF_GITHUB_APP_TOKEN_FILE:-unset}" >"$work/drain-env"
    exit "\$(cat "$work/stop-rc" 2>/dev/null || echo 0)" ;;
  start)
    printf '%s\n' "\${CRF_HISTORY_FILE:-unset}" >"$work/history-env"
    printf '%s\n' "\${CRF_HOST_VIEW:-unset}" >"$work/host-view-env"
    printf '%s\n' "\${CRF_KVM_PROBE_IMAGE:-unset}" >"$work/probe-image-env"
    exit "\$(cat "$work/start-rc" 2>/dev/null || echo 0)" ;;
  lifecycle-status) cat "$work/lifecycle" 2>/dev/null || echo "running (pid 1)" ;;
  lifecycle-start) [ -e "$work/lifecycle-start-fixes" ] && echo "running (pid 2)" >"$work/lifecycle" ;;
  autoscale-ensure) [ ! -e "$work/autoscale-broken" ]; exit \$? ;;
esac
exit 0
ENGINE
cat >"$work/docker" <<DOCKER
#!/bin/sh
if [ "\$1 \$2" = "image inspect" ]; then [ ! -e "$work/no-builtin-image" ]; exit; fi
case "\$*" in
  "ps -q --no-trunc --filter label=net.unraid.plugin.id=ci-runner-farm --filter label=net.unraid.plugin.workload.id=controller")
    [ -e "$work/no-self" ] || printf '%064d\n' 7; exit 0 ;;
  "inspect -f {{.Image}} "*) printf 'sha256:%064d\n' 9; exit 0 ;;
esac
cat "$work/managed" 2>/dev/null || true
DOCKER
chmod +x "$work/engine" "$work/hook.sh" "$work/docker"

fail() { echo "FAIL: $*" >&2; echo "--- log" >&2; cat "$work/log" >&2 2>/dev/null; exit 1; }
wait_for() { # file expected
  local _
  for _ in $(seq 1 100); do
    [ "$(cat "$1" 2>/dev/null)" = "$2" ] && return 0
    sleep 0.05
  done
  fail "$1 is '$(cat "$1" 2>/dev/null)', expected '$2'"
}
count() { if [ -f "$work/calls" ]; then grep -cx "$1" "$work/calls" || true; else echo 0; fi; }
wait_count() { # verb at-least
  local _
  for _ in $(seq 1 100); do [ "$(count "$1")" -ge "$2" ] && return 0; sleep 0.05; done
  fail "engine $1 called $(count "$1") times, expected at least $2"
}
launch() {
  : >"$work/log"
  CRF_CFGDIR="$work/config" CRF_RUNDIR="$work/run" CRF_CONTROL_DIR="$work/control" \
  CRF_BOUND_CACHE_ROOT="$work/cache" \
  CRF_CONTAINER_PARENT_LABEL="${PARENT_LABEL-net.unraid.plugin.workload.parent=ci-runner-farm/controller}" \
  CRF_CONTROLLER_ENGINE="$work/engine" CRF_CONTROLLER_HOOK_SOURCE="$work/hook.sh" \
  CRF_CONTROLLER_DOCKER="$work/docker" CRF_CONTROLLER_POLL_SECONDS=0.05 \
  CRF_CONTROLLER_LIFECYCLE_CHECK_EVERY=2 CRF_CONTROLLER_RETRY_MIN_POLLS=2 CRF_CONTROLLER_RETRY_MAX_POLLS=4 \
  CRF_CONTROLLER_STOP_WAIT_SECONDS=2 CRF_CONTROLLER_STOP_POLL_SECONDS=0.05 \
    bash controller/entrypoint.sh >>"$work/log" 2>&1 &
  pid=$!
}
terminate() { kill -TERM "$pid"; wait "$pid" || true; pid=""; }
reset() {
  rm -rf -- "$work/config" "$work/control" "$work/run" "$work/drain-config" "$work/calls" "$work/start-rc" "$work/stop-rc" \
    "$work/lifecycle" "$work/lifecycle-start-fixes" "$work/managed" "$work/history-env" "$work/host-view-env" "$work/cache" "$work/no-builtin-image" "$work/no-self" "$work/probe-image-env"
  mkdir -p "$work/config"
}
config() { printf '%s\n' "CACHE_ROOT=\"$work/cache\"" "$@" >"$work/config/ci-runner-farm.cfg"; }

# 1.
reset
launch
wait_for "$work/control/state" waiting:configuration
config 'CI_PROVIDER="github"'
wait_for "$work/control/state" running
[ -x "$work/run/host-helpers/runner-job-cleanup.sh" ] || fail "hook not staged"
[ -s "$work/control/heartbeat" ] || fail "no heartbeat"
request_id=0123456789abcdef0123456789abcdef
mkdir "$work/drain-config"
printf '%s\n' 'GH_APP_INSTALLATION_ID="222"' >"$work/drain-config/ci-runner-farm.cfg"
printf '%s\n' 'stale' >"$work/run/drain-github-token"
echo 75 >"$work/stop-rc"
printf 'stop %s\n' "$request_id" >"$work/control/request"
wait_for "$work/control/state" stopping
wait_count stop-drained 1
[ ! -e "$work/control/stop-result" ] || fail "reported completion while a runner was still draining"
echo 0 >"$work/stop-rc"
wait_for "$work/control/state" stopped
wait_for "$work/control/stop-result" "$request_id stopped"
wait_for "$work/drain-env" "$(printf '%s\n' "$work/drain-config" "$work/run/drain-github-token")"
[ ! -e "$work/run/drain-github-token" ] || fail "drain credential cache remained"
stop_calls="$(count stop-drained)"
rm -f "$work/control/request"
wait_count start 2
wait_for "$work/control/state" running
terminate
[ "$(cat "$work/control/state")" = detached ] || fail "SIGTERM state is '$(cat "$work/control/state")'"
[ "$(count stop-drained)" = "$stop_calls" ] || fail "SIGTERM stopped the runners"

# A replaced controller must honour a result for the retained request without
# replaying the drain. A new ID still runs the drain, even after a failure.
for outcome in stopped failed; do
  reset
  config 'CI_PROVIDER="github"'
  mkdir "$work/control"
  printf 'stop %s\n' "$request_id" >"$work/control/request"
  printf '%s %s\n' "$request_id" "$outcome" >"$work/control/stop-result"
  launch
  case "$outcome" in
    stopped) wait_for "$work/control/state" stopped ;;
    failed) wait_for "$work/control/state" 'failed:runner drain incomplete (see the controller log)' ;;
  esac
  [ "$(count start)" = 0 ] || fail "restarted a settled farm"
  [ "$(count stop-drained)" = 0 ] || fail "replayed a settled $outcome request"
  retry_id=fedcba9876543210fedcba9876543210
  printf 'stop %s\n' "$retry_id" >"$work/control/request"
  wait_for "$work/control/stop-result" "$retry_id stopped"
  [ "$(count stop-drained)" = 1 ] || fail "did not drain exactly once for the new request"
  terminate
done

# Malformed receipts cannot settle a request that Core still sees as pending.
for fixture in truncated extra-newline symlink symlink-to-directory; do
  reset
  config 'CI_PROVIDER="github"'
  mkdir "$work/control"
  printf 'stop %s\n' "$request_id" >"$work/control/request"
  case "$fixture" in
    truncated) printf '%s stopped' "$request_id" >"$work/control/stop-result" ;;
    extra-newline) printf '%s stopped\n\n' "$request_id" >"$work/control/stop-result" ;;
    symlink)
      printf '%s stopped\n' "$request_id" >"$work/linked-stop-result"
      ln -s "$work/linked-stop-result" "$work/control/stop-result"
      ;;
    symlink-to-directory)
      mkdir -p "$work/linked-stop-directory"
      ln -s "$work/linked-stop-directory" "$work/control/stop-result"
      ;;
  esac
  launch
  wait_count stop-drained 1
  printf '%s stopped\n' "$request_id" >"$work/expected-stop-result"
  for _ in $(seq 1 100); do
    [ ! -L "$work/control/stop-result" ] && cmp -s "$work/control/stop-result" "$work/expected-stop-result" && break
    sleep 0.05
  done
  if [ -L "$work/control/stop-result" ] || ! cmp -s "$work/control/stop-result" "$work/expected-stop-result"; then
    fail "did not replace $fixture with a complete result"
  fi
  terminate
done

reset
config 'CI_PROVIDER="github"'
mkdir -p "$work/control/stop-result"
printf 'stop %s\n' "$request_id" >"$work/control/request"
launch
wait_for "$work/control/state" "failed:cannot publish runner drain result for $request_id"
[ -z "$(find "$work/control/stop-result" -mindepth 1 -print -quit)" ] || fail "moved the receipt inside a directory"
[ "$(count stop-drained)" = 1 ] || fail "replayed an unpublished result without a retry"
terminate

# 2.
reset
config 'CI_PROVIDER="github"'
mkdir -p "$work/control"; echo stop >"$work/control/request"
launch
wait_for "$work/control/state" stopped
wait_count stop-drained 1
wait_for "$work/control/stop-result" "stop stopped"
wait_for "$work/drain-env" "$(printf '%s\n' "$work/config" "$work/run/drain-github-token")"
[ "$(count start)" = 0 ] || fail "started while a stop was requested"
terminate

# Core can replace the controller after a cache rebind while the RAM snapshot
# still names the previous folder. Neither Start nor Stop may use that path.
reset
config 'CI_PROVIDER="github"' "CACHE_ROOT=\"$work/previous-cache\""
launch
wait_for "$work/control/state" 'failed:restore the Core cache binding before changing a running farm'
printf 'stop %s\n' "$request_id" >"$work/control/request"
wait_for "$work/control/stop-result" "$request_id failed"
[ "$(count start)" = 0 ] || fail "started with stale cache binding"
[ "$(count stop-drained)" = 0 ] || fail "drained with stale cache binding"
terminate

# 3.
reset
config 'CI_PROVIDER="github"'
echo 1 >"$work/start-rc"
launch
wait_for "$work/control/state" "failed:engine start failed, retrying (see the controller log)"
wait_count start 2
[ "$(count stop-drained)" = 0 ] || fail "a failed start stopped runners"
echo 0 >"$work/start-rc"
wait_for "$work/control/state" running
terminate

# 4.
reset
config 'CI_PROVIDER="github"'
echo stopped >"$work/lifecycle"
launch
wait_for "$work/control/state" running
wait_count lifecycle-status 2
[ "$(count lifecycle-start)" = 0 ] || fail "started the daemon with no runners"
echo abc123 >"$work/managed"
wait_for "$work/control/state" "degraded:lifecycle daemon is not running"
[ "$(count stop-drained)" = 0 ] || fail "a missing daemon stopped runners"
touch "$work/lifecycle-start-fixes"
wait_for "$work/control/state" running
terminate

reset
config 'CI_PROVIDER="github"' 'AUTOSCALE="true"'
touch "$work/autoscale-broken"
launch
wait_for "$work/control/state" "degraded:autoscale daemon is not running"
rm -- "$work/autoscale-broken"
wait_for "$work/control/state" running
[ "$(count start)" = 1 ] || fail "restarted the farm to recover autoscaling"
terminate

# 5.
reset
config 'CI_PROVIDER="gitlab"' ' SHARE_DOCKER_SOCK="true"' ' NETWORK_ISOLATION=strict' \
  ' CPU_PINNING="true"' 'RUNNER_POOLS="v3|build|general-build|unraid,build,kvm|9|9|18|1|4|16g|img"'
launch
wait_for "$work/control/state" "failed:unsupported controller settings: CI_PROVIDER=gitlab SHARE_DOCKER_SOCK NETWORK_ISOLATION=strict"
[ "$(count start)" = 0 ] || fail "started an unsupported configuration"
terminate
# Each one alone is refused too.
for refused in 'CI_PROVIDER="gitlab"|CI_PROVIDER=gitlab' 'SHARE_DOCKER_SOCK="true"|SHARE_DOCKER_SOCK' \
  'NETWORK_ISOLATION="strict"|NETWORK_ISOLATION=strict'; do
  reset
  config 'CI_PROVIDER="github"' "${refused%%|*}"
  launch
  wait_for "$work/control/state" "failed:unsupported controller settings: ${refused#*|}"
  [ "$(count start)" = 0 ] || fail "started with ${refused%%|*}"
  terminate
done
# The engine can now use Core capacity and a dedicated bridge.
reset
config 'CI_PROVIDER="github"' ' CPU_PINNING="true"' 'RUNNER_LABELS="self-hosted,kvm"' \
  'STORAGE_START_GUARD="true"' 'STORAGE_START_MIN_BYTES="1000"' 'STORAGE_START_MIN_INODES="10"' \
  'NETWORK_ISOLATION="isolate"' \
  'RUNNER_POOLS="v3|build|general-build|unraid,build,kvm|9|9|18|1|4|16g|img"'
launch
wait_for "$work/control/state" running
[ "$(cat "$work/host-view-env")" = docker ] || fail "engine host view is $(cat "$work/host-view-env")"
terminate

# 5b.
reset
config 'CI_PROVIDER="github"'
cat >"$work/engine-slow" <<SLOW
#!/usr/bin/env bash
if [ "\$1" = start ]; then sleep 1; fi
exec "$work/engine" "\$@"
SLOW
chmod +x "$work/engine-slow"
: >"$work/log"
CRF_CFGDIR="$work/config" CRF_RUNDIR="$work/run" CRF_CONTROL_DIR="$work/control" \
CRF_BOUND_CACHE_ROOT="$work/cache" \
CRF_CONTAINER_PARENT_LABEL=net.unraid.plugin.workload.parent=ci-runner-farm/controller \
CRF_CONTROLLER_ENGINE="$work/engine-slow" CRF_CONTROLLER_HOOK_SOURCE="$work/hook.sh" \
CRF_CONTROLLER_DOCKER="$work/docker" CRF_CONTROLLER_POLL_SECONDS=0.05 \
  bash controller/entrypoint.sh >>"$work/log" 2>&1 &
pid=$!
wait_for "$work/control/state" starting
sleep 0.2
rm -f "$work/control/heartbeat"
sleep 0.3
grep -qx starting "$work/control/state" || fail "start finished too early for this check"
[ -s "$work/control/heartbeat" ] || fail "heartbeat not refreshed during a slow start"
wait_for "$work/control/state" running
terminate

# 6.
reset
mkdir -p "$work/cache"
config 'CI_PROVIDER="github"' "CACHE_ROOT=\"$work/cache\""
launch
wait_for "$work/control/state" running
[ "$(cat "$work/history-env")" = "$work/cache/.controller/recommendations.history" ] || fail "history env is $(cat "$work/history-env")"
terminate

# 6b. a missing built-in runner image is built once before the start; a farm
#     that pulls a remote image, or already has the built-in one, is not.
reset
touch "$work/no-builtin-image"
config 'CI_PROVIDER="github"'
launch
wait_for "$work/control/state" running
[ "$(sed -n '1,2p' "$work/calls" | tr '\n' ' ')" = "build-image start " ] || fail "calls were $(tr '\n' ' ' <"$work/calls")"
terminate
reset
touch "$work/no-builtin-image"
config 'CI_PROVIDER="github"' 'IMAGE_SOURCE="remote"' 'IMAGE="ghcr.io/example/runner:1"'
launch
wait_for "$work/control/state" running
[ "$(count build-image)" = 0 ] || fail "a remote-image farm built the built-in image"
terminate
# A remote source with no IMAGE runs the built-in image, so it is built.
reset
touch "$work/no-builtin-image"
config 'CI_PROVIDER="github"' 'IMAGE_SOURCE="remote"'
launch
wait_for "$work/control/state" running
[ "$(count build-image)" = 1 ] || fail "a remote source without IMAGE did not build the built-in image"
terminate
reset
touch "$work/no-builtin-image"
config 'CI_PROVIDER="github"' 'IMAGE_SOURCE="remote"' 'RUNNER_MODE="pools"' \
  'RUNNER_POOLS="v3|remote|build|unraid,build|1|1|2|1|4|16g|ghcr.io/example/runner:1;v3|local|build|unraid,local|1|1|2|1|4|16g|builtin"'
launch
wait_for "$work/control/state" running
[ "$(count build-image)" = 1 ] || fail "a pool on the built-in image did not build it"
terminate
# Pools mode ignores the top-level source, and only the image field counts.
reset
touch "$work/no-builtin-image"
config 'CI_PROVIDER="github"' 'RUNNER_MODE="pools"' \
  'RUNNER_POOLS="v3|builtin|build|unraid,build|1|1|2|1|4|16g|ghcr.io/example/runner:1"'
launch
wait_for "$work/control/state" running
[ "$(count build-image)" = 0 ] || fail "remote-only pools built the built-in image"
terminate
# 6c. the /dev/kvm probe uses the controller's own image, found through Core's
#     workload labels; without exactly one match the engine falls back.
reset
config 'CI_PROVIDER="github"'
launch
wait_for "$work/control/state" running
[ "$(cat "$work/probe-image-env")" = "sha256:$(printf '%064d' 9)" ] || fail "probe image env is $(cat "$work/probe-image-env")"
terminate
reset
touch "$work/no-self"
config 'CI_PROVIDER="github"'
launch
wait_for "$work/control/state" running
[ "$(cat "$work/probe-image-env")" = unset ] || fail "probe image set without a matching controller"
grep -q "could not find this controller's image" "$work/log" || fail "no warning without a controller image"
terminate
reset
config 'CI_PROVIDER="github"'
launch
wait_for "$work/control/state" running
[ "$(count build-image)" = 0 ] || fail "a present built-in image was rebuilt"
terminate

# 7.
reset
config 'CI_PROVIDER="github"'
for bad in "" "net.unraid.plugin.workload.parent=" "other=label"; do
  PARENT_LABEL="$bad" launch
  if wait "$pid"; then fail "started with parent label '$bad'"; fi
  pid=""
done
[ "$(count start)" = 0 ] || fail "engine ran without a valid parent label"

# 8.
printf '#!/bin/sh\nprintf "%%s\\n" "$*"\n' >"$work/real-docker"; chmod +x "$work/real-docker"
w() { CRF_REAL_DOCKER="$work/real-docker" CRF_CONTAINER_PARENT_LABEL="${WL-net.unraid.plugin.workload.parent=p/w}" CRF_BOUND_CACHE_ROOT="${WR-$work/cache}" sh controller/docker-wrapper.sh "$@"; }
labels="--label net.unraid.plugin.workload.parent=p/w --label net.unraid.ci-runner-farm.cache-root=$work/cache"
[ "$(w run -d img)" = "run $labels -d img" ] || fail "run not labelled: $(w run -d img)"
[ "$(w container create img)" = "container create $labels img" ] || fail "container create not labelled"
[ "$(w ps -a)" = "ps -a" ] || fail "ps changed"
[ "$(w --config /x pull img)" = "--config /x pull img" ] || fail "global options changed"
[ "$(w network create net)" = "network create net" ] || fail "network create changed"
if WL="" w run img 2>/dev/null; then fail "unlabelled run allowed"; fi
if WR="" w run img 2>/dev/null; then fail "run allowed without a Core cache root"; fi
[ "$(WL="" w ps)" = "ps" ] || fail "ps without a label changed"
(
  export CRF_CONTROL_DIR="$work/control"
  mkdir -p "$CRF_CONTROL_DIR"
  printf 'stop %032d\n' 1 >"$CRF_CONTROL_DIR/request"
  if w run -d img 2>/dev/null || w container create img 2>/dev/null || w start runner 2>/dev/null || w container start runner 2>/dev/null; then
    fail "Docker wrapper admitted a workload after Stop"
  fi
  [ "$(w rm runner)" = "rm runner" ] || fail "Stop prevented retirement"
)
echo "controller entrypoint: ok"
