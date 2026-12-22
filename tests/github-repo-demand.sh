#!/usr/bin/env bash
# Run real placement, scale, recycle, token and Docker argument generation.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export CRF_CFGDIR="$tmp/config" CRF_RUNDIR="$tmp/run" CRF_SOURCE_ONLY=1
mkdir -p "$CRF_CFGDIR" "$CRF_RUNDIR"
# shellcheck source=/dev/null
source src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-farm.sh

[ "$REPO_DEMAND_ASSIGNMENT" = false ] || { echo 'demand assignment is not off by default' >&2; exit 1; }
REPO_DEMAND_ASSIGNMENT=true
GH_REPOS='owner/a owner/b'
ACCESS_TOKEN=test
AUTOSCALE=true AUTOSCALE_MIN=1 AUTOSCALE_MAX=3 AUTOSCALE_MIN_IDLE=1 AUTOSCALE_STEP=1 AUTOSCALE_IDLE_GRACE=1
CACHE_ROOT="$tmp/cache" CACHE_MOUNTS='' NETWORK_ISOLATION=off DIND=false WORK_TMPFS_SIZE=2g
mkdir -p "$CACHE_ROOT"
pool_base_refresh
host() { echo mock; }
runner_host_service_ipv4() { echo 192.0.2.10; }
with_fleet_lock() { if [ "$race" = expired ]; then demand_deadline=0; fi; "$2"; }
github_runner_liveness_refresh() { :; }
github_offline_runner_confirmed() { return 1; }
heal_poisoned_runners() { :; }
reconcile_stale_runners() { :; }
managed_names() { cat "$tmp/names"; }
current_count() { awk 'END{print NR}' "$tmp/names"; }
managed_runner_snapshot() { echo "id-${1##*-}|github|runner|${1##*-}|gen"; }
github_runner_state() { echo "${states[${1##*-}]}"; }
busy_count() { printf '%s\n' "${states[@]}" | awk '/busy/ {n++} END{print n+0}'; }
controller_admission_open() { :; }
crf_safe_cache_root() { echo "$CACHE_ROOT"; }
provision_base() { :; }
firewall_prepare_replacement() { :; }
gitlab_assert_no_orphan_manager_configs() { :; }
gitlab_cleanup_orphan_sidecars() { :; }
lifecycle_start() { :; }
crf_storage_start_admit() { :; }
layer_integrity_precreate() { :; }
runner_pool() { echo default; }
on_expected_network() { :; }
recycle_image_preflight() { :; }
controller_runner_bridge_ready() { :; }
growth_gate_admit() { [ "$gate" = open ]; }
github_purge_runner_storage() { :; }
github_scale_down_eligible() { [ "$(github_runner_state "$1")" = idle ]; }
timeout() { shift; "$@"; }
docker() {
  local name="ci-runner-${!#}" idx
  idx="${name##*-}"
  case "$1" in
    ps) managed_names ;;
    top)
      [ "$race" != dead ] || return 1
      printf 'PID COMMAND\n10 Runner.Listener\n'
      if [ "$race" = worker ] && [ -f "$tmp/deleted" ]; then echo '12 Runner.Worker'; fi ;;
    inspect)
      grep -Fxq "ci-runner-$idx" "$tmp/names" || return 1
      case "${3:-}" in
        '{{.Id}}') echo "id-$idx" ;;
        '{{.Name}}') echo "/ci-runner-$idx" ;;
        *Config.Env*) printf 'RUNNER_SCOPE=repo\nREPO_URL=https://github.com/owner/%s\n' "${repos[idx]}" ;;
        *Config.Labels*) echo "mock-ci-runner-$idx" ;;
        *State.Status*State.Running*)
          if [ "$race" = dead ]; then echo "dead|false|false|false|0"
          else echo "running|true|false|false|123"; fi ;;
        *) echo running ;;
      esac ;;
    stop) echo "stop $2 $3 $4" >> "$tmp/actions" ;;
    rm)
      [ "$2" = "id-$idx" ] || return 1
      sed "/^ci-runner-$idx$/d" "$tmp/names" > "$tmp/next"; mv "$tmp/next" "$tmp/names" ;;
    *) return 1 ;;
  esac
}
run_owned_github_container() {
  local url
  url="$(printf '%s\n' "${ARGS[@]}" | sed -n 's|^REPO_URL=https://github.com/||p')"
  grep -Fxq "RUNNER_TOKEN=token-$url" "$ARGS_TMPDIR/runner.env" || return 1
  echo "start $1 $url" >> "$tmp/actions"
  echo "ci-runner-$1" >> "$tmp/names"
}
gh_api() {
  case "$1 $2" in
    'GET /repos/owner/a/actions/runs?'*)
      if [ "$race" = shared ]; then echo '{"total_count":1,"workflow_runs":[{"id":321}]}'
      else echo '{"total_count":0,"workflow_runs":[]}'; fi ;;
    'GET /repos/owner/a/actions/runs/321/jobs?'*) echo "$fixture_jobs" ;;
    'GET /repos/owner/b/actions/runs?'*)
      [ "$race" != partial ] || return 1
      if [[ "$2" == *"status=$run_status&"* ]]; then
        echo '{"total_count":1,"workflow_runs":[{"id":123}]}'
      else echo '{"total_count":0,"workflow_runs":[]}'; fi ;;
    'GET /repos/owner/b/actions/runs/123/jobs?'*) echo "$fixture_jobs" ;;
    'POST /repos/owner/b/actions/runners/registration-token') echo '{"token":"token-owner/b"}' ;;
    'GET /repos/owner/a/actions/runners?'*)
      if [ -f "$tmp/deleted" ] && [ "$race" != visible ]; then
        echo '{"total_count":0,"runners":[]}'
      else
        printf '{"total_count":1,"runners":[{"name":"mock-ci-runner-%s","id":42,"status":"online","busy":%s}]}\n' "${2##*-}" "$busy_remote"
      fi ;;
    'DELETE /repos/owner/a/actions/runners/42')
      [ "$race" != rejected ] || return 1
      if [ "$race" = reject_first ] && [ ! -f "$tmp/refused" ]; then touch "$tmp/refused"; return 1; fi
      touch "$tmp/deleted"; echo withdraw >> "$tmp/actions" ;;
    *) echo "unexpected request $*" >&2; return 1 ;;
  esac
}
check_tick() {
  : > "$tmp/actions"
  if [ "${preserve:-false}" = false ]; then rm -f "$tmp/deleted"; fi
  autoscale_check try || exit 1
  if [ "$(cat "$tmp/actions")" != "$1" ]; then
    echo "Expected '$1', got '$(cat "$tmp/actions")'" >&2
    exit 1
  fi
}

echo ci-runner-1 > "$tmp/names"
repos=(_ a b b)
states=(_ idle idle idle)
gate=open race=none busy_remote=false run_status=in_progress
matrix='{"total_count":5,"jobs":[{"id":1,"status":"queued","labels":["Self-Hosted","Linux","build"]},{"id":2,"status":"queued","labels":["unraid"]},{"id":3,"status":"queued","labels":["self-hosted"]},{"id":4,"status":"queued","labels":["windows"]},{"id":5,"status":"in_progress","labels":["unraid"]}]}'
fixture_jobs="$matrix"
check_tick $'start 2 owner/b\nstart 3 owner/b'
states[1]=busy
check_tick ''
states[1]=starting
check_tick ''
states[1]=idle
busy_remote=true
check_tick ''
busy_remote=false
race=rejected
check_tick ''
race=visible
check_tick withdraw
race=worker
check_tick withdraw
# The next tick must recover a deleted registration without a second DELETE.
preserve=true
check_tick ''
race=none
check_tick $'stop --timeout 30 id-1\nstart 1 owner/b'
preserve=false

# A failed removal can leave a dead container after GitHub has withdrawn it.
# Recovery must remove it by ID without another DELETE or Docker stop.
race=dead
echo ci-runner-1 > "$tmp/names"
touch "$tmp/deleted"
: > "$tmp/actions"
echo '/repos/owner/b|mock-ci-runner-1' > "$RUNDIR/github-withdraw.id-1"
reap_dead_runners
[ "$(managed_names)" = ci-runner-1 ]
echo '/repos/owner/a|mock-ci-runner-1' > "$RUNDIR/github-withdraw.id-1"
reap_dead_runners
[ ! -s "$tmp/names" ] && [ ! -e "$RUNDIR/github-withdraw.id-1" ] && [ ! -s "$tmp/actions" ] \
  || { echo "dead withdrawal was not recovered cleanly" >&2; exit 1; }
race=none

# Backpressure prevents growth, but a surplus idle slot can still move.
echo ci-runner-1 > "$tmp/names"
gate=closed run_status=queued
fixture_jobs='{"total_count":1,"jobs":[{"id":6,"status":"queued","labels":["build"]}]}'
check_tick $'withdraw\nstop --timeout 30 id-1\nstart 1 owner/b'
gate=open
check_tick 'start 2 owner/b'
states[2]=busy
printf 'github %s 10\n' "$(date +%s)" > "$RUNDIR/queued.cache"
fixture_jobs='{"total_count":1,"jobs":[{"id":6,"status":"in_progress","labels":["build"]}]}'
check_tick ''
fixture_jobs='{"total_count":1,"jobs":[{"id":7,"status":"queued","labels":["build","gpu"]}]}'
check_tick ''
race=partial
check_tick ''
race=none

# Keep the only matching idle runner even when it has the highest index.
echo ci-runner-3 >> "$tmp/names"
repos=(_ a a b)
states[2]=idle
fixture_jobs='{"total_count":1,"jobs":[{"id":8,"status":"queued","labels":["build"]}]}'
check_tick $'withdraw\nstop --timeout 30 id-2'
# An expired observation cannot disable idle-only scale-down.
echo ci-runner-3 >> "$tmp/names"
repos[3]=a
race=expired
check_tick $'withdraw\nstop --timeout 30 id-3'

# A rejected first candidate cannot monopolize future attempts.
printf 'ci-runner-1\nci-runner-2\n' > "$tmp/names"
rm -f "$RUNDIR/github-last-donor"
gate=closed race=rejected
check_tick ''
race=none
check_tick $'withdraw\nstop --timeout 30 id-2\nstart 2 owner/b'

# Reserve the starting slot regardless of Docker enumeration order.
race=shared states[2]=starting
for order in '1 2' '2 1'; do
  for i in $order; do echo "ci-runner-$i"; done > "$tmp/names"
  check_tick $'withdraw\nstop --timeout 30 id-1\nstart 1 owner/b'
done
# Lowering the maximum must still retire surplus slots under queued demand.
printf 'ci-runner-1\nci-runner-2\n' > "$tmp/names"
race=none states[2]=idle AUTOSCALE_MAX=1
check_tick $'withdraw\nstop --timeout 30 id-2'
check_tick $'withdraw\nstop --timeout 30 id-1\nstart 1 owner/b'
# A confirmed refusal leaves the first candidate intact. Try the next one.
printf 'ci-runner-1\nci-runner-2\n' > "$tmp/names"
race=reject_first
check_tick $'withdraw\nstop --timeout 30 id-1'
[ "$(managed_names)" = ci-runner-2 ]
# The ceiling still applies when both idle slots are reserved for queued jobs.
printf 'ci-runner-1\nci-runner-2\n' > "$tmp/names"
race=shared fixture_jobs="$matrix"
check_tick $'withdraw\nstop --timeout 30 id-2'
[ "$(managed_names)" = ci-runner-1 ]
# Prefer the surplus slot even if the reserved slot has the higher index.
echo ci-runner-2 >> "$tmp/names"
repos[2]=b
race=none
check_tick $'withdraw\nstop --timeout 30 id-1'
[ "$(managed_names)" = ci-runner-2 ]
# Opted out, the same demand moves nothing and reads no queues.
printf 'ci-runner-1\n' > "$tmp/names"
repos=(_ a a b) states=(_ idle idle idle) AUTOSCALE_MAX=1
fixture_jobs='{"total_count":1,"jobs":[{"id":9,"status":"queued","labels":["build"]}]}'
REPO_DEMAND_ASSIGNMENT=false
github_collect_demand_calls=0
eval "real_$(declare -f github_collect_demand)"
github_collect_demand() { github_collect_demand_calls=$((github_collect_demand_calls + 1)); real_github_collect_demand; }
check_tick ''
[ "$github_collect_demand_calls" = 0 ] || { echo 'opted-out farm read repository demand' >&2; exit 1; }
# Opted in, a repo listed twice counts its jobs once and still gets a runner.
REPO_DEMAND_ASSIGNMENT=true GH_REPOS='owner/a owner/b owner/b'
check_tick $'withdraw\nstop --timeout 30 id-1\nstart 1 owner/b'
GH_REPOS='owner/a owner/b'
GH_SCOPE=org
check_tick ''
echo "github-repo-demand: PASS"
