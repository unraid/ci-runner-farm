#!/usr/bin/env bash
# Controller for the ci-runner-farm Core plugin on Unraid 8.
#
# The plugin stages the farm configuration and credentials in CRF_CFGDIR and
# talks to this process through files in CRF_CONTROL_DIR. Both live under
# Core's plugin runtime root, which Core mounts at the same path on the host
# and in this container, so paths the engine hands to Docker are host paths.
#
#   control/request  written by the plugin: "stop" stops and removes every
#                    runner (the engine's stop).
#   control/state    written here: waiting:configuration, starting, running,
#                    stopping, stopped, detached, or failed:<reason>.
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
LIFECYCLE_CHECK_EVERY="${CRF_CONTROLLER_LIFECYCLE_CHECK_EVERY:-6}"   # polls; about 30 s

: "${CRF_CFGDIR:?CRF_CFGDIR must name the staged configuration directory}"
: "${CRF_RUNDIR:?CRF_RUNDIR must name the runtime directory}"
: "${CRF_CONTROL_DIR:?CRF_CONTROL_DIR must name the plugin control directory}"
export CRF_CFGDIR CRF_RUNDIR
# Core's broker grant has no NET_ADMIN, so the engine must not touch iptables.
export CRF_FIREWALL=unmanaged

state() {
  local tmp="$CRF_CONTROL_DIR/.state.$$"
  printf '%s\n' "$1" >"$tmp" && mv -f -- "$tmp" "$CRF_CONTROL_DIR/state"
  printf '%s controller: %s\n' "$(date -u +%FT%TZ)" "$1"
}

request() {
  local value=""
  [ -f "$CRF_CONTROL_DIR/request" ] && value="$(head -c 64 -- "$CRF_CONTROL_DIR/request" 2>/dev/null)"
  printf '%s' "$value"
}

# A full stop: the engine stops every runner, deregisters it from GitHub and
# removes its container, like Stop on the Unraid 7 settings page. Runners left
# by an earlier controller are included. Then wait for the plugin to clear the
# request and start over.
stop_fleet() {
  state "stopping"
  if "$ENGINE" stop; then
    state "stopped"
  else
    state "failed:engine stop failed (see the controller log)"
  fi
  while [ "$(request)" = stop ]; do sleep "$POLL_SECONDS" & wait $!; done
  exec "$0"
}

# Report a failure and stay up so the plugin can read it (Core would restart
# or remove an exited container). Runners are left alone: a failed start or a
# lost daemon must not cancel jobs that are running. A stop request still
# works from here.
fail() {
  state "failed:$1"
  while :; do
    sleep "$POLL_SECONDS" & wait $!
    if [ "$(request)" = stop ]; then stop_fleet; fi
  done
}

install -d -m 0700 -- "$CRF_CONTROL_DIR" "$CRF_RUNDIR" || { echo "cannot create runtime directories" >&2; exit 70; }

on_term() {
  state "detached"
  exit 0
}
trap on_term TERM INT

# Core starts this workload as soon as the plugin is active. Wait for the
# plugin to stage a configuration instead of failing.
if [ ! -r "$CRF_CFGDIR/ci-runner-farm.cfg" ]; then
  state "waiting:configuration"
  while [ ! -r "$CRF_CFGDIR/ci-runner-farm.cfg" ]; do sleep "$POLL_SECONDS" & wait $!; done
fi

# The DinD job-completed hook is bind-mounted into runners, so it must sit on
# a host-visible path. CRF_RUNDIR is one.
helpers="$CRF_RUNDIR/host-helpers"
if ! install -d -m 0755 -- "$helpers" \
  || ! install -m 0755 -- "$HOOK_SOURCE" "$helpers/runner-job-cleanup.sh"; then
  fail "cannot stage the job cleanup hook"
fi
export CRF_JOB_CLEANUP_SCRIPT="$helpers/runner-job-cleanup.sh"

if [ "$(request)" = stop ]; then stop_fleet; fi

state "starting"
"$ENGINE" start || fail "engine start failed (see the controller log)"
state "running"

polls=0
while :; do
  sleep "$POLL_SECONDS" & wait $!
  if [ "$(request)" = stop ]; then stop_fleet; fi
  polls=$((polls + 1))
  if [ "$polls" -ge "$LIFECYCLE_CHECK_EVERY" ]; then
    polls=0
    # The engine runs its lifecycle daemon only while it has runners (a
    # zero-slot or scaled-down fleet legitimately has none).
    case "$("$ENGINE" lifecycle-status 2>/dev/null)" in
      running*) ;;
      *)
        managed="$("$DOCKER" ps --quiet --filter label=net.unraid.ci-runner-farm.managed=true 2>/dev/null)" \
          || fail "cannot list runners"
        [ -z "$managed" ] || fail "lifecycle daemon exited while runners exist"
        ;;
    esac
  fi
done
