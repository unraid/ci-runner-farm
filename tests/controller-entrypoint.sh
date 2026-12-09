#!/usr/bin/env bash
# Exercises the Unraid 8 controller's control-file contract with a fake engine
# and a fake docker:
# - waits for a staged configuration, then starts;
# - a "stop" request stops through the engine; clearing it starts again;
# - a stop request present at startup still stops runners an earlier
#   controller left behind;
# - a failed start reports failure without stopping runners, and a stop
#   request still works from the failed state;
# - a missing lifecycle daemon is fine with no runners and a failure with them;
# - SIGTERM detaches without stopping runners;
# - the docker wrapper labels created containers and passes the rest through.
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
  start) exit "\$(cat "$work/start-rc" 2>/dev/null || echo 0)" ;;
  lifecycle-status) cat "$work/lifecycle" 2>/dev/null || echo "running (pid 1)" ;;
esac
exit 0
ENGINE
cat >"$work/docker" <<DOCKER
#!/bin/sh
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
count() { grep -cx "$1" "$work/calls" 2>/dev/null || true; }
wait_count() { # verb expected
  local _
  for _ in $(seq 1 100); do [ "$(count "$1")" = "$2" ] && return 0; sleep 0.05; done
  fail "engine $1 called $(count "$1") times, expected $2"
}
launch() {
  : >"$work/log"
  CRF_CFGDIR="$work/config" CRF_RUNDIR="$work/run" CRF_CONTROL_DIR="$work/control" \
  CRF_CONTROLLER_ENGINE="$work/engine" CRF_CONTROLLER_HOOK_SOURCE="$work/hook.sh" \
  CRF_CONTROLLER_DOCKER="$work/docker" CRF_CONTROLLER_POLL_SECONDS=0.05 \
  CRF_CONTROLLER_LIFECYCLE_CHECK_EVERY=2 \
    bash controller/entrypoint.sh >>"$work/log" 2>&1 &
  pid=$!
}
terminate() { kill -TERM "$pid"; wait "$pid" || true; pid=""; }
reset() { rm -rf -- "$work/config" "$work/control" "$work/run" "$work/calls" "$work/start-rc" "$work/lifecycle" "$work/managed"; mkdir -p "$work/config"; }

# 1. Wait for configuration, start, stop on request, start again, detach.
reset
launch
wait_for "$work/control/state" waiting:configuration
: >"$work/config/ci-runner-farm.cfg"
wait_for "$work/control/state" running
[ -x "$work/run/host-helpers/runner-job-cleanup.sh" ] || fail "hook not staged"
echo stop >"$work/control/request"
wait_for "$work/control/state" stopped
wait_count stop 1
rm -f "$work/control/request"
wait_count start 2
wait_for "$work/control/state" running
terminate
[ "$(cat "$work/control/state")" = detached ] || fail "SIGTERM state is '$(cat "$work/control/state")'"
[ "$(count stop)" = 1 ] || fail "SIGTERM stopped the runners"

# 2. A stop request present at startup stops retained runners.
reset
: >"$work/config/ci-runner-farm.cfg"
mkdir -p "$work/control"; echo stop >"$work/control/request"
launch
wait_for "$work/control/state" stopped
wait_count stop 1
[ "$(count start)" = 0 ] || fail "started while a stop was requested"
terminate

# 3. A failed start leaves runners alone; a stop request still works.
reset
: >"$work/config/ci-runner-farm.cfg"
echo 1 >"$work/start-rc"
launch
wait_for "$work/control/state" "failed:engine start failed (see the controller log)"
[ "$(count stop)" = 0 ] || fail "a failed start stopped runners"
echo stop >"$work/control/request"
wait_for "$work/control/state" stopped
wait_count stop 1
terminate

# 4. No lifecycle daemon: fine without runners, a failure with them.
reset
: >"$work/config/ci-runner-farm.cfg"
echo stopped >"$work/lifecycle"
launch
wait_for "$work/control/state" running
wait_count lifecycle-status 2
[ "$(cat "$work/control/state")" = running ] || fail "zero-runner fleet reported $(cat "$work/control/state")"
echo abc123 >"$work/managed"
wait_for "$work/control/state" "failed:lifecycle daemon exited while runners exist"
[ "$(count stop)" = 0 ] || fail "a lost daemon stopped runners"
terminate

# 5. The docker wrapper.
printf '#!/bin/sh\nprintf "%%s\\n" "$*"\n' >"$work/real-docker"; chmod +x "$work/real-docker"
w() { CRF_REAL_DOCKER="$work/real-docker" CRF_CONTAINER_PARENT_LABEL=net.unraid.plugin.workload.parent=p/w sh controller/docker-wrapper.sh "$@"; }
[ "$(w run -d img)" = "run --label net.unraid.plugin.workload.parent=p/w -d img" ] || fail "run not labelled: $(w run -d img)"
[ "$(w container create img)" = "container create --label net.unraid.plugin.workload.parent=p/w img" ] || fail "container create not labelled"
[ "$(w ps -a)" = "ps -a" ] || fail "ps changed"
[ "$(w --config /x pull img)" = "--config /x pull img" ] || fail "global options changed"
echo "controller entrypoint: ok"
