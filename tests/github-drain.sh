#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
export CRF_SOURCE_ONLY=1 CRF_CFGDIR="$work/config" CRF_RUNDIR="$work/run"
mkdir -p "$CRF_CFGDIR" "$CRF_RUNDIR" "$work/bin"
# shellcheck source=/dev/null
source src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-farm.sh

export TEST_ROOT="$work" PATH="$work/bin:$PATH"
export TEST_SLOT=ci-runner-1 TEST_RUNNER=example-ci-runner-1-raabbcc
export TEST_CONTAINER=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
export TEST_CONTROLLER=abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789
export TEST_MIRROR=fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210
export CRF_CONTAINER_PARENT_LABEL=net.unraid.plugin.workload.parent=ci-runner-farm/controller
export GH_SCOPE=org GH_OWNER=example-org RUNNER_DRAIN_GROUP_ID=23

cat >"$work/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = top ]; then
  test "$2" = "$TEST_CONTAINER"
  printf 'PID COMMAND\n11 Runner.Listener\n'
  if [ -e "$TEST_ROOT/worker" ]; then printf '12 Runner.Worker\n'; fi
  exit 0
fi
if [ "$1" = rm ]; then
  test "$2" = "$TEST_CONTAINER"
  test -e "$TEST_ROOT/absent"
  echo remove >>"$TEST_ROOT/docker.log"
  touch "$TEST_ROOT/removed"
  exit 0
fi
if [ "$1" = inspect ] && [ "$2" = -f ] && [[ "$3" == *ci-runner-farm.pool* ]] \
    && [[ "$4" == ci-runner-build-* ]]; then
  echo build
  exit 0
fi
if [ "$1" = ps ]; then
  if [ ! -e "$TEST_ROOT/removed" ]; then printf '%s|%s\n' "$TEST_CONTAINER" "$TEST_SLOT"; fi
  exit 0
fi
if [ "$1" = inspect ] && [ "$4" = "$TEST_CONTROLLER" ]; then
  case "$3" in
    *workload.id*) printf '%s|ci-runner-farm/controller\n' "$TEST_CONTROLLER" ;;
    *Mounts*)
      root=$(realpath "$TEST_ROOT")
      printf '%s|%s\n' "$root" "$root"
      if [ -e "$TEST_ROOT/extra-mount" ]; then printf '%s/docker/%s|/overlay\n' "$root" "$TEST_SLOT"; fi
      if [ -e "$TEST_ROOT/shadowed-mount" ]; then printf '/unrelated-source|%s/docker\n' "$root"; fi
      ;;
    *) exit 1 ;;
  esac
  exit 0
fi
if [ "$1" = inspect ] && { [ "$4" = ci-runner-mirror ] || [ "$4" = "$TEST_MIRROR" ]; }; then
  case "$3" in
    *cache-root*)
      root="$TEST_ROOT"
      if [ -e "$TEST_ROOT/moved-cache" ]; then root="$root/previous-cache"; fi
      printf 'ci-runner-farm/controller|%s\n' "$root" ;;
    *resource*) echo true ;;
    *role*) echo mirror ;;
    *Id*) echo "$TEST_MIRROR" ;;
    *) exit 1 ;;
  esac
  exit 0
fi
test "$1" = inspect && test "$2" = --format && test "$4" = "$TEST_CONTAINER"
case "$3" in
  *workload.parent*cache-root*)
    root="$TEST_ROOT"
    if [ -e "$TEST_ROOT/moved-cache" ]; then root="$root/previous-cache"; fi
    printf 'ci-runner-farm/controller|%s\n' "$root" ;;
  *cache-root*)
    if [ -f "$TEST_ROOT/cache-label" ]; then cat "$TEST_ROOT/cache-label"; fi ;;
  *Mounts*)
    cat "$TEST_ROOT/runner-mounts" ;;
  *HostConfig.Tmpfs*)
    echo 'rw,exec,size=8g' ;;
  *workload.parent*)
    test ! -e "$TEST_ROOT/legacy-runner"
    printf '%s\n' "ci-runner-farm/controller" ;;
  *runner-name*) if [ ! -e "$TEST_ROOT/old-runner-name" ]; then printf '%s\n' "$TEST_RUNNER"; fi ;;
  *".Config.Env"*) printf '%s\n' "RUNNER_SCOPE=${TEST_SCOPE:-org}" "ORG_NAME=example-org" "REPO_URL=https://github.com/example-org/core" "RUNNER_NAME=$TEST_RUNNER" ;;
  *".State.Status"*)
    if [ -e "$TEST_ROOT/dead" ]; then echo 'dead|false|false|false|0'
    elif [ -e "$TEST_ROOT/exited" ]; then echo 'exited|false|false|false|0'
    elif [ -e "$TEST_ROOT/created" ]; then echo 'created|false|false|false|0'
    else echo 'running|true|false|false|11'; fi ;;
  *) exit 1 ;;
esac
DOCKER
chmod +x "$work/bin/docker"

managed_runner_snapshot() {
  [ "$1" = "$TEST_SLOT" ] || return 1
  printf '%s|github|runner|%s|abc\n' "$TEST_CONTAINER" "${TEST_SLOT##*-}"
}
provider_stop_owned_runner() {
  [ "$*" = "$TEST_SLOT $TEST_CONTAINER github" ] || return 1
  echo stop >>"$work/docker.log"
  touch "$work/exited"
}
crf_safe_cache_root() { realpath "$work"; }
crf_docker_storage_references() {
  if [ -n "${CRF_CONTROLLER_CONTAINER_ID:-}" ] && [ "${1:-}" != "$TEST_CONTROLLER" ]; then
    printf 'consumer|%s\n' "$(realpath "$work")"
  fi
  if [ -e "$work/referenced" ]; then
    printf 'consumer|%s/docker/%s\n' "$(realpath "$work")" "$TEST_SLOT"
  fi
  if [ -e "$work/trash-referenced" ]; then
    printf 'consumer|%s/work/.trash/retired/podman-root\n' "$(realpath "$work")"
  fi
}
github_purge_runner_storage() {
  [ "$1" = "$TEST_SLOT" ] && [ -e "$work/removed" ] || return 1
  [ ! -e "$work/purge-fails" ] || return 1
  echo purge >>"$work/docker.log"
}

gh_api() {
  [ "${GH_API_NO_CACHE:-}" = 1 ] || return 1
  printf '%s %s\n' "$1" "$2" >>"$work/api.log"
  case "$1 $2" in
    GET\ */actions/runners\?per_page=100\&name=*)
      [ ! -e "$work/unknown" ] || return 1
      if [ -e "$work/absent" ]; then
        printf '{"total_count":0,"runners":[]}\n'
      elif [ -e "$work/malformed" ]; then
        printf '{"total_count":0,"runners":{}}\n'
      else
        printf '{"total_count":1,"runners":[{"id":%s,"name":"%s","status":"online","busy":%s}]}\n' \
          "$(cat "$work/runner-id")" "$TEST_RUNNER" "$(cat "$work/busy")"
      fi ;;
    "GET /orgs/example-org/actions/runner-groups/23")
      echo '{"id":23,"default":false,"inherited":false,"visibility":"selected","allows_public_repositories":false}' ;;
    "GET /orgs/example-org/actions/runner-groups/23/repositories?per_page=1")
      if [ -e "$work/public" ]; then echo '{"total_count":1,"repositories":[{"id":52}]}'
      elif [ -e "$work/bad-repos" ]; then echo '{"total_count":0,"repositories":{}}'
      else echo '{"total_count":0,"repositories":[]}'; fi ;;
    "GET /orgs/example-org/actions/runner-groups/23/runners?per_page=100&page=1")
      if [ -e "$work/moved" ]; then
        printf '{"total_count":1,"runners":[{"id":45,"name":"%s"}]}\n' "$TEST_RUNNER"
      else echo '{"total_count":0,"runners":[]}'; fi ;;
    "PUT /orgs/example-org/actions/runner-groups/23/runners/45") touch "$work/moved" ;;
    DELETE\ */actions/runners/45)
      test -e "$work/exited"
      [ ! -e "$work/delete-fails" ] || return 1
      touch "$work/absent" ;;
    *) return 1 ;;
  esac
}

# A controller request fences local admission before the drain gets the lock.
export CRF_CONTROL_DIR="$work/control"
mkdir "$CRF_CONTROL_DIR"
runner_starts_allowed
printf 'stop %032d\n' 1 >"$CRF_CONTROL_DIR/request"
if runner_starts_allowed; then
  echo 'admitted a runner after the controller stop request' >&2
  exit 1
fi
rm "$CRF_CONTROL_DIR/request"
runner_starts_allowed
# These fixtures are called by the sourced runner engine.
# shellcheck disable=SC2034,SC2329
(
  crf_storage_start_admit() { return 0; }
  clear_dangling_endpoint() { printf 'stop %032d\n' 1 >"$CRF_CONTROL_DIR/request"; }
  docker() { touch "$work/admitted"; }
  ARGS=(example-image)
  if run_owned_github_container 1; then
    echo 'admitted a runner when Stop arrived during endpoint preparation' >&2
    exit 1
  fi
  test ! -e "$work/admitted"
)
rm "$CRF_CONTROL_DIR/request"
unset CRF_CONTROL_DIR

# A route that can still receive repository jobs cannot qualify before Start.
github_validate_drain_route
touch "$work/public"
if github_validate_drain_route; then
  echo 'accepted a drain group with repository access' >&2
  exit 1
fi
rm "$work/public"

# A contended drain pass can retry. A lock error stops the transaction.
# shellcheck disable=SC2329
(
  flock() {
    test "$*" = "--timeout 20 --conflict-exit-code 75 8" || return 1
    return "$lock_result"
  }
  result=0 lock_result=75
  with_fleet_lock drain true || result=$?
  test "$result" -eq 75
  result=0 lock_result=71
  with_fleet_lock drain true || result=$?
  test "$result" -eq 1
)

# The controller's startup preflight only checks the drain group for GitHub
# organization runners. Repository registrations can still wait for exit.
# The fixture stops at provisioning, after the route decision.
# shellcheck disable=SC2329
(
  runner_starts_allowed() { return 0; }
  validate_runner_mode() { return 0; }
  pool_tokens_ready() { return 0; }
  pool_mode_enabled() { return 1; }
  gitlab_validate_settings() { return 0; }
  public_repo_problem() { return 0; }
  gitlab_assert_no_orphan_manager_configs() { return 0; }
  managed_names() { return 0; }
  provision_preflight() { touch "$work/provisioning"; return 1; }
  github_validate_drain_route() { touch "$work/checked-route"; return 1; }

  CRF_BOUND_CACHE_ROOT="$work" CACHE_ROOT="$work" GH_SCOPE=org CI_PROVIDER=github cmd_start && exit 1
  test -e "$work/checked-route" && test ! -e "$work/provisioning" || exit 1
  rm -- "$work/checked-route"
  CRF_BOUND_CACHE_ROOT="$work" CACHE_ROOT="$work" GH_SCOPE=repo CI_PROVIDER=github cmd_start && exit 1
  test ! -e "$work/checked-route" && test -e "$work/provisioning" || exit 1
  rm -- "$work/provisioning"
  CRF_BOUND_CACHE_ROOT="$work" CACHE_ROOT="$work" GH_SCOPE=repo CI_PROVIDER=gitlab cmd_start && exit 1
  test ! -e "$work/checked-route" && test -e "$work/provisioning" || exit 1
  rm -- "$work/provisioning"
)

# Existing runners may only be adopted through the same Core cache binding.
export CRF_BOUND_CACHE_ROOT="$work" CACHE_ROOT="$work"
controller_verify_runner_storage "$TEST_SLOT"
test "$(mirror_resolve_owned_id)" = "$TEST_MIRROR"
touch "$work/moved-cache"
if controller_verify_runner_storage "$TEST_SLOT"; then
  echo 'reused a runner from an earlier cache binding' >&2
  exit 1
fi
if mirror_resolve_owned_id; then
  echo 'reused an image cache mirror from an earlier binding' >&2
  exit 1
fi
# The cleanup path calls the fixtures indirectly.
# shellcheck disable=SC2329
(
  docker() {
    case "$1" in
      ps) echo ci-runner-validate-111111111111 ;;
      rm) touch "$work/validation-removed" ;;
      *) command docker "$@" ;;
    esac
  }
  owned_container_snapshot() { printf '%s|github|validate|99|abc\n' "$TEST_CONTAINER"; }
  if cleanup_orphan_github_validations; then
    echo 'removed a validation container from an earlier binding' >&2
    exit 1
  fi
  test ! -e "$work/validation-removed"
)
rm "$work/moved-cache"
unset CRF_BOUND_CACHE_ROOT

# A GitHub controller must leave host-package GitLab jobs and sidecars alone.
# shellcheck disable=SC2329
(
  boot_autostart_stop() { return 0; }
  recommendation_history_stop() { return 0; }
  autoscale_stop() { return 0; }
  imageupdate_stop() { return 0; }
  lifecycle_stop() { return 0; }
  reconcile_stop() { return 0; }
  managed_names() { return 0; }
  github_drain_recover() { return 0; }
  gitlab_assert_no_orphan_manager_configs() { touch "$work/gitlab-cleanup"; }
  gitlab_stop_cleanup() { touch "$work/gitlab-cleanup"; }
  gitlab_cleanup_orphan_sidecars() { touch "$work/gitlab-cleanup"; }
  cleanup_orphan_github_validations() { return 0; }
  docker() { return 1; }
  firewall_clear() { return 0; }
  CRF_BOUND_CACHE_ROOT="$work" CACHE_ROOT="$work" cmd_stop drained
  test ! -e "$work/gitlab-cleanup"
)

expect() {
  local expected="$1" actual=0
  shift
  github_drain_runner "$TEST_SLOT" "$@" || actual=$?
  [ "$actual" = "$expected" ] || { echo "expected drain status $expected, got $actual" >&2; exit 1; }
}

# Move this exact persistent registration once. Allow the job to finish,
# including when the local worker still exists after GitHub reports idle.
echo true >"$work/busy"
echo 45 >"$work/runner-id"
expect 75
test -e "$work/moved"
expect 75
echo false >"$work/busy"
touch "$work/worker"
expect 75
test ! -e "$work/docker.log"
rm "$work/worker"
touch "$work/delete-fails"
expect 1
test "$(cat "$work/docker.log")" = stop
rm "$work/delete-fails"
echo 99 >"$work/runner-id"
expect 1
test "$(cat "$work/docker.log")" = stop
echo 45 >"$work/runner-id"
touch "$work/purge-fails"
expect 1
test "$(cat "$work/docker.log")" = "$(printf 'stop\nremove')"
test -f "$work/.controller/drain/$TEST_CONTAINER"
rm "$work/purge-fails"
mkdir -p "$work/docker/$TEST_SLOT"
export CRF_CONTROLLER_CONTAINER_ID="$TEST_CONTROLLER"
touch "$work/referenced"
if github_drain_recover; then
  echo 'recovery purged a referenced store' >&2
  exit 1
fi
test -f "$work/.controller/drain/$TEST_CONTAINER"
rm "$work/referenced"
touch "$work/extra-mount"
if github_drain_recover; then
  echo 'recovery ignored a separate overlapping controller mount' >&2
  exit 1
fi
rm "$work/extra-mount"
touch "$work/shadowed-mount"
if github_drain_recover; then
  echo 'recovery ignored a controller bind that shadows the store' >&2
  exit 1
fi
rm "$work/shadowed-mount"
github_drain_recover
test "$(cat "$work/docker.log")" = "$(printf 'stop\nremove\npurge')"
test ! -e "$work/.controller/drain/$TEST_CONTAINER"
test "$(grep -c '^PUT ' "$work/api.log")" = 1

# A later trash sweep can remove a retired tree behind the controller's own
# cache bind, but must preserve it while another container references it.
mkdir -p "$work/work/.trash/retired/podman-root"
touch "$work/trash-referenced"
github_work_trash_sweep
test -d "$work/work/.trash/retired/podman-root"
rm "$work/trash-referenced"
github_work_trash_sweep
test ! -e "$work/work/.trash/retired"

# The same immutable owner can outlive the controller that created it.
rm "$work/docker.log" "$work/removed"
host() { printf 'replacement-controller\n'; }
[ "$(host)" != example ]
expect 0
test "$(cat "$work/docker.log")" = "$(printf 'remove\npurge')"

# An ephemeral runner that exited and deregistered by itself needs no group.
rm "$work/docker.log" "$work/api.log" "$work/moved" "$work/removed"
RUNNER_DRAIN_GROUP_ID=""
expect 0
test "$(cat "$work/docker.log")" = "$(printf 'remove\npurge')"
test "$(grep -c 'runner-groups\|^DELETE' "$work/api.log" || true)" = 0

# An owned container which never started and has no remote registration can
# be removed. A malformed remote list cannot authorize that removal.
rm "$work/docker.log" "$work/exited" "$work/removed" "$work/absent"
touch "$work/created" "$work/malformed"
expect 1
test ! -e "$work/docker.log"
rm "$work/malformed"
touch "$work/absent"
expect 0
test "$(cat "$work/docker.log")" = "$(printf 'remove\npurge')"

# A live repository runner without group routing, an uncertain lookup and a
# group with repository access all retain the runner.
rm "$work/docker.log" "$work/created" "$work/removed" "$work/absent"
export TEST_SCOPE=repo
GH_SCOPE=repo
expect 75
unset TEST_SCOPE
rm "$work/.controller/drain/$TEST_CONTAINER"
GH_SCOPE=org
RUNNER_DRAIN_GROUP_ID=23
touch "$work/unknown"
expect 1
rm "$work/unknown"
touch "$work/public"
expect 1
rm "$work/public"
touch "$work/bad-repos"
expect 1
test ! -e "$work/moved"
test ! -e "$work/docker.log"

# The legacy package proves the existing runner's cache binding without a
# controller parent. A conflicting slot mount overrides shared cache evidence.
rm "$work/bad-repos" "$work/.controller/drain/$TEST_CONTAINER"
touch "$work/legacy-runner"
legacy_drain_enabled
legacy_drain_begin
root="$(realpath "$work")"
printf '/home/runner/.npm|%s/npm\n/var/lib/docker|%s/previous-cache/docker/%s\n' "$root" "$root" "$TEST_SLOT" >"$work/runner-mounts"
expect 1
test ! -e "$work/moved"
printf '/home/runner/.npm|%s/npm\n' "$root" >"$work/runner-mounts"
echo true >"$work/busy"
expect 75
test -e "$work/moved"
echo false >"$work/busy"
touch "$work/worker"
expect 75
test ! -e "$work/docker.log"
rm "$work/worker"
printf '%s\n' "$root" >"$work/cache-label"
expect 0
test "$(cat "$work/docker.log")" = "$(printf 'stop\nremove\npurge')"

# A pre-upgrade, fixed-name runner with a temporary workspace and no cache
# binds still retires its exact registration. It leaves slot storage alone.
rm -- "$work/docker.log" "$work/removed" "$work/exited" "$work/moved" "$work/absent" "$work/cache-label"
touch "$work/old-runner-name"
: >"$work/runner-mounts"
export TEST_RUNNER=example-ci-runner-1
expect 75
expect 0
test "$(cat "$work/docker.log")" = "$(printf 'stop\nremove')"
# A native named pool with a lowered ceiling withdraws only its excess
# runner. A later increase does not abandon an already withdrawn owner.
rm -- "$work/docker.log" "$work/removed" "$work/exited" "$work/moved" "$work/absent" "$work/old-runner-name" "$work/legacy-runner"
legacy_drain_pending() { return 1; }
export CRF_BOUND_CACHE_ROOT="$work" CACHE_ROOT="$work"
export TEST_SLOT=ci-runner-build-3 TEST_RUNNER=example-ci-runner-build-3-raabbcc
export AUTOSCALE=true RUNNER_MODE=pools
export RUNNER_POOLS='v3|build|general-build|unraid,build|2|2|2|1|4|16g|builtin'
: >"$work/api.log"
echo true >"$work/busy"
touch "$work/worker"
controller_slot_needs_retirement "$TEST_SLOT" "$TEST_CONTAINER" github 3
! controller_slot_needs_retirement ci-runner-build-2 "$TEST_CONTROLLER" github 2
if GH_SCOPE=repo controller_slot_needs_retirement "$TEST_SLOT" "$TEST_CONTAINER" github 3; then
  echo 'repository-scoped runner incorrectly marked for live retirement' >&2
  exit 1
fi
expect 1 scale-down "$TEST_MIRROR"
test ! -s "$work/api.log"
# These fixtures are used only by the sourced reconciliation and lifecycle paths.
# shellcheck disable=SC2329
(
  managed_names() { printf '%s\n' "$TEST_SLOT"; }
  reload_locked_snapshot() { return 0; }
  github_runner_exited() { touch "$work/unexpected-recycle"; return 1; }
  recreate_stopped_runner() { touch "$work/unexpected-refill"; return 1; }

  lifecycle_replace "$TEST_SLOT"
  start_stopped_managed
  test ! -e "$work/unexpected-recycle"
  test ! -e "$work/unexpected-refill"
  reconcile_stale_runners
)
test -e "$work/moved"
test ! -e "$work/docker.log"
grep -Fqx "$TEST_SLOT|/orgs/example-org|$TEST_RUNNER|45|draining|scale-down" "$work/.controller/drain/$TEST_CONTAINER"

export RUNNER_POOLS='v3|build|general-build|unraid,build|2|2|3|1|4|16g|builtin'
controller_slot_needs_retirement "$TEST_SLOT" "$TEST_CONTAINER" github 3
(
  export RUNNER_MODE=single NAME_PREFIX=ci-runner AUTOSCALE_MAX=4
  export TEST_SLOT=ci-runner-3
  printf '%s\n' "$TEST_CONTAINER" > "$RUNDIR/poison-pending.$TEST_SLOT"
  provider_build_poison_scan() { return 0; }
  runner_busy() { return 1; }
  heal_poisoned_runners
  test ! -e "$RUNDIR/poison-healed.$TEST_SLOT"
  test ! -e "$work/docker.log"
)
(
  managed_names() { printf '%s\n' "$TEST_SLOT"; }
  crf_docker_storage_pressure() { return 0; }
  cmd_prune_completed_docker --pressure
  test ! -e "$work/docker.log"
)
echo false >"$work/busy"
expect 75 scale-down "$TEST_CONTAINER"
test ! -e "$work/docker.log"
rm "$work/worker"
expect 0 scale-down "$TEST_CONTAINER"
test "$(cat "$work/docker.log")" = "$(printf 'stop\nremove')"
test ! -e "$work/.controller/drain/$TEST_CONTAINER"
! controller_slot_needs_retirement "$TEST_SLOT" "$TEST_CONTAINER" github 3

# Finish an interrupted scale cleanup without consuming other drain records
# or deleting the now unreferenced slot cache.
printf '%s\n' "$TEST_SLOT|/orgs/example-org|$TEST_RUNNER|45|retiring-keep-storage|scale-down" \
  >"$work/.controller/drain/$TEST_CONTAINER"
printf '%s\n' 'ci-runner-1|/orgs/example-org|example-ci-runner-1|44|draining' \
  >"$work/.controller/drain/$TEST_MIRROR"
# A new controller must recover this terminal record before admission
# can create a replacement after the ceiling was raised.
# shellcheck disable=SC2329
(
  managed_names() { return 0; }
  pool_tokens_ready() { return 0; }
  github_validate_drain_route() { return 0; }
  public_repo_problem() { return 0; }
  gitlab_assert_no_orphan_manager_configs() { return 0; }
  provision_preflight() { return 0; }
  gitlab_cleanup_orphan_sidecars() { return 0; }
  start_configured_capacity() {
    test ! -e "$work/.controller/drain/$TEST_CONTAINER" && touch "$work/admitted"
  }
  current_count() { echo 0; }
  recommendation_history_start() { return 0; }
  autoscale_start() { return 0; }
  imageupdate_start() { return 0; }
  cmd_start
  test -e "$work/admitted"
)
test ! -e "$work/.controller/drain/$TEST_CONTAINER"
test -e "$work/.controller/drain/$TEST_MIRROR"
test "$(cat "$work/docker.log")" = "$(printf 'stop\nremove')"

# Excess slots wait independently. A busy first slot cannot hold the next
# one in routing or keep the pool from counting its in-ceiling capacity.
# shellcheck disable=SC2329
(
  export RUNNER_POOLS='v3|build|general-build|unraid,build|2|2|2|1|4|16g|builtin'
  managed_names() { printf '%s\n' ci-runner-build-3 ci-runner-build-4; }
  runner_pool() { printf 'build\n'; }
  managed_runner_snapshot() {
    case "$1" in
      ci-runner-build-3) printf '%s|github|runner|3|abc\n' "$TEST_CONTAINER" ;;
      ci-runner-build-4) printf '%s|github|runner|4|abc\n' "$TEST_CONTROLLER" ;;
      *) return 1 ;;
    esac
  }
  reload_locked_snapshot() { return 0; }
  github_drain_runner() {
    printf '%s\n' "$1" >> "$work/rotation.log"
    return 75
  }
  test "$(pool_start_target build)" = 2
  reconcile_stale_runners
  reconcile_stale_runners
  reconcile_stale_runners
  test "$(cat "$work/rotation.log")" = "$(printf 'ci-runner-build-4\nci-runner-build-3\nci-runner-build-4')"
)

# Docker can leave a dead container after the last job. Complete only the
# verified retirement for the old ID and keep the cache.
rm -- "$work/removed" "$work/docker.log"
touch "$work/dead"
printf '%s\n' "$TEST_SLOT|/orgs/example-org|$TEST_RUNNER|45|draining|scale-down" \
  >"$work/.controller/drain/$TEST_CONTAINER"
expect 0 scale-down "$TEST_CONTAINER"
test "$(cat "$work/docker.log")" = remove
test ! -e "$work/.controller/drain/$TEST_CONTAINER"
(
  export RUNNER_MODE=single AUTOSCALE_MIN=4 AUTOSCALE_MAX=2
  pool_activate() { return 0; }
  start_one() { printf '%s\n' "$1" >> "$work/started"; }
  start_configured_capacity
  test "$(cat "$work/started")" = "$(printf '1\n2')"
)
echo 'github drain: ok'
