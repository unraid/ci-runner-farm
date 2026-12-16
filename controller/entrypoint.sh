#!/usr/bin/env bash
# Containerized controller for CI Runner Farm.
#
# The plugin stages the farm configuration and credentials in CRF_CFGDIR and
# talks to this process through files in CRF_CONTROL_DIR. Both live under
# Core's plugin runtime root, which Core mounts at the same path on the host
# and in this container, so paths the engine hands to Docker are host paths.
#
#   control/request    written by the plugin: "stop <id>" asks every runner
#                      to drain. A legacy "stop" is also accepted.
#   control/state      written here: waiting:configuration, starting, running,
#                      degraded:<reason>, stopping, stopped, detached, or
#                      failed:<reason>.
#   control/heartbeat  written here every poll: seconds since the epoch, so
#                      the plugin can tell a live state from a stale one.
#   control/stop-result  written here after a drain finishes or fails.
#
# A failed start is retried with backoff (GitHub or the pool may not be ready
# yet at boot). Runners are never stopped because of a failure.
#
# Core's runtime-ownership contract requires every child container to carry
# net.unraid.plugin.workload.parent. The image's docker wrapper adds
# CRF_CONTAINER_PARENT_LABEL to every `docker run` and `docker create`.
#
# SIGTERM (Core stopping or replacing this container, with a stop timeout of
# at most 25 s) exits without touching the runners. Ephemeral runners keep
# their current job, and the next start adopts them, as the Unraid 7 package
# does when Docker stops. Runners are stopped only through the "stop" request.
set -uo pipefail

ENGINE="${CRF_CONTROLLER_ENGINE:-/usr/local/emhttp/plugins/ci-runner-farm/include/runner-farm.sh}"
HOOK_SOURCE="${CRF_CONTROLLER_HOOK_SOURCE:-/usr/local/emhttp/plugins/ci-runner-farm/include/runner-job-cleanup.sh}"
POLL_SECONDS="${CRF_CONTROLLER_POLL_SECONDS:-5}"
DOCKER="${CRF_CONTROLLER_DOCKER:-docker}"
# The engine's built-in GitHub runner image (BUILTIN_IMAGE in runner-farm.sh).
BUILTIN_IMAGE="${CRF_CONTROLLER_BUILTIN_IMAGE:-ci-runner-farm-runner:latest}"
LIFECYCLE_CHECK_EVERY="${CRF_CONTROLLER_LIFECYCLE_CHECK_EVERY:-6}"   # polls; about 30 s
RETRY_MIN_POLLS="${CRF_CONTROLLER_RETRY_MIN_POLLS:-6}"               # about 30 s
RETRY_MAX_POLLS="${CRF_CONTROLLER_RETRY_MAX_POLLS:-120}"             # about 10 min
STOP_WAIT_SECONDS="${CRF_CONTROLLER_STOP_WAIT_SECONDS:-900}"
STOP_POLL_SECONDS="${CRF_CONTROLLER_STOP_POLL_SECONDS:-15}"
[[ "$STOP_WAIT_SECONDS" =~ ^[1-9][0-9]{0,3}$ ]] || { echo "invalid stop wait" >&2; exit 64; }

: "${CRF_CFGDIR:?CRF_CFGDIR must name the staged configuration directory}"
: "${CRF_RUNDIR:?CRF_RUNDIR must name the runtime directory}"
: "${CRF_CONTROL_DIR:?CRF_CONTROL_DIR must name the plugin control directory}"
: "${CRF_BOUND_CACHE_ROOT:?CRF_BOUND_CACHE_ROOT must name the cache folder mounted by Core}"
[[ "$CRF_BOUND_CACHE_ROOT" = /* ]] || { echo "invalid Core cache folder" >&2; exit 64; }
case "${CRF_CONTAINER_PARENT_LABEL:-}" in
  net.unraid.plugin.workload.parent=?*/?*) ;;
  *) echo "CRF_CONTAINER_PARENT_LABEL must be net.unraid.plugin.workload.parent=<plugin-id>/<workload-id>" >&2; exit 64 ;;
esac
export CRF_CFGDIR CRF_RUNDIR CRF_CONTAINER_PARENT_LABEL
# Core's broker grant has no NET_ADMIN, so the engine must not touch iptables.
export CRF_FIREWALL=unmanaged
# Nor /dev/kvm or the host cgroup tree: the engine learns about /dev/kvm from a
# probe container and runner CPU time from Docker's stats API.
export CRF_HOST_VIEW=docker
export CRF_DOCKER_CAPACITY_FILE="$CRF_CONTROL_DIR/docker-capacity"
CFG="$CRF_CFGDIR/ci-runner-farm.cfg"
DRAIN_TOKEN_FILE="$CRF_RUNDIR/drain-github-token"

state() {
  local tmp="$CRF_CONTROL_DIR/.state.$$"
  printf '%s\n' "$1" >"$tmp" && mv -f -- "$tmp" "$CRF_CONTROL_DIR/state"
  printf '%s controller: %s\n' "$(date -u +%FT%TZ)" "$1"
}

heartbeat() {
  local tmp="$CRF_CONTROL_DIR/.heartbeat.$$"
  date +%s >"$tmp" && mv -f -- "$tmp" "$CRF_CONTROL_DIR/heartbeat"
}

request() {
  local value=""
  [ -f "$CRF_CONTROL_DIR/request" ] && value="$(head -c 64 -- "$CRF_CONTROL_DIR/request" 2>/dev/null)"
  printf '%s' "$value"
}

is_stop_request() {
  local value="$1"
  [ "$value" = stop ] || [[ "$value" =~ ^stop\ [0-9a-f]{32}$ ]]
}

stop_requested() { is_stop_request "$(request)"; }

# One poll interval. Returns 1 when a stop was requested meanwhile.
pause() {
  sleep "$POLL_SECONDS" & wait $!
  heartbeat
  ! stop_requested
}

# The last value of KEY in the staged configuration, parsed as the engine's
# load_cfg parses it: whitespace in the key is ignored, one pair of quotes is
# stripped from the value.
cfg_value() {
  local line key value=""
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue ;; esac
    [ "${line#*=}" = "$line" ] && continue
    key="${line%%=*}"; key="${key//[[:space:]]/}"
    [ "$key" = "$1" ] && value="${line#*=}"
  done <"$CFG"
  value="${value%\"}"; value="${value#\"}"; value="${value%\'}"; value="${value#\'}"
  printf '%s' "$value"
}

# Engine settings this controller cannot honour yet. Refuse them by name
# instead of failing later with an engine error that points elsewhere.
# CPU_PINNING and the kvm label work through the Docker socket
# (CRF_HOST_VIEW=docker). NETWORK_ISOLATION=strict writes host firewall rules.
# SHARE_DOCKER_SOCK and CI_PROVIDER=gitlab would create containers on the host
# daemon without Core's parent label.
unsupported() {
  local found=""
  [ "$(cfg_value CI_PROVIDER)" = gitlab ] && found="$found CI_PROVIDER=gitlab"
  [ "$(cfg_value SHARE_DOCKER_SOCK)" = true ] && found="$found SHARE_DOCKER_SOCK"
  [ "$(cfg_value NETWORK_ISOLATION)" = strict ] && found="$found NETWORK_ISOLATION=strict"
  printf '%s' "${found# }"
}

# Whether the farm runs the built-in runner image: the top-level
# IMAGE_SOURCE, or any RUNNER_POOLS record whose image field is "builtin"
# (pool_activate gives each pool its own image source).
uses_builtin_image() {
  if [ "$(cfg_value RUNNER_MODE)" = pools ]; then
    # V3 records: v3|id|routing|labels|fixed|min|max|idle|cpus|memory|image.
    # Only the image field counts (a pool may be named "builtin").
    printf '%s\n' "$(cfg_value RUNNER_POOLS)" | tr ';' '\n' \
      | awk -F'|' '{ v = $11; gsub(/^[ \t]+|[ \t]+$/, "", v); if (v == "builtin") found = 1 }
                   END { exit !found }'
  else
    # effective_image also uses the built-in image when the source is remote
    # but IMAGE is empty.
    [ "$(cfg_value IMAGE_SOURCE)" != remote ] || [ -z "$(cfg_value IMAGE)" ]
  fi
}

# Runs one engine command in the background, so SIGTERM is handled at once,
# and keeps the heartbeat fresh while it runs (a start can pull images and a
# stop can take minutes).
HEARTBEAT_PID=""
engine() {
  local rc
  ( while :; do heartbeat; sleep "$POLL_SECONDS"; done ) &
  HEARTBEAT_PID=$!
  if [ "$1" = stop-drained ]; then
    local drain_config="${CRF_CONTROL_DIR%/*}/drain-config" config="$CRF_CFGDIR"
    if [ -f "$drain_config/ci-runner-farm.cfg" ]; then
      config="$drain_config"
    fi
    CRF_CFGDIR="$config" CRF_GITHUB_APP_TOKEN_FILE="$DRAIN_TOKEN_FILE" \
      timeout --kill-after=10 "$2" "$ENGINE" "$1" &
  else
    "$ENGINE" "$@" &
  fi
  wait $!
  rc=$?
  kill "$HEARTBEAT_PID" 2>/dev/null
  wait "$HEARTBEAT_PID" 2>/dev/null
  HEARTBEAT_PID=""
  return "$rc"
}

stop_result() {
  local tmp="$CRF_CONTROL_DIR/.stop-result.$$"
  if printf '%s %s\n' "$1" "$2" >"$tmp" && mv -fT -- "$tmp" "$CRF_CONTROL_DIR/stop-result"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# A named request keeps its result across controller replacement. Only a
# request with no result needs recovery, and an explicit retry has a new ID.
settled_stop() {
  local id="$1" result="$CRF_CONTROL_DIR/stop-result" outcome
  [[ "$id" =~ ^[0-9a-f]{32}$ ]] || return 1
  [ -f "$result" ] && [ ! -L "$result" ] || return 1
  for outcome in stopped failed; do
    if head -c 64 -- "$result" | cmp -s -- - <(printf '%s %s\n' "$id" "$outcome"); then
      printf '%s' "$outcome"
      return
    fi
  done
  return 1
}

clear_drain_token() {
  rm -f -- "$DRAIN_TOKEN_FILE" "$DRAIN_TOKEN_FILE.expires" "$DRAIN_TOKEN_FILE.retry" "$DRAIN_TOKEN_FILE.refresh"
}

complete_stop() {
  local intent="$1" id="${1#stop }" rc deadline remaining outcome
  if outcome="$(settled_stop "$id")"; then
    report_stop_state "$outcome"
    return
  fi

  deadline=$((SECONDS + STOP_WAIT_SECONDS))
  outcome="failed"
  state "stopping"
  # A new request can change the App or its installation. Keep the drain
  # cache separate from the live process and clear it before every retry.
  if [ -r "$CFG" ] && [ "$(cfg_value CACHE_ROOT)" != "$CRF_BOUND_CACHE_ROOT" ]; then
    printf '%s\n' 'Restore the Core cache binding before draining this farm.' >&2
  elif clear_drain_token; then
    while [ "$(request)" = "$intent" ]; do
      remaining=$((deadline - SECONDS))
      [ "$remaining" -gt 0 ] || break
      rc=0
      # An unfinished runner and its registration survive a timed-out pass.
      engine stop-drained "$remaining" || rc=$?
      case "$rc" in
        0) outcome="stopped"; break ;;
        75)
          [ "$SECONDS" -lt "$deadline" ] || break
          sleep "$STOP_POLL_SECONDS" & wait $!
          heartbeat
          ;;
        *) break ;;
      esac
    done
  fi
  clear_drain_token || outcome="failed"
  if stop_result "$id" "$outcome"; then
    report_stop_state "$outcome"
  else
    state "failed:cannot publish runner drain result for $id"
  fi
}

# The engine closes local admission and removes only runners that have
# completed work. A waiting or failed drain leaves the stop request in effect.
stop_fleet() {
  local intent
  while intent="$(request)"; is_stop_request "$intent"; do
    complete_stop "$intent"
    while [ "$(request)" = "$intent" ]; do sleep "$POLL_SECONDS" & wait $!; heartbeat; done
  done
  exec "$0"
}

report_stop_state() {
  if [ "$1" = stopped ]; then
    state "stopped"
  else
    state "failed:runner drain incomplete (see the controller log)"
  fi
}

# The /dev/kvm probe runs from this controller's own image, which is small and
# local (Core pulled it), instead of a runner image that can take most of a
# minute to start. Core labels the workload container with the plugin and
# workload ids; with host networking and a private cgroup namespace the
# controller has no other reliable way to find itself. Without exactly one
# match the engine falls back to the runner image.
self_container_id() {
  local owner="${CRF_CONTAINER_PARENT_LABEL#*=}" ids
  ids="$(timeout -k 2 10 "$DOCKER" ps -q --no-trunc --filter "label=net.unraid.plugin.id=${owner%%/*}" \
    --filter "label=net.unraid.plugin.workload.id=${owner#*/}" 2>/dev/null)" || return 1
  [[ "$ids" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$ids"
}

probe_image() {
  local image
  image="$(timeout -k 2 10 "$DOCKER" inspect -f '{{.Image}}' "$1" 2>/dev/null)" || return 1
  [[ "$image" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$image"
}
if CRF_CONTROLLER_CONTAINER_ID="$(self_container_id)"; then
  export CRF_CONTROLLER_CONTAINER_ID
else
  unset CRF_CONTROLLER_CONTAINER_ID
fi
if [ -n "${CRF_CONTROLLER_CONTAINER_ID:-}" ] && CRF_KVM_PROBE_IMAGE="$(probe_image "$CRF_CONTROLLER_CONTAINER_ID")"; then
  export CRF_KVM_PROBE_IMAGE
else
  unset CRF_KVM_PROBE_IMAGE
  printf '%s controller: warning: could not find this controller'"'"'s image; the /dev/kvm probe uses the runner image\n' "$(date -u +%FT%TZ)"
fi

install -d -m 0700 -- "$CRF_CONTROL_DIR" "$CRF_RUNDIR" || { echo "cannot create runtime directories" >&2; exit 70; }

on_term() {
  [ -z "$HEARTBEAT_PID" ] || kill "$HEARTBEAT_PID" 2>/dev/null
  state "detached"
  exit 0
}
trap on_term TERM INT
state "starting"
heartbeat

# Core starts this workload as soon as the plugin is active. Wait for the
# plugin to stage a configuration instead of failing.
if [ ! -r "$CFG" ]; then
  state "waiting:configuration"
  while [ ! -r "$CFG" ]; do pause || stop_fleet; done
fi

# The DinD job-completed hook is bind-mounted into runners, so it must sit on
# a host-visible path. CRF_RUNDIR is one.
helpers="$CRF_RUNDIR/host-helpers"
if ! install -d -m 0755 -- "$helpers" \
  || ! install -m 0755 -- "$HOOK_SOURCE" "$helpers/runner-job-cleanup.sh"; then
  state "failed:cannot stage the job cleanup hook"
  while pause; do :; done
  stop_fleet
fi
export CRF_JOB_CLEANUP_SCRIPT="$helpers/runner-job-cleanup.sh"

stop_requested && stop_fleet

autoscale_ready() {
  [ "$(cfg_value AUTOSCALE)" != true ] || engine autoscale-ensure
}

# Supervise a running fleet. Returns when a stop is requested.
supervise() {
  local polls=0 managed
  while pause; do
    polls=$((polls + 1))
    [ "$polls" -ge "$LIFECYCLE_CHECK_EVERY" ] || continue
    polls=0
    if ! autoscale_ready; then
      state_if_changed "degraded:autoscale daemon is not running"
      continue
    fi
    # The engine runs its lifecycle daemon only while it has runners, and a
    # scale-up from zero starts it after the new runners. Start it when
    # runners exist without it; lifecycle-start does nothing if it is alive.
    case "$("$ENGINE" lifecycle-status 2>/dev/null)" in
      running*) state_if_changed "running"; continue ;;
    esac
    if ! managed="$("$DOCKER" ps --quiet --filter label=net.unraid.ci-runner-farm.managed=true 2>/dev/null)"; then
      state_if_changed "degraded:cannot list runners"
      continue
    fi
    if [ -z "$managed" ]; then
      state_if_changed "running"
    elif "$ENGINE" lifecycle-start >/dev/null 2>&1 \
      && case "$("$ENGINE" lifecycle-status 2>/dev/null)" in running*) true ;; *) false ;; esac; then
      state_if_changed "running"
    else
      state_if_changed "degraded:lifecycle daemon is not running"
    fi
  done
}

state_if_changed() {
  [ "$(cat "$CRF_CONTROL_DIR/state" 2>/dev/null)" = "$1" ] || state "$1"
}

retry_polls="$RETRY_MIN_POLLS"
while :; do
  problem="$(unsupported)"
  if [ "$(cfg_value CACHE_ROOT)" != "$CRF_BOUND_CACHE_ROOT" ]; then
    state "failed:restore the Core cache binding before changing a running farm"
  elif [ -n "$problem" ]; then
    state "failed:unsupported controller settings: $problem"
  else
    state "starting"
    # The engine keeps its recommendation history in CFGDIR, which is RAM
    # here; keep it on the bound pool folder instead so it survives a reboot.
    cache_root="$(cfg_value CACHE_ROOT)"
    if [ -n "$cache_root" ] && install -d -m 0700 -- "$cache_root/.controller" 2>/dev/null; then
      export CRF_HISTORY_FILE="$cache_root/.controller/recommendations.history"
    else
      printf '%s controller: warning: no usable CACHE_ROOT; recommendation history stays in RAM\n' "$(date -u +%FT%TZ)"
    fi
    # Unraid 7 builds the built-in runner image when the package installs and
    # whenever Docker starts. Here nothing else does, so build it once when
    # the farm uses it and it is missing; a failed build leaves the engine's
    # own error ("not present locally") to explain the start failure.
    if uses_builtin_image && ! "$DOCKER" image inspect "$BUILTIN_IMAGE" >/dev/null 2>&1; then
      printf '%s controller: building the built-in runner image %s\n' "$(date -u +%FT%TZ)" "$BUILTIN_IMAGE"
      engine build-image \
        || printf '%s controller: warning: building %s failed (see above)\n' "$(date -u +%FT%TZ)" "$BUILTIN_IMAGE"
    fi
    if engine start; then
      if autoscale_ready; then
        state "running"
      else
        state "degraded:autoscale daemon is not running"
      fi
      retry_polls="$RETRY_MIN_POLLS"
      supervise
      stop_fleet
    fi
    state "failed:engine start failed, retrying (see the controller log)"
  fi
  # A partial start leaves the runners and daemons it started; the next start
  # adopts them and fills the missing slots.
  for _ in $(seq 1 "$retry_polls"); do pause || stop_fleet; done
  retry_polls=$((retry_polls * 2))
  [ "$retry_polls" -le "$RETRY_MAX_POLLS" ] || retry_polls="$RETRY_MAX_POLLS"
done
