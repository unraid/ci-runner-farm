#!/usr/bin/env bash
# Exercises the Unraid 8 controller's control-file contract with a fake engine:
# start -> running, a "stop" request drains through the engine, clearing the
# request starts again, and SIGTERM detaches without stopping runners.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
cleanup() { [ -n "${pid:-}" ] && kill "$pid" 2>/dev/null; rm -rf -- "$work"; }
trap cleanup EXIT
mkdir -p "$work/config" "$work/control" "$work/run"
: >"$work/config/ci-runner-farm.cfg"
printf '#!/bin/sh\necho hook\n' >"$work/hook.sh"
cat >"$work/engine" <<ENGINE
#!/usr/bin/env bash
echo "\$1" >>"$work/calls"
case "\$1" in lifecycle-status) echo "running (pid 1)" ;; esac
exit 0
ENGINE
chmod +x "$work/engine" "$work/hook.sh"

wait_for() { # file expected
  local _
  for _ in $(seq 1 50); do
    [ "$(cat "$1" 2>/dev/null)" = "$2" ] && return 0
    sleep 0.1
  done
  echo "FAIL: $1 is '$(cat "$1" 2>/dev/null)', expected '$2'" >&2
  return 1
}

CRF_CFGDIR="$work/config" CRF_RUNDIR="$work/run" CRF_CONTROL_DIR="$work/control" \
CRF_CONTROLLER_ENGINE="$work/engine" CRF_CONTROLLER_HOOK_SOURCE="$work/hook.sh" \
CRF_CONTROLLER_POLL_SECONDS=0.1 \
  bash controller/entrypoint.sh >"$work/log" 2>&1 &
pid=$!

wait_for "$work/control/state" running
[ -x "$work/run/host-helpers/runner-job-cleanup.sh" ] || { echo "FAIL: hook not staged" >&2; exit 1; }

echo stop >"$work/control/request"
wait_for "$work/control/state" stopped
grep -qx stop "$work/calls" || { echo "FAIL: engine stop not called" >&2; exit 1; }

rm -f "$work/control/request"
for _ in $(seq 1 50); do [ "$(grep -cx start "$work/calls")" = 2 ] && break; sleep 0.1; done
[ "$(grep -cx start "$work/calls")" = 2 ] || { echo "FAIL: did not start again after the request cleared" >&2; exit 1; }
wait_for "$work/control/state" running

stops_before="$(grep -cx stop "$work/calls")"
kill -TERM "$pid"; wait "$pid" || true; pid=""
[ "$(cat "$work/control/state")" = detached ] || { echo "FAIL: SIGTERM state is '$(cat "$work/control/state")'" >&2; exit 1; }
[ "$(grep -cx stop "$work/calls")" = "$stops_before" ] || { echo "FAIL: SIGTERM stopped the runners" >&2; exit 1; }
echo "controller entrypoint: ok"
