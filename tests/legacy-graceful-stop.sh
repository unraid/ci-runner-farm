#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$#" -eq 0 ]; then
  export TEST_ROOT CRF_SOURCE_ONLY=1 CRF_CFGDIR CRF_RUNDIR
  TEST_ROOT="$(mktemp -d)"
  CRF_CFGDIR="$TEST_ROOT/config"
  CRF_RUNDIR="$TEST_ROOT/runtime"
  mkdir -p "$CRF_CFGDIR" "$CRF_RUNDIR"
  trap 'rm -rf -- "$TEST_ROOT"' EXIT
fi

# shellcheck source=/dev/null
source src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-farm.sh

# The real runner engine invokes these fixtures through the stop transaction.
# shellcheck disable=SC2329
{
  cmd_start() { controller_admission_open && touch "$TEST_ROOT/restarted"; }
  crf_safe_cache_root() { printf '%s\n' "$CACHE_ROOT"; }
  managed_names() {
    if [ -f "$TEST_ROOT/mixed" ] && [ ! -f "$TEST_ROOT/gitlab-removed" ]; then echo ci-runner-1; fi
    if [ -f "$TEST_ROOT/github-busy" ]; then echo ci-runner-2; fi
  }
  managed_runner_snapshot() {
    local mock_id=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
    case "$1" in
      ci-runner-1) printf '%s|gitlab|manager|1|cfg\n' "$mock_id" ;;
      ci-runner-2) printf '%s|github|runner|2|cfg\n' "$mock_id" ;;
      *) return 1 ;;
    esac
  }
  github_drain_runner() { if [ "$1" = ci-runner-2 ]; then return 75; else return 1; fi; }
  remove_runner() {
    [ "$1" = ci-runner-1 ] && [ "$4" = gitlab ] && [ -f "$TEST_ROOT/ordinary-stop" ] || return 1
    touch "$TEST_ROOT/gitlab-removed"
  }
  docker() { [ "$1" = ps ]; }
  boot_autostart_stop() {
    [ -f "$TEST_ROOT/hold" ] || return 0
    touch "$TEST_ROOT/worker-ready"
    for ((i=0; i<100; i++)); do
      [ -f "$TEST_ROOT/release-worker" ] && return 0
      sleep 0.05
    done
    return 1
  }
  recommendation_history_stop() { return 0; }
  autoscale_stop() { return 0; }
  imageupdate_stop() { return 0; }
  lifecycle_stop() { return 0; }
  reconcile_stop() { return 0; }
  github_drain_recover() { [ ! -e "$TEST_ROOT/drain-error" ]; }
  quiesce_gitlab_managers_for_stop() {
    if ! legacy_drain_pending || { [ -f "$TEST_ROOT/mixed" ] && [ ! -f "$TEST_ROOT/gitlab-removed" ]; }; then
      touch "$TEST_ROOT/ordinary-stop"
    fi
  }
  gitlab_assert_no_orphan_manager_configs() { return 0; }
  gitlab_stop_cleanup() { return 0; }
  gitlab_cleanup_orphan_sidecars() { return 0; }
  firewall_clear() { return 0; }
}

case "${1:-}" in
  legacy-drain-worker) legacy_drain_worker "$2" "$3"; exit ;;
  legacy-drain-pass) legacy_drain_pass; exit ;;
esac

write_config() {
  printf 'CI_PROVIDER="github"\nGH_SCOPE="org"\nGH_OWNER="%s"\nCACHE_ROOT="%s"\nRUNNER_DRAIN_GROUP_ID="%s"\n' \
    "$1" "$TEST_ROOT/cache" "$2" >"$CRF_CFGDIR/ci-runner-farm.cfg"
}

# Existing installations take the original synchronous Stop path.
write_config example-org ''
with_fleet_lock wait cmd_fleet_ui stop
test -f "$TEST_ROOT/ordinary-stop"
test ! -e "$CRF_CFGDIR/graceful-stop"
rm -- "$TEST_ROOT/ordinary-stop"

# A failed pass preserves the durable fence. Changed settings may not bypass
# the fence or retire runners from a different organization.
write_config example-org 23
touch "$TEST_ROOT/drain-error"
! with_fleet_lock wait cmd_stop || exit 1
test -f "$CRF_CFGDIR/graceful-stop"
! controller_admission_open || exit 1
! with_fleet_lock wait cmd_scale 0 || exit 1
test ! -e "$TEST_ROOT/ordinary-stop"
(
  # shellcheck disable=SC2329
  flock() { test "$*" = "--timeout 920 --conflict-exit-code 1 8" && touch "$TEST_ROOT/long-lock"; return 1; }
  ! with_fleet_lock stop cmd_stop || exit 1
  test -f "$TEST_ROOT/long-lock"
)
"$0" legacy-drain-pass && exit 1
write_config other-org 23
! with_fleet_lock wait cmd_stop || exit 1
write_config example-org ''
! with_fleet_lock wait cmd_stop || exit 1
test -f "$CRF_CFGDIR/graceful-stop"
test ! -e "$TEST_ROOT/ordinary-stop"

rm -- "$TEST_ROOT/drain-error"
write_config example-org 23
with_fleet_lock wait cmd_stop
test ! -e "$CRF_CFGDIR/graceful-stop"
test ! -e "$TEST_ROOT/ordinary-stop"

# A failed worker launch never gets the queued-success status. The fence
# survives and a later Stop can recover.
(
  # shellcheck disable=SC2329
  nohup() { return 127; }
  rc=0
  with_fleet_lock wait cmd_fleet_ui stop || rc=$?
  test "$rc" -eq 1
)
test -f "$CRF_CFGDIR/graceful-stop"
touch "$TEST_ROOT/mixed" "$TEST_ROOT/github-busy"
rc=0
cmd_stop drained || rc=$?
test "$rc" -eq 75
test -f "$TEST_ROOT/ordinary-stop"
test ! -f "$TEST_ROOT/gitlab-removed"
rm -- "$TEST_ROOT/github-busy"
with_fleet_lock stop cmd_stop
test -f "$TEST_ROOT/gitlab-removed"
test ! -e "$CRF_CFGDIR/graceful-stop"

# The web response returns while its worker owns the fleet lock. The worker
# clears the marker before Restart brings capacity back.
touch "$TEST_ROOT/hold"
rc=0
with_fleet_lock wait cmd_fleet_ui restart || rc=$?
test "$rc" -eq 76
for ((i=0; i<100; i++)); do
  [ -f "$TEST_ROOT/worker-ready" ] && break
  sleep 0.05
done
test -f "$TEST_ROOT/worker-ready"
test -f "$CRF_CFGDIR/graceful-stop"
if flock -n "$CRF_RUNDIR/fleet.lock" true; then
  echo 'queued drain released fleet ownership early' >&2
  exit 1
fi
touch "$TEST_ROOT/release-worker"
flock -w 5 "$CRF_RUNDIR/fleet.lock" true
test ! -e "$CRF_CFGDIR/graceful-stop"
test -f "$TEST_ROOT/restarted"
grep -q 'Graceful restart completed.' "$CRF_RUNDIR/graceful-stop.log"
echo 'legacy graceful stop: ok'
