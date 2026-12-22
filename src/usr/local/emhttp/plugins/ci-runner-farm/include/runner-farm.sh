#!/bin/bash
###############################################################################
# CI Runner Farm - manage GitHub Actions or GitLab CI runners as Docker
# containers on Unraid. Multiple concurrent runners, container-only (no VM),
# warm shared caches on a fast pool, resource-capped so builds coexist with
# the host and the other workloads.
#
# Subcommands:
#   start            provision RUNNER_COUNT runner containers
#   stop             stop+remove all managed runner containers
#   restart          stop then start
#   scale <N>        grow/shrink the fleet to N runners
#   status           human-readable fleet table
#   status-json      machine-readable status for the web UI
#   history-daemon   background live-usage sampler for job-duration history
#   logs <i>         tail logs for runner i
#   validate         dry-provision the selected provider to prove its generated
#                    config, mounts, limits, and image, then remove it
#   prune-cache      clear the shared cache root
#   prune-retired-docker read-only snapshot of unreferenced slot Docker stores
#   prune-completed-docker [--dry-run|--apply] lifecycle cleanup of completed DinD owners
###############################################################################
set -uo pipefail

PLUGIN="ci-runner-farm"
CFGDIR="${CRF_CFGDIR:-/boot/config/plugins/${PLUGIN}}"
# Ephemeral runtime caches/locks live on tmpfs, not the USB flash (they are
# rewritten every 60-300s while a settings tab is open — a flash-wear antipattern).
RUNDIR="${CRF_RUNDIR:-/var/local/emhttp/${PLUGIN}}"
mkdir -p "$RUNDIR" 2>/dev/null || RUNDIR="$CFGDIR"
HOST_DOCKER_CONFIG="$RUNDIR/docker-auth"
CFG="${CFGDIR}/${PLUGIN}.cfg"
TOKEN_FILE="${CFGDIR}/token"
GITLAB_RUNNER_TOKEN_FILE="${CFGDIR}/gitlab-runner-token"
GITLAB_API_TOKEN_FILE="${CFGDIR}/gitlab-api-token"
GITLAB_CA_FILE="${CFGDIR}/gitlab-ca.crt"
REGISTRY_TOKEN_FILE="${CFGDIR}/registry-token"
MANAGED_LABEL="net.unraid.ci-runner-farm.managed=true"
NAME_PREFIX="ci-runner"

# ---- defaults (overridden by ci-runner-farm.cfg) ---------------------------
CI_PROVIDER="github"                  # github | gitlab (one active provider per farm)
GH_SCOPE="repo"                       # repo | org
GH_OWNER="unraid"
GH_REPOS="unraid/repo-a unraid/repo-b"
RUNNER_GROUP=""
RUNNER_DRAIN_GROUP_ID=""            # non-default GitHub org group with no repositories
GITLAB_URL="https://gitlab.com"       # GitLab.com or a self-managed base URL
GITLAB_RUNNER_IMAGE="gitlab/gitlab-runner:alpine" # official persistent manager image
GITLAB_PROJECTS=""                    # optional space-separated paths for advisory API telemetry
GITLAB_SHUTDOWN_TIMEOUT="7200"        # graceful SIGQUIT drain before Docker force-stops a manager
GITLAB_ALLOWED_IMAGES=""              # optional space-separated Docker image patterns; empty = GitLab default (all)
GITLAB_ALLOWED_SERVICES=""            # optional space-separated service-image patterns; empty = GitLab default (all)
GITLAB_PULL_POLICY="auto"             # auto | always | if-not-present; auto preserves built-in/remote behavior
GITLAB_SHM_SIZE="0"                   # job/service /dev/shm size in bytes; 0 = Docker default
GITLAB_DIND_IMAGE="docker:27-dind"    # private executor daemon; deliberately not user-configurable yet
RUNNER_COUNT=4
RUNNER_LABELS="self-hosted,unraid,build"
RUNNER_MODE="single"                  # single | pools (provider-neutral classic pools)
RUNNER_POOLS=""                       # semicolon-separated validated V3 pool records
QUEUED_POOLS="false"                  # retired setting; true requires configuration migration
ELASTIC_POOLS="false"                 # retired setting; true requires configuration migration
DOCKER_CACHE_MIN_FREE_PERCENT="15"     # reclaim completed DinD stores below this free-space threshold; 0 disables
DOCKER_CACHE_BUILDERS=""              # optional comma-separated reusable Buildx builder names eligible for pressure eviction
PODMAN_POOL_STORAGE="false"           # qualified ephemeral GitHub DinD: private Podman stores on the pool
STORAGE_START_GUARD="false"           # GitHub start/pull admission; independent from cache cleanup
STORAGE_START_MIN_BYTES="0"           # enabled policy requires explicit positive byte and inode floors
STORAGE_START_MIN_INODES="0"
DOCKER_JOB_PRUNE="false"              # persistent DinD: prune job Docker state and, under pressure, unused images and other checkouts after each job
DOCKER_STORE_BUDGET_GIB="0"           # GitHub DinD: per-slot inner Docker store budget, enforced after each job; 0 disables
RETIRED_STORE_CLEANUP="false"         # GitHub: reclaim storage of slots that no longer exist (pool removed or above its maximum)
RUNNER_IMAGE_PRUNE="false"            # remove superseded runner images from the host Docker store; keeps one previous image
RUNNER_CPUS=""                        # per-runner CPU cap; empty = uncapped (CFS time-shares fairly)
CPU_PINNING="false"                   # true => GitHub runners with a whole-number CPU cap also get a cpuset of that
                                      # size, so tools see the right CPU count; the --cpus cap and accounting stay.
CPU_PINNING_WHOLE_CORES="false"       # true => with CPU_PINNING, a cpuset is every SMT thread of N whole cores, not N threads
RUNNER_MEMORY="16g"                   # per-runner memory cap (kept: memory isn't time-shared like CPU)
CACHE_ROOT="/mnt/cache/github-runner" # must be a dedicated SUBDIR under a pool/disk, never a bare mount root (see crf_safe_cache_root)
WORK_TMPFS_SIZE="8g"                  # empty => bind workdir to pool instead of RAM
USER_SHARE_MOUNTS=""                  # optional user-share bind mounts exposed to jobs: host-path:container-path:ro|rw
IMAGE_SOURCE="builtin"                # builtin = run the locally-built image; remote = pull IMAGE from a registry
BUILTIN_IMAGE="ci-runner-farm-runner:latest"  # legacy/GitHub tag produced by build-image
GITLAB_BUILTIN_IMAGE="ci-runner-farm-gitlab-job:latest" # GitLab default job-image tag
IMAGE=""                              # remote image ref, used when IMAGE_SOURCE=remote (e.g. ghcr.io/org/img:tag)
EPHEMERAL="false"                     # true => runner deregisters after each job
RUN_AS_ROOT="false"                   # false => jobs run as non-root 'runner' (sudo+docker groups), like
                                      # GitHub-hosted runners. true => jobs run as root (legacy).
GH_APP_ID=""                          # GitHub App id; with GH_APP_INSTALLATION_ID and $CFGDIR/github-app-key.pem
GH_APP_INSTALLATION_ID=""             # the Farm uses one-hour installation tokens instead of the PAT (github-app.sh)
ACCESS_TOKEN=""                       # GitHub PAT (repo scope; +admin:org for org; +read:packages if reused for private GHCR). Stays host-side:
                                      # runners get a short-lived registration token, never the PAT itself.
GITLAB_RUNNER_TOKEN=""                # reusable glrt- auth token; written into mode-0600 per-slot config.toml
GITLAB_API_TOKEN=""                   # optional read_api token, host-side telemetry only
SHARE_DOCKER_SOCK="false"             # mount host docker.sock for service containers (ignored when DIND=true).
                                      # Off by default: it gives jobs root-equivalent host access — opt in only
                                      # for trusted/private repos. DIND=true (the default) supersedes it anyway.
DIND="true"                           # docker-in-docker: each runner gets its own daemon (--privileged).
                                      # Fixes GitHub Actions services: networking + 'port already allocated' collisions.
SHARED_IMAGE_CACHE="true"             # run a shared pull-through registry mirror so every DinD runner
                                      # reuses pulled images (postgres, etc.) instead of each pulling cold.
MIRROR_NAME="ci-runner-mirror"        # cache persists on the pool across restarts.
MIRROR_PORT="5000"
# ---- network isolation -----------------------------------------------------
NETWORK_ISOLATION="off"               # off     = runners on the default docker bridge (legacy).
                                      # isolate = dedicated bridge; runners can't reach your OTHER
                                      #           Unraid containers (docker inter-network isolation).
                                      # strict  = isolate + DOCKER-USER egress rules that block the
                                      #           runners from the Unraid host + your LAN (RFC1918),
                                      #           while still allowing the internet + the shared mirror.
RUNNER_NETWORK="ci-runner-net"        # name of the dedicated bridge (created when isolation != off).
                                      # Docker auto-allocates its subnet; we read it back for the rules.
ARTIFACT_ENDPOINT=""                 # optional HTTP(S) artifact service allowed through strict isolation
RUNNER_DNS=""                         # GitHub only: up to 3 space-separated IPv4 upstream resolvers given to runners
                                      # as --dns; empty = inherit the host's. Docker's embedded DNS tries each
                                      # upstream once (4 s), so a single upstream turns one lost packet into SERVFAIL.
FW_TAG="ci-runner-farm"               # iptables comment tag used to find/remove our DOCKER-USER rules
# ---- private registry auth: docker login so the host can pull a private IMAGE
REGISTRY_SERVER=""                     # e.g. ghcr.io — registry to docker login (empty = skip)
REGISTRY_USERNAME=""                   # registry username (password/token stored in registry-token file)
REGISTRY_TOKEN=""                      # registry password/token (loaded from registry-token file)
# ---- warm caches mounted into every runner (host-subdir:container-path) -----
# Cache mounts target the runner's home (/home/runner) so the non-root 'runner'
# user can read/write them (it cannot even traverse /root). RUNNER_UID:RUNNER_GID
# own the host cache dirs so the non-root runner can write (see ensure_dirs).
RUNNER_UID="1001"                     # uid of the image's 'runner' user (myoung34/github-runner)
RUNNER_GID="121"                      # gid of the 'runner' group
CACHE_MOUNTS="pnpm-store:/home/runner/.local/share/pnpm/store npm:/home/runner/.npm yarn:/home/runner/.cache/yarn ms-playwright:/home/runner/.cache/ms-playwright"
# ---- autoscaling (live runner state; provider API queue is display-only) -----
AUTOSCALE="false"                     # true => a daemon grows/shrinks the fleet by demand
AUTOSCALE_MIN="2"                     # never go below this many runners
AUTOSCALE_MAX="16"                    # never go above this many
AUTOSCALE_MIN_IDLE="2"                # keep at least this many idle (warm) runners as headroom
AUTOSCALE_STEP="2"                    # add/remove this many per adjustment
AUTOSCALE_INTERVAL="30"              # seconds between checks
AUTOSCALE_IDLE_GRACE="5"             # consecutive over-idle checks before scaling down (anti-flap)
REPO_DEMAND_ASSIGNMENT="false"       # true => GitHub repo scope: queued jobs decide which target repo a runner serves
GROWTH_BACKPRESSURE="false"          # true => autoscale starts above the minimum wait for host CPU/memory headroom
GROWTH_CPU_CEILING="80"              # withhold growth while host CPU busy percent is above this (1-100)
GROWTH_MEMORY_RESERVE="8g"           # withhold growth unless MemAvailable >= runner memory limit + this reserve
# ---- build-poison self-heal (see heal_poisoned_runners) ----------------------
# Internal cadence/bounds, deliberately not web-settable. The CRF_* environment
# overrides exist for the test harness, not for operators.
POISON_SCAN_INTERVAL="${CRF_POISON_SCAN_INTERVAL:-300}"           # min seconds between failed-job log scans
POISON_SCAN_LOOKBACK="${CRF_POISON_SCAN_LOOKBACK:-1800}"          # only consider workflow runs created this recently
POISON_HEAL_MIN_INTERVAL="${CRF_POISON_HEAL_MIN_INTERVAL:-3600}"  # at most one buildkit reset per slot per hour
# ---- layer-integrity self-heal (see heal_corrupt_layers) --------------------
# Internal bounds, deliberately not web-settable; CRF_* overrides are for tests.
LAYER_SCAN_INTERVAL="${CRF_LAYER_SCAN_INTERVAL:-600}"          # min seconds between idle-slot scans of one store
LAYER_SCAN_BUDGET="${CRF_LAYER_SCAN_BUDGET:-10}"               # max seconds one store scan may spend reading
LAYER_SCAN_TICK_BUDGET="${CRF_LAYER_SCAN_TICK_BUDGET:-15}"     # max seconds of idle-slot scans per lifecycle tick
LAYER_SCAN_MIN_AGE="${CRF_LAYER_SCAN_MIN_AGE:-120}"            # leave layers younger than this for a later scan
LAYER_SCAN_MAX_FILE="${CRF_LAYER_SCAN_MAX_FILE:-67108864}"     # skip checked entries larger than this (bytes)
LAYER_HEAL_MIN_INTERVAL="${CRF_LAYER_HEAL_MIN_INTERVAL:-3600}" # at most one cache eviction per slot per hour
# ---- job lifecycle enforcement --------------------------------------------
# Internal cadence/bounds, deliberately not web-settable. The watchdog runs
# independently of autoscaling so a fixed-size fleet receives the same cleanup.
LIFECYCLE_INTERVAL="30"                  # seconds between idle-slot checks
LIFECYCLE_CONFIRMATIONS="2"              # consecutive failed checks before recycle
LIFECYCLE_YIELD="1"                      # seconds fleet.lock stays free between slots
LIFECYCLE_PID_PRESSURE_PERCENT="75"      # idle-slot PID pressure that needs recycle
# ---- image auto-update: keep the runner image current, roll the fleet --------
IMAGE_AUTOUPDATE="false"             # true => a daemon periodically pulls the runner image and,
                                     # when the digest moves, recreates runners on the new image.
IMAGE_AUTOUPDATE_INTERVAL="1800"     # seconds between update checks (default 30 min)
IMAGE_DRAIN_TIMEOUT="3600"           # max seconds to wait for a busy runner to finish its job
                                     # before leaving it on the old image this cycle (0 = wait forever)
# shellcheck disable=SC2034  # consumed only by RunnerFarmDashboard.page's Cond, never inside this script
DASHBOARD_WIDGET_ENABLE="true"       # show the Main->Dashboard status tile (read only by RunnerFarmDashboard.page's Cond)
# ----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-pools.sh
. "$SCRIPT_DIR/runner-pools.sh"
# shellcheck source=/dev/null
# shellcheck source=src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-recommendations.sh
. "$SCRIPT_DIR/runner-recommendations.sh"
# shellcheck source=src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-history.sh
. "$SCRIPT_DIR/runner-history.sh"
# shellcheck source=src/usr/local/emhttp/plugins/ci-runner-farm/include/cpu-pinning.sh
. "$SCRIPT_DIR/cpu-pinning.sh"
# shellcheck source=src/usr/local/emhttp/plugins/ci-runner-farm/include/growth-backpressure.sh
. "$SCRIPT_DIR/growth-backpressure.sh"
# shellcheck source=src/usr/local/emhttp/plugins/ci-runner-farm/include/phase-timing.sh
. "$SCRIPT_DIR/phase-timing.sh"
# shellcheck source=src/usr/local/emhttp/plugins/ci-runner-farm/include/github-app.sh
. "$SCRIPT_DIR/github-app.sh"
# shellcheck source=src/usr/local/emhttp/plugins/ci-runner-farm/include/pnpm-recovery.sh
. "$SCRIPT_DIR/pnpm-recovery.sh"

# Durable aggregate recommendation history lives under the plugin config
# directory; active snapshots and locks remain on tmpfs in RUNDIR.
HISTORY_FILE="${CRF_HISTORY_FILE:-${CFGDIR}/recommendations.history}"

# Allowlist of keys the settings page may set. load_cfg only ever assigns these.
CFG_KEYS="CI_PROVIDER GH_SCOPE GH_OWNER GH_REPOS RUNNER_GROUP RUNNER_DRAIN_GROUP_ID GH_APP_ID GH_APP_INSTALLATION_ID GITLAB_URL GITLAB_RUNNER_IMAGE GITLAB_PROJECTS GITLAB_SHUTDOWN_TIMEOUT \
GITLAB_ALLOWED_IMAGES GITLAB_ALLOWED_SERVICES GITLAB_PULL_POLICY GITLAB_SHM_SIZE \
RUNNER_COUNT RUNNER_LABELS RUNNER_MODE RUNNER_POOLS ELASTIC_POOLS QUEUED_POOLS DOCKER_CACHE_MIN_FREE_PERCENT DOCKER_CACHE_BUILDERS DOCKER_JOB_PRUNE DOCKER_STORE_BUDGET_GIB RETIRED_STORE_CLEANUP RUNNER_IMAGE_PRUNE PODMAN_POOL_STORAGE STORAGE_START_GUARD STORAGE_START_MIN_BYTES STORAGE_START_MIN_INODES \
RUNNER_CPUS CPU_PINNING CPU_PINNING_WHOLE_CORES RUNNER_MEMORY CACHE_ROOT WORK_TMPFS_SIZE USER_SHARE_MOUNTS IMAGE_SOURCE IMAGE EPHEMERAL \
RUN_AS_ROOT REGISTRY_SERVER REGISTRY_USERNAME CACHE_MOUNTS SHARE_DOCKER_SOCK DIND \
SHARED_IMAGE_CACHE NETWORK_ISOLATION RUNNER_NETWORK RUNNER_DNS ARTIFACT_ENDPOINT MIRROR_PORT AUTOSCALE AUTOSCALE_MIN \
AUTOSCALE_MAX AUTOSCALE_MIN_IDLE AUTOSCALE_STEP AUTOSCALE_INTERVAL \
AUTOSCALE_IDLE_GRACE REPO_DEMAND_ASSIGNMENT GROWTH_BACKPRESSURE GROWTH_CPU_CEILING GROWTH_MEMORY_RESERVE \
IMAGE_AUTOUPDATE IMAGE_AUTOUPDATE_INTERVAL IMAGE_DRAIN_TIMEOUT \
DASHBOARD_WIDGET_ENABLE"

# The subset of the allowlist whose values reach arithmetic contexts ($(( )), seq,
# sleep, integer tests). Bash EVALUATES the contents of a variable used inside
# $(( )), so a cfg value like 'a[$(cmd)]' would not merely be wrong there — it
# would run. Shape-check these at parse time so nothing else has to. Keys whose
# values are legitimately non-integer stay off this list: RUNNER_CPUS (decimal),
# RUNNER_MEMORY and WORK_TMPFS_SIZE (unit-suffixed).
CFG_NUMERIC_KEYS="STORAGE_START_MIN_BYTES STORAGE_START_MIN_INODES RUNNER_COUNT MIRROR_PORT AUTOSCALE_MIN AUTOSCALE_MAX AUTOSCALE_MIN_IDLE \
AUTOSCALE_STEP AUTOSCALE_INTERVAL AUTOSCALE_IDLE_GRACE IMAGE_AUTOUPDATE_INTERVAL \
IMAGE_DRAIN_TIMEOUT GITLAB_SHUTDOWN_TIMEOUT GITLAB_SHM_SIZE DOCKER_CACHE_MIN_FREE_PERCENT DOCKER_STORE_BUDGET_GIB GROWTH_CPU_CEILING"

# Read ci-runner-farm.cfg WITHOUT sourcing it (the file is written by the web form, so
# sourcing would execute anything a crafted value smuggled in). Parse KEY="value"
# lines ourselves and assign via printf -v — a literal string set, never eval'd —
# and only for keys on the allowlist above.
load_cfg() {
  # Omitting an optional policy is an explicit opt-out on daemon reload.
  RUNNER_DRAIN_GROUP_ID=""
  DOCKER_CACHE_BUILDERS=""
  DOCKER_JOB_PRUNE="false"
  DOCKER_STORE_BUDGET_GIB="0"
  RETIRED_STORE_CLEANUP="false"
  RUNNER_IMAGE_PRUNE="false"
  PODMAN_POOL_STORAGE="false"
  STORAGE_START_GUARD="false"
  STORAGE_START_MIN_BYTES="0"
  STORAGE_START_MIN_INODES="0"
  RUNNER_DNS=""
  REPO_DEMAND_ASSIGNMENT="false"
  GROWTH_BACKPRESSURE="false"
  CPU_PINNING_WHOLE_CORES="false"
  [ -f "$CFG" ] || return 0
  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue;; esac
    [ "${line#*=}" = "$line" ] && continue           # no '=' on the line
    key="${line%%=*}"; val="${line#*=}"
    key="${key//[[:space:]]/}"
    case "$key" in *[!A-Za-z0-9_]*|'') continue;; esac
    case " $CFG_KEYS " in *" $key "*) ;; *) continue;; esac
    val="${val%\"}"; val="${val#\"}"; val="${val%\'}"; val="${val#\'}"
    case " $CFG_NUMERIC_KEYS " in *" $key "*)
      case "$val" in
        # A rejected key keeps its built-in default. log() is defined below and
        # load_cfg already runs at source time, so it is not callable here; the
        # key is named but the value is never echoed back.
        ''|*[!0-9]*|0[0-9]*) printf '%s\n' "load_cfg: ignoring non-numeric $key" >&2; continue ;;
      esac ;;
    esac
    printf -v "$key" '%s' "$val"
  done < "$CFG"
}

load_cfg
if [ -n "${CRF_BOUND_CACHE_ROOT:-}" ] && [ ! -e "$CFG" ]; then
  # Stop on an unconfigured controller can only inspect Core's mounted pool.
  CACHE_ROOT="$CRF_BOUND_CACHE_ROOT"
fi
[ "$CI_PROVIDER" = "gitlab" ] || CI_PROVIDER="github"

# Opt-in only: custom images and other lifetime variants keep their old storage.
crf_podman_pool_settings_valid() {
  case "${PODMAN_POOL_STORAGE:-false}" in
    false) return 0 ;; true) ;; *) err "PODMAN_POOL_STORAGE must be true or false"; return 1 ;;
  esac
  [ "$CI_PROVIDER" = github ] && [ "$DIND" = true ] && [ "$EPHEMERAL" = true ] && [ -z "$WORK_TMPFS_SIZE" ] \
    || { err "Pooled Podman requires disk-backed ephemeral GitHub DinD"; return 1; }
  [ "$RUNNER_UID" = 1001 ] && [ "$RUNNER_GID" = 121 ] \
    || { err "Pooled Podman requires the qualified runner UID/GID contract"; return 1; }
  local spec dest target
  for spec in $CACHE_MOUNTS $USER_SHARE_MOUNTS; do
    dest="${spec#*:}"; dest="${dest%%:*}"
    case "$dest" in
      /*) ;; *) err "A pooled Podman mount destination is not absolute"; return 1 ;;
    esac
    case "$dest" in
      /|*/|*//*|*/../*|*/..|*/./*|*/.) err "A pooled Podman mount destination is not canonical"; return 1 ;;
    esac
    for target in /var/lib/containers/storage /home/runner/.local/share/containers/storage; do
      if crf_mount_destinations_overlap "$dest" "$target"; then
        err "A configured mount overlaps pooled Podman storage"; return 1
      fi
    done
  done
}

# Explicit start policy, separate from best-effort completed-cache reclamation.
crf_storage_start_settings_valid() {
  case "${STORAGE_START_GUARD:-false}" in
    false) return 0 ;; true) ;; *) err "STORAGE_START_GUARD must be true or false"; return 1 ;;
  esac
  [ "$CI_PROVIDER" = github ] && [ -z "${WORK_TMPFS_SIZE:-}" ] \
    || { err "Storage start admission requires disk-backed GitHub workspaces"; return 1; }
  [[ "${STORAGE_START_MIN_BYTES:-0}" =~ ^[1-9][0-9]{0,17}$ ]] \
    && [[ "${STORAGE_START_MIN_INODES:-0}" =~ ^[1-9][0-9]{0,17}$ ]] \
    || { err "Storage start admission requires positive byte/inode floors below 10^18"; return 1; }
}

# A fresh observation is not a reservation for future job writes. The existing
# fleet owner serializes these boundaries; pressure never stops existing jobs.
crf_core_docker_storage_admit() {
  local sample="" version observed bytes inodes extra now
  local file="${CRF_DOCKER_CAPACITY_FILE:-}"
  if [ -z "$file" ] || [ ! -f "$file" ] || [ -L "$file" ]; then
    err "storage-start: Core Docker capacity is unavailable"
    return 1
  fi
  # Read to EOF, a NUL, or 128 bytes. Only EOF admits a complete text sample.
  if LC_ALL=C IFS= read -r -d '' -n 128 sample < "$file"; then
    err "storage-start: invalid Core Docker capacity"
    return 1
  fi
  sample=${sample%$'\n'}
  if [[ "$sample" = *$'\n'* ]]; then
    err "storage-start: invalid Core Docker capacity"
    return 1
  fi
  read -r version observed bytes inodes extra <<< "$sample"
  if [ "$version" != v1 ] || [ -n "$extra" ] \
    || [[ ! "$observed" =~ ^[1-9][0-9]{0,11}$ || ! "$bytes" =~ ^[0-9]{1,18}$ ]] \
    || { [ "$inodes" != unlimited ] && [[ ! "$inodes" =~ ^[0-9]{1,18}$ ]]; }; then
    err "storage-start: invalid Core Docker capacity"
    return 1
  fi
  now="$(date +%s)" || return 1
  if (( now < 10#$observed || now - 10#$observed > 20 )); then
    err "storage-start: Core Docker capacity expired"
    return 1
  fi
  if (( 10#$bytes < STORAGE_START_MIN_BYTES )) \
    || { [ "$inodes" != unlimited ] && (( 10#$inodes < STORAGE_START_MIN_INODES )); }; then
    err "storage-start: Docker capacity below configured floor; preserving existing capacity"
    return 1
  fi
}

crf_storage_start_admit() {
  crf_storage_start_settings_valid || return 1
  [ "${STORAGE_START_GUARD:-false}" = true ] || return 0
  local workspace docker_root path metric sample value total extra header floor slot="${1:-}" old duplicate
  local -a rows=() targets=() seen=()
  workspace="$(crf_safe_cache_root)" && [ -d "$workspace" ] \
    && [ "$(realpath -e -- "$workspace")" = "$workspace" ] \
    || { err "storage-start: workspace backing path is unknown"; return 1; }
  targets=( "$workspace" "$workspace/work" )
  if [ "${CRF_HOST_VIEW:-native}" != docker ]; then
    docker_root="$(LC_ALL=C timeout --kill-after=1 5 docker info --format '{{.DockerRootDir}}' 2>/dev/null)" \
      || { err "storage-start: Docker root is unavailable"; return 1; }
    [[ "$docker_root" = /* && "$docker_root" != / && "$docker_root" != *$'\n'* && "$docker_root" != *$'\r'* ]] \
      && [ -d "$docker_root" ] \
      || { err "storage-start: Docker root is unknown"; return 1; }
    targets=( "$docker_root" "${targets[@]}" )
  fi
  [ "$DIND" != true ] || targets+=( "$workspace/docker" "$workspace/dind-logs" )
  if [ -n "$slot" ]; then
    case "$slot" in .*|*[!A-Za-z0-9._-]*) err "storage-start: invalid slot name"; return 1 ;; esac
    targets+=( "$workspace/work/$slot" )
    [ "$DIND" != true ] || targets+=( "$workspace/docker/$slot" "$workspace/dind-logs/$slot" )
    if [ "${PODMAN_POOL_STORAGE:-false}" = true ]; then
      targets+=( "$workspace/work/$slot/workspace" "$workspace/work/$slot/podman-root" "$workspace/work/$slot/podman-runner" )
    fi
  fi
  for path in "${targets[@]}"; do
    # A new path inherits its nearest existing ancestor, not necessarily CACHE_ROOT:
    # work, an existing slot, or a graphroot can be a quota-limited child dataset.
    while [ ! -e "$path" ]; do
      [ ! -L "$path" ] && [ "$path" != / ] \
        || { err "storage-start: backing path is unknown"; return 1; }
      path="${path%/*}"; [ -n "$path" ] || path=/
    done
    [ "$(LC_ALL=C timeout --kill-after=1 5 realpath -e -- "$path" 2>/dev/null)" = "$path" ] \
      || { err "storage-start: backing path is not canonical"; return 1; }
    duplicate=false
    for old in "${seen[@]}"; do [ "$old" != "$path" ] || duplicate=true; done
    [ "$duplicate" != true ] || continue
    seen+=( "$path" )
    for metric in bytes inodes; do
      if [ "$metric" = bytes ]; then
        sample="$(LC_ALL=C timeout --kill-after=1 5 df --block-size=1 --output=avail -- "$path" 2>/dev/null)" \
          || { err "storage-start: free bytes unavailable"; return 1; }
        header=Avail; floor="$STORAGE_START_MIN_BYTES"
      else
        sample="$(LC_ALL=C timeout --kill-after=1 5 df --block-size=1 --output=itotal,iavail -- "$path" 2>/dev/null)" \
          || { err "storage-start: free inodes unavailable"; return 1; }
        header=InodesIFree; floor="$STORAGE_START_MIN_INODES"
      fi
      mapfile -t rows <<< "$sample"
      [ "${#rows[@]}" -eq 2 ] && [ "${rows[0]//[[:space:]]/}" = "$header" ] \
        || { err "storage-start: malformed filesystem observation"; return 1; }
      total=0
      if [ "$metric" = bytes ]; then
        read -r value extra <<< "${rows[1]}"
      else
        read -r total value extra <<< "${rows[1]}"
        [[ "$total" =~ ^[0-9]{1,18}$ ]] || { err "storage-start: unknown filesystem headroom"; return 1; }
      fi
      [[ "$value" =~ ^[0-9]{1,18}$ ]] && [ -z "$extra" ] \
        || { err "storage-start: unknown filesystem headroom"; return 1; }
      # A filesystem without a fixed inode table (for example btrfs) reports
      # zero total and free inodes. It has no inode limit; its byte floor applies.
      [ "$metric" != inodes ] || [ "$((10#$total))" -ne 0 ] || [ "$((10#$value))" -ne 0 ] || continue
      [ "$((10#$value))" -ge "$floor" ] \
        || { err "storage-start: $metric below configured floor; preserving existing capacity"; return 1; }
    done
  done
  if [ "${CRF_HOST_VIEW:-native}" = docker ]; then
    crf_core_docker_storage_admit
  fi
}

# A removed allocator's saved state is not proof of unused host capacity.
# Migration belongs to deployment; runner starts never delete or reinterpret it.
runner_starts_allowed() {
  controller_admission_open || return 1
  controller_cache_binding_matches || return 1
  crf_storage_start_settings_valid || return 1
  crf_podman_pool_settings_valid || return 1
  if pnpm_recovery_pending; then
    err "Shared pnpm recovery is pending; new runner starts are fenced."
    return 1
  fi
  local name
  for name in host-capacity.json shared-capacity.owner shared-capacity.enabled shared-capacity.closed; do
    if [ -e "$CFGDIR/$name" ] || [ -L "$CFGDIR/$name" ]; then
      err "Shared host allocation was removed; migrate its saved configuration before starting runners."
      return 1
    fi
  done
  [ "$QUEUED_POOLS" = false ] && [ "$ELASTIC_POOLS" = false ] || {
    err "Shared queued and elastic allocation modes were removed; update the saved runner settings."
    return 1
  }
}

controller_admission_open() {
  if [ -n "${CRF_CONTROL_DIR:-}" ] && { [ -e "$CRF_CONTROL_DIR/request" ] || [ -L "$CRF_CONTROL_DIR/request" ]; }; then
    err "A controller Stop request is active; new runner starts are paused."
    return 1
  fi
  if legacy_drain_pending; then
    err "Graceful Stop is pending. Retry Stop to finish the drain."
    return 1
  fi
}

controller_cache_binding_matches() {
  if [ -n "${CRF_BOUND_CACHE_ROOT:-}" ] && [ "$CACHE_ROOT" != "$CRF_BOUND_CACHE_ROOT" ]; then
    err "Restore the Core cache binding before starting or draining this farm."
    return 1
  fi
}

controller_verify_runner_storage() {
  [ -n "${CRF_BOUND_CACHE_ROOT:-}" ] || return 0
  local names="$1" slot snapshot id
  for slot in $names; do
    snapshot="$(managed_runner_snapshot "$slot")" || return 1
    id="${snapshot%%|*}"
    controller_verify_cache_owner "$id" "$slot" || return 1
  done
}

controller_verify_cache_owner() {
  [ -n "${CRF_BOUND_CACHE_ROOT:-}" ] || return 0
  local owner parent="${CRF_CONTAINER_PARENT_LABEL:-}"
  [ -n "$parent" ] || return 1
  owner="$(timeout 10 docker inspect -f '{{index .Config.Labels "net.unraid.plugin.workload.parent"}}|{{index .Config.Labels "net.unraid.ci-runner-farm.cache-root"}}' "$1")" || return 1
  if [ "$owner" != "${parent#*=}|$CRF_BOUND_CACHE_ROOT" ]; then
    err "Cannot verify $2 against the current Core cache binding. Restore the previous binding or retire the earlier farm."
    return 1
  fi
}

start_owned_container() {
  runner_starts_allowed || return 1
  crf_storage_start_admit "$1" || return 1
  controller_runner_bridge_ready || return 1
  controller_admission_open || return 1
  docker start "$2"
}

run_owned_github_container() {
  runner_starts_allowed || return 1
  crf_storage_start_admit "${NAME_PREFIX}-$1" || return 1
  controller_runner_bridge_ready || return 1
  clear_dangling_endpoint "${NAME_PREFIX}-$1" || return 1
  controller_admission_open || return 1
  docker run "${ARGS[@]}"
}

validate_runner_mode() {
  runner_starts_allowed || return 1
  pool_config_validate "$RUNNER_MODE" "$RUNNER_POOLS" "$GH_SCOPE" "$CI_PROVIDER" || return 1
  if pool_mode_enabled; then
    [ "$IMAGE_AUTOUPDATE" != true ] || { pool_error "Runner pools require explicit image updates per pool; disable global image auto-update."; return 1; }
  fi
}
read_secret_file() {
  [ -f "$1" ] && cat "$1" 2>/dev/null || true
}
reload_secret_files() {
  # A successful GitLab verification is reusable only within one immutable
  # locked snapshot. Any explicit reload invalidates that process-local cache.
  GITLAB_TOKEN_PROBE_VALIDATED_TARGET=""
  github_app_select
  GITLAB_RUNNER_TOKEN="$(read_secret_file "$GITLAB_RUNNER_TOKEN_FILE")"
  GITLAB_API_TOKEN="$(read_secret_file "$GITLAB_API_TOKEN_FILE")"
  REGISTRY_TOKEN="$(read_secret_file "$REGISTRY_TOKEN_FILE")"
  # Treat the CA fingerprint as part of the same runtime snapshot. confgen must
  # never combine locked token/config values with a second, live read of a CA
  # file that may have been atomically replaced after fleet.lock was acquired.
  GITLAB_CA_PRESENT=false
  GITLAB_CA_CONTENT=""
  GITLAB_CA_FINGERPRINT="_"
  if [ -f "$GITLAB_CA_FILE" ]; then
    GITLAB_CA_CONTENT="$(cat "$GITLAB_CA_FILE" 2>/dev/null)" \
      || { GITLAB_CA_FINGERPRINT="!"; return 1; }
    GITLAB_CA_PRESENT=true
    GITLAB_CA_FINGERPRINT="$(printf '%s' "$GITLAB_CA_CONTENT" | sha256sum 2>/dev/null | cut -c1-12)"
    [ -n "$GITLAB_CA_FINGERPRINT" ] || { GITLAB_CA_FINGERPRINT="!"; return 1; }
  fi
  return 0
}
reload_secret_files

# Re-read the complete mutable runtime snapshot only after fleet.lock is held.
# Every CLI process loads cfg/secrets before dispatch, so a process queued behind
# a credential-clear action could otherwise resume with an old in-memory token
# and recreate the derived per-slot config that was just scrubbed. Normalize the
# provider on every reload too: long-running daemons re-read the web-written cfg
# repeatedly, not only through the one-time startup normalization above.
reload_locked_snapshot() {
  load_cfg
  [ "$CI_PROVIDER" = "gitlab" ] || CI_PROVIDER="github"
  reload_secret_files || { err "could not take a consistent credential/CA snapshot"; return 1; }
  if command -v pool_base_refresh >/dev/null 2>&1; then pool_base_refresh; fi
}
# PID files live on tmpfs (RUNDIR), not flash: they're pure per-boot runtime state,
# so this both spares the USB stick and means a stale PID can't survive a reboot to
# later match an unrelated reused PID that autoscale_stop would then kill.
AUTOSCALE_PID="${RUNDIR}/autoscale.pid"
IMAGEUPDATE_PID="${RUNDIR}/imageupdate.pid"
LIFECYCLE_PID="${RUNDIR}/lifecycle.pid"
BOOT_AUTOSTART_PID="${RUNDIR}/boot-autostart.pid"
RECONCILE_PID="${RUNDIR}/reconcile.pid"
HISTORY_PID="${RUNDIR}/history.pid"
IMAGEUPDATE_PENDING="${RUNDIR}/imageupdate.pending"
SECURITY_CACHE="${RUNDIR}/security-warn.cache"   # cached public-repo warning (TTL below), so the
SECURITY_TTL="300"                               # UI's 5s status poll never hammers the GitHub API

log()  { echo "[ci-runner-farm] $*"; }
err()  { echo "[ci-runner-farm] ERROR: $*" >&2; }
host() { hostname -s; }

# CRF_HOST_VIEW selects how the engine learns host facts:
#   host    (default) reads them directly: /dev/kvm, and runner CPU time from
#           the host cgroup tree. The host package runs this way.
#   docker  learns them only through the Docker socket. The containerized controller
#           (controller/entrypoint.sh) sets it: Core's broker grant gives that
#           container no /dev/kvm and a private cgroup namespace. /dev/kvm is
#           probed in a short-lived container (github_kvm_gid), and runner CPU
#           time comes from the Docker Engine API stats endpoint
#           (crf_cpu_usage_now).
# Any other value is treated as host.
crf_host_view_docker() { [ "${CRF_HOST_VIEW:-host}" = docker ]; }

# The Unix socket path the docker CLI uses: DOCKER_HOST when it names a unix://
# socket, else Docker's default. Fails for a TCP or SSH DOCKER_HOST.
crf_docker_socket() {
  local docker_host="${DOCKER_HOST:-unix:///var/run/docker.sock}"
  case "$docker_host" in
    unix:///?*) printf '%s\n' "${docker_host#unix://}" ;;
    *) return 1 ;;
  esac
}

# Resolve the IPv4 address used by this Unraid host for its default route. The
# runner receives it under a fixed /etc/hosts alias, so colocated services can
# be reached without putting one farm's machine address into repository config.
# Strict isolation still blocks the resulting host/LAN route in the firewall.
runner_host_service_ipv4() {
  local route ip
  if [ "${CRF_SOURCE_ONLY:-0}" = 1 ]; then
    printf '192.0.2.10\n'
    return 0
  fi
  route="$(ip -4 route get 1.1.1.1 2>/dev/null | head -n 1)" || return 1
  ip="$(printf '%s\n' "$route" | awk '{ for (i = 1; i <= NF; i++) if ($i == "src" && (i + 1) <= NF) { print $(i + 1); exit } }')"
  case "$ip" in
    ''|*[!0-9.]*) return 1 ;;
  esac
  printf '%s\n' "$ip"
}

# Provider implementations live in adapters. CI_PROVIDER is normalized to the
# two allowlisted names above, so dynamic dispatch cannot resolve an arbitrary
# function. The files contain definitions only and are safe in source-only tests.
PROVIDER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/providers"
for provider_file in "$PROVIDER_DIR/github.sh" "$PROVIDER_DIR/gitlab.sh"; do
  [ -r "$provider_file" ] || { err "provider adapter missing: $provider_file"; exit 1; }
  # shellcheck source=/dev/null
  . "$provider_file" || { err "could not load provider adapter: $provider_file"; exit 1; }
done
unset provider_file

provider_call() { "${CI_PROVIDER}_$1" "${@:2}"; }

# Provider helpers. Existing containers predate provider labels, so an absent
# label always means GitHub; this keeps upgrades and mixed-fleet reconciliation
# safe while new GitLab managers are introduced one idle slot at a time.
container_provider() {
  local p
  p="$(docker inspect -f '{{ index .Config.Labels "net.unraid.ci-runner-farm.provider" }}' "$1" 2>/dev/null)"
  [ "$p" = "gitlab" ] && echo gitlab || echo github
}

# Resolve one container name to a single immutable Docker ID and validate the
# complete ownership contract from that same inspect result. Destructive UI
# actions must never infer ownership from a ci-runner-N-shaped name: a foreign
# container can legitimately collide with that predictable namespace.
#
# Contract "runner" accepts current fully-labelled GitHub/GitLab slots. The
# managed+index-only GitHub form is the narrow upgrade path for containers made
# by releases that predate provider/role labels; the plugin-owned managed label
# is still mandatory, so an ordinary unlabeled collision is never treated as
# GitHub. Contract "github-validate" is strict because validation containers are
# created by this version and have no legacy form.
owned_container_snapshot() {
  local name="$1" expected_index="$2" contract="$3"
  local raw id managed provider role index confgen actual
  case "$name" in ''|*[!A-Za-z0-9_.-]*) err "unsafe container name: $name"; return 1 ;; esac
  raw="$(docker inspect -f '{{.Id}}|{{ index .Config.Labels "net.unraid.ci-runner-farm.managed" }}|{{ index .Config.Labels "net.unraid.ci-runner-farm.provider" }}|{{ index .Config.Labels "net.unraid.ci-runner-farm.role" }}|{{ index .Config.Labels "net.unraid.ci-runner-farm.index" }}|{{ index .Config.Labels "net.unraid.ci-runner-farm.confgen" }}|{{.Name}}' "$name" 2>/dev/null)" \
    || { err "container not found: $name"; return 1; }
  IFS='|' read -r id managed provider role index confgen actual <<< "$raw"
  [ "$managed" = "<no value>" ] && managed=""
  [ "$provider" = "<no value>" ] && provider=""
  [ "$role" = "<no value>" ] && role=""
  [ "$index" = "<no value>" ] && index=""
  [ "$confgen" = "<no value>" ] && confgen=""
  printf '%s' "$id" | grep -qE '^[0-9a-f]{64}$' \
    || { err "refusing $name: Docker returned an invalid immutable container ID"; return 1; }
  [ "$actual" = "/$name" ] \
    || { err "refusing $name: inspected container name does not match"; return 1; }
  [ "$managed" = true ] \
    || { err "refusing unowned container name collision: $name"; return 1; }
  [ "$index" = "$expected_index" ] \
    || { err "refusing $name: managed slot index label does not match its name"; return 1; }
  case "$confgen" in *[!A-Za-z0-9._-]*) err "refusing $name: invalid config-generation label"; return 1 ;; esac

  case "$contract:$provider:$role" in
    runner:github:runner|runner:gitlab:manager|github-validate:github:validate) ;;
    # Upgrade compatibility for the existing GitHub adapter, which historically
    # stamped managed+index but had no provider/role labels.
    runner::) provider=github; role=runner ;;
    *) err "refusing $name: provider/role ownership labels do not match a $contract container"; return 1 ;;
  esac
  controller_verify_cache_owner "$id" "$name" || return 1
  printf '%s|%s|%s|%s|%s\n' "$id" "$provider" "$role" "$index" "$confgen"
}

managed_runner_snapshot() {
  local name="$1" index
  echo "$name" | grep -qE '^ci-runner-([0-9]+|[a-z][a-z0-9-]{0,23}-[0-9]+)$' \
    || { err "unsafe runner slot name: $name"; return 1; }
  index="${name##*-}"
  owned_container_snapshot "$name" "$index" runner
}

provider_token_ready() { provider_call token_ready; }
provider_token_name()  { provider_call token_name; }
builtin_image()        { provider_call builtin_image; }
provider_validate_settings() { provider_call validate_settings; }
provider_public_problem() { provider_call public_repo_problem; }
provider_registry_credentials() { provider_call registry_credentials; }
provider_strict_endpoint() { provider_call strict_endpoint; }
provider_imageupdate_pull() { provider_call imageupdate_pull; }
provider_remote_image_host_pull_required() { provider_call remote_image_host_pull_required; }
provider_prepare_remote_image() { provider_call prepare_remote_image "$@"; }
provider_remote_image_update_allowed() { provider_call remote_image_update_allowed; }
provider_build_poison_scan() { provider_call build_poison_scan; }

container_docker_stopping_timeout() {
  local provider
  provider="$(container_provider "$1")"
  "${provider}_docker_stopping_timeout" "$1"
}
container_docker_stopping() {
  local provider
  provider="$(container_provider "$1")"
  "${provider}_docker_stopping" "$1"
}

managed_names() {
  # Validation containers intentionally carry the managed ownership label too,
  # but they are not fleet slots and their random suffix is not a runner index.
  # Keep every lifecycle loop scoped to canonical numeric slot names.
  local listed
  listed="$(docker ps -a --filter "label=${MANAGED_LABEL}" --format '{{.Names}}')" \
    || { err "could not enumerate managed runner containers"; return 1; }
  printf '%s\n' "$listed" \
    | awk '($0 ~ /^ci-runner-[0-9]+$/ || $0 ~ /^ci-runner-[a-z][a-z0-9-]{0,23}-[0-9]+$/) {print}' \
    | sort -V
}

runner_pool() {
  local value
  if ! pool_mode_enabled; then printf 'default\n'; return 0; fi
  value="$(docker inspect -f '{{ index .Config.Labels "net.unraid.ci-runner-farm.pool" }}' "$1" 2>/dev/null)" || return 1
  [ "$value" = '<no value>' ] && value=""
  printf '%s\n' "${value:-default}"
}

# Ask the growth gate before starting existing slot $1 (index $2) again. Every
# path that restarts or recreates a slot that is not running calls this, so a
# slot withheld above the autoscale floor stays exited until the host has
# headroom. Passes when the gate is off or the slot is a refill.
growth_gate_admit_slot() {
  local pool
  growth_gate_enabled || return 0
  pool="$(runner_pool "$1")" || { err "growth backpressure: could not read the pool of $1"; return 1; }
  growth_gate_admit "$pool" "$2" "$1"
}

BASE_NAME_PREFIX="$NAME_PREFIX"
BASE_RUNNER_LABELS="$RUNNER_LABELS"
BASE_RUNNER_CPUS="$RUNNER_CPUS"
BASE_RUNNER_MEMORY="$RUNNER_MEMORY"
BASE_IMAGE_SOURCE="$IMAGE_SOURCE"
BASE_IMAGE="$IMAGE"
BASE_GITLAB_RUNNER_TOKEN="$GITLAB_RUNNER_TOKEN"

pool_base_refresh() {
  BASE_NAME_PREFIX="ci-runner"
  BASE_RUNNER_LABELS="$RUNNER_LABELS"
  BASE_RUNNER_CPUS="$RUNNER_CPUS"
  BASE_RUNNER_MEMORY="$RUNNER_MEMORY"
  BASE_IMAGE_SOURCE="$IMAGE_SOURCE"
  BASE_IMAGE="$IMAGE"
  BASE_GITLAB_RUNNER_TOKEN="$GITLAB_RUNNER_TOKEN"
  pool_records_prime
}

pool_activate() {
  local pool="${1:-default}" image cpus memory
  CRF_POOL_ID="$pool"
  NAME_PREFIX="$BASE_NAME_PREFIX"
  RUNNER_LABELS="$BASE_RUNNER_LABELS"
  RUNNER_CPUS="$BASE_RUNNER_CPUS"
  RUNNER_MEMORY="$BASE_RUNNER_MEMORY"
  IMAGE_SOURCE="$BASE_IMAGE_SOURCE"
  IMAGE="$BASE_IMAGE"
  GITLAB_RUNNER_TOKEN="$BASE_GITLAB_RUNNER_TOKEN"
  [ "$pool" = default ] && return 0
  pool_mode_enabled || return 1
  RUNNER_LABELS="$(pool_effective_labels "$pool")" || return 1
  cpus="$(pool_cpus "$pool")" || return 1
  memory="$(pool_memory "$pool")" || return 1
  image="$(pool_image "$pool")" || return 1
  [ "$cpus" = inherit ] || RUNNER_CPUS="$cpus"
  [ "$memory" = inherit ] || RUNNER_MEMORY="$memory"
  if [ "$image" = builtin ]; then
    IMAGE_SOURCE=builtin
    IMAGE=""
  else
    IMAGE_SOURCE=remote
    IMAGE="$image"
  fi
  NAME_PREFIX="${BASE_NAME_PREFIX}-${pool}"
  if [ "$CI_PROVIDER" = gitlab ]; then
    local token_file="${CFGDIR}/gitlab-runner-token.${pool}"
    [ -f "$token_file" ] || { err "GitLab pool $pool has no pool-specific runner token"; return 1; }
    GITLAB_RUNNER_TOKEN="$(read_secret_file "$token_file")"
    gitlab_token_ready \
      || { err "GitLab pool $pool has an invalid runner token"; return 1; }
  fi
}

expected_runner_confgen() {
  local pool
  pool="$(runner_pool "$1")" || return 1
  ( pool_activate "$pool" && crf_confgen )
}

# Returns 0 iff runner $1 belongs to a pool that is no longer in the saved pool
# layout. Such a runner can never be recreated, because its pool has no
# settings, so it is retired instead (retire_runner). Any lookup failure,
# including an invalid layout, returns 1: it is an error, not a retirement.
runner_pool_retired() {
  local pool records pools
  pool_mode_enabled || return 1
  pool="$(runner_pool "$1")" || return 1
  [ "$pool" != default ] || return 1
  records="$(pool_records 2>/dev/null)" || return 1
  pools="$(cut -d'|' -f2 <<< "$records")"
  ! grep -Fxq -- "$pool" <<< "$pools"
}

# Keep withdrawing a slot once its retirement began, even if the ceiling
# is raised again. After the exact old container exits, a new slot can take
# its place using the current profile. Never route the old registration back.
controller_slot_needs_retirement() {
  local slot="$1" id="$2" provider="$3" index="$4" pool maximum record intent
  [ -n "${CRF_BOUND_CACHE_ROOT:-}" ] && [ "$provider" = github ] || return 1
  record="$CRF_BOUND_CACHE_ROOT/.controller/drain/$id"
  if [ -f "$record" ] && [ ! -L "$record" ]; then
    IFS='|' read -r _ _ _ _ _ intent < "$record" || return 1
    [ "$intent" = scale-down ] && return 0
  fi
  [ "$GH_SCOPE" = org ] && [ "$AUTOSCALE" = true ] && [[ "$index" =~ ^[1-9][0-9]?$ ]] || return 1
  maximum="$AUTOSCALE_MAX"
  if pool_mode_enabled; then
    pool="$(runner_pool "$slot")" || return 1
    maximum="$(pool_max "$pool")" || return 1
  fi
  [[ "$maximum" =~ ^[1-9][0-9]?$ ]] && [ "$index" -gt "$maximum" ]
}

# Per-container log-once markers for conditions that every tick re-checks.
# A marker is keyed by the container's immutable ID, so a new container that
# reuses a slot name is reported again.
RECONCILE_NOTICES="$RUNDIR/reconcile-notices"
reconcile_notice_file() { printf '%s/%s.%s\n' "$RECONCILE_NOTICES" "${1//[^A-Za-z0-9_.-]/_}" "$2"; }
# reconcile_notice <id> <kind> <log|err> <message>: log once until cleared.
reconcile_notice() {
  local file
  file="$(reconcile_notice_file "$1" "$2")"
  [ -e "$file" ] && return 0
  "$3" "$4"
  ( umask 077; mkdir -p "$RECONCILE_NOTICES" && : > "$file" ) 2>/dev/null || true
}
reconcile_notice_clear() { rm -f "$(reconcile_notice_file "$1" "$2")" 2>/dev/null || true; }
# Drop the markers of containers that no longer exist. $@ are the current IDs.
reconcile_notice_prune() {
  local file id keep
  [ -d "$RECONCILE_NOTICES" ] || return 0
  for file in "$RECONCILE_NOTICES"/*; do
    [ -e "$file" ] || continue
    keep=false
    for id in "$@"; do
      case "${file##*/}" in "${id//[^A-Za-z0-9_.-]/_}".*) keep=true; break ;; esac
    done
    [ "$keep" = true ] || rm -f "$file" 2>/dev/null || true
  done
}

# Retire runner $1 (immutable ID $2, provider $3) of a removed pool. A stopped
# runner, or a running one that is idle or in an error state, is removed. A
# busy or starting runner is left to finish and is removed on a later check.
# A stopped GitLab manager whose executor still runs a job counts as busy.
# Returns 1 only when a removal failed. Every outcome is logged once.
retire_runner() {
  local c="$1" id="$2" provider="$3" pool running state
  pool="$(runner_pool "$c" 2>/dev/null)" || pool=""
  # Remove under the runner's own slot prefix, as pool_activate would set it.
  # The provider cleanup only accepts names under the active prefix, and the
  # caller may have activated a different pool earlier in the same pass.
  local NAME_PREFIX="$BASE_NAME_PREFIX" CRF_POOL_ID="${pool:-default}"
  [ -z "$pool" ] || NAME_PREFIX="${BASE_NAME_PREFIX}-${pool}"
  running="$(docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null)" || {
    reconcile_notice "$id" retire-inspect err "retire: could not inspect $c of removed pool ${pool:-unknown}; will retry"
    return 1
  }
  reconcile_notice_clear "$id" retire-inspect
  state=idle
  if [ "$running" = true ] || [ "$provider" = gitlab ]; then state="$(runner_state "$c")"; fi
  if [ "$running" = true ]; then
    case "$state" in idle|error) state=idle ;; esac
  else
    case "$state" in busy) ;; *) state=idle ;; esac
  fi
  if [ "$state" != idle ]; then
    reconcile_notice "$id" retire-wait log "retire: $c belongs to removed pool ${pool:-unknown}; it will be removed after its current job"
    return 0
  fi
  reconcile_notice "$id" retire-remove log "retire: removing $c; its pool ${pool:-unknown} is no longer configured"
  if ! remove_runner "$c" true "$id" "$provider"; then
    reconcile_notice "$id" retire-failed err "retire: could not remove $c of removed pool ${pool:-unknown}; will retry"
    return 1
  fi
}

# The image a runner SHOULD be on, resolved to a local image ID through that
# runner's OWN pool — named-pool mode can give each pool a different image, so a
# single global effective_image() would report false drift for every pool but one.
expected_runner_image_id() {
  local pool
  pool="$(runner_pool "$1")" || return 1
  ( pool_activate "$pool" && image_id "$(effective_image)" )
}

# Returns 0 iff some managed runner is running an image other than the one its
# pool's configuration now resolves to.
#
# imageupdate_pull can only answer "did MY pull move this ref", and that signal
# is lost for good the moment anything else pulls first — an operator priming
# the image by hand, the shared mirror, a separate farm action. The ref string
# is unchanged in that case, so the confgen fingerprint (which hashes $IMAGE as
# text) does not catch it either, and the fleet stays on the superseded image
# indefinitely. What the runners are ACTUALLY running is true regardless of who
# pulled, so compare that instead.
#
# Fail closed: a runner whose expected or running image cannot be resolved is
# skipped rather than counted as drifted, so one inspect blip cannot trigger a
# fleet-wide roll.
runner_image_drift() {
  local names c want have
  names="$(managed_names)" || return 1
  for c in $names; do
    [ -n "$c" ] || continue
    want="$(expected_runner_image_id "$c")" || continue
    [ -n "$want" ] || continue
    have="$(docker inspect -f '{{.Image}}' "$c" 2>/dev/null)" || continue
    [ -n "$have" ] || continue
    [ "$have" = "$want" ] || return 0
  done
  return 1
}

pool_tokens_ready() {
  local rec pool
  if ! pool_mode_enabled || [ "$CI_PROVIDER" != gitlab ]; then
    provider_token_ready
    return
  fi
  while IFS= read -r rec; do
    pool="$(printf '%s' "$rec" | cut -d'|' -f2)"
    ( pool_activate "$pool" && gitlab_token_ready ) || return 1
  done < <(pool_records)
}

owned_managed_names() {
  local names c
  names="$(managed_names)" || return 1
  for c in $names; do
    managed_runner_snapshot "$c" >/dev/null || return 1
  done
  printf '%s\n' "$names"
}

current_count() {
  local names
  names="$(owned_managed_names)" || return 1
  printf '%s\n' "$names" | awk 'NF { n++ } END { print n+0 }'
}

runner_state() {
  local c="$1" provider
  provider="$(container_provider "$c")"
  "${provider}_runner_state" "$c"
}
runner_busy() { [ "$(runner_state "$1")" = busy ]; }
busy_count() {
  local b=0 c names
  names="$(managed_names)" || return 1
  for c in $names; do [ -n "$c" ] && runner_busy "$c" && b=$((b+1)); done
  echo "$b"
}

# ── Config generation ────────────────────────────────────────────────────────
# A short fingerprint of every config value that build_args BAKES INTO a runner
# container at creation (image, resources, mounts, DinD/mirror, network, registration
# identity) — i.e. the settings that only take effect on recreate, NOT the live keys the
# daemons re-read each tick (autoscale thresholds, image-autoupdate cadence). Stamped as
# a label on every runner so the reconciler can tell which runners predate a config
# change and migrate them onto the new config as they go idle. IMPORTANT: whenever you
# add a setting that build_args bakes into the container, add it here too.
crf_confgen() {
  provider_call confgen
}
# The config fingerprint a managed runner was created with ('' for runners created before
# this feature existed — they read as stale and migrate on the next reconcile).
runner_confgen() { docker inspect -f '{{ index .Config.Labels "net.unraid.ci-runner-farm.confgen" }}' "$1" 2>/dev/null; }
# How many running or stopped managed runners predate the current baked config.
# A fail-closed unregister deliberately leaves a stopped manager; it must remain
# visible to the drain instead of letting reconciliation advance through the fleet.
count_stale_runners() {
  local cur c names snapshot id provider role index gen n=0
  names="$(managed_names)" || return 1
  for c in $names; do
    [ -n "$c" ] || continue
    snapshot="$(managed_runner_snapshot "$c")" || return 1
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    cur="$(expected_runner_confgen "$c")" || { n=$((n+1)); continue; }
    [ "$gen" = "$cur" ] || n=$((n+1))
  done
  echo "$n"
}

# Effective autoscale floor: AUTOSCALE_MIN, clamped to AUTOSCALE_MAX so a floor
# misconfigured above the ceiling can never bypass the resource cap.
autoscale_floor() { local f="$AUTOSCALE_MIN"; [ "$f" -gt "$AUTOSCALE_MAX" ] && f="$AUTOSCALE_MAX"; echo "$f"; }

# remove up to $1 IDLE runners (highest index first), never below the effective
# floor (MIN clamped to MAX), never busy ones
scale_down_idle() {
  local want="$1" removed=0 c floor provider failed=0 names snapshot id role index gen count
  local withdraw_repo=false
  local -a candidates=() reserved=()
  github_multi_repo_autoscale && withdraw_repo=true
  floor="$(autoscale_floor)"
  names="$(managed_names)" || return 1
  # Keep reservations during ordinary shrink. When enforcing a lower ceiling,
  # try reserved idle slots only after exhausting the surplus.
  for c in $(printf '%s\n' "$names" | sort -rV); do
    if [ "${repo_plan:-false}" != true ]; then
      candidates+=("$c")
    else
      case "${repo_idle[$c]:-}" in
        surplus) candidates+=("$c") ;;
        reserved) [ "${2:-}" != ceiling ] || reserved+=("$c") ;;
      esac
    fi
  done
  for c in "${candidates[@]}" "${reserved[@]}"; do
    [ "$removed" -ge "$want" ] && break
    count="$(current_count)" || return 1
    [ "$count" -le "$floor" ] && break
    snapshot="$(managed_runner_snapshot "$c")" || return 1
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    controller_slot_needs_retirement "$c" "$id" "$provider" "$index" && continue
    if "${provider}_scale_down_eligible" "$c"; then
      log "autoscale: removing idle $c"
      if remove_runner "$c" true "$id" "$provider"; then
        removed=$((removed+1))
      elif [ "$?" = 75 ] && [ "$withdraw_repo" = true ]; then
        log "autoscale: withdrawal deferred for $c; trying another idle slot"
        continue
      else
        err "autoscale: failed to remove idle $c; preserving later slots"
        failed=1
        break
      fi
    fi
  done
  return "$failed"
}

# Remove managed runners that can no longer service jobs, so the grow step below
# refills the floor with a freshly registered one. Two failure modes qualify:
#
#   1. exited/dead — crash, OOM, inner-dockerd failure, or a host/Docker restart
#      not yet reconciled. With --restart=no the plugin owns recovery.
#   2. running + Docker health=unhealthy — the runner's GitHub registration was
#      removed out from under it, so its listener loops forever on "Registration
#      was not found / Retrying until reconnected". It never exits, so mode (1)
#      misses it. The runner image's HEALTHCHECK flags exactly this state.
#
# Either way the zombie lingers and — because its last log line isn't "Running
# job" — counts as phantom *idle* capacity in busy_count/idle, suppressing growth
# so the live fleet silently shrinks to zero usable runners while current_count
# still looks full (jobs then queue forever behind zombies). Never reaped: a
# container still starting (state != running, or health=starting within the
# HEALTHCHECK start-period) or one on an image without a healthcheck (health
# empty => treated as fine, so this is a safe no-op until the new image ships).
# Caches/DinD roots persist as bind mounts across the recycle.
reap_dead_runners() {
  runner_starts_allowed || return 0
  local c st health provider sock side phase job_container failf failcount github_liveness_ready=true
  local names sidecars snapshot id role index gen failed=0
  names="$(managed_names)" || return 1
  if [ "$CI_PROVIDER" = github ] && [ -n "$names" ]; then
    github_runner_liveness_refresh \
      || { log "autoscale: GitHub runner liveness is unavailable; retaining running runners"; github_liveness_ready=false; }
  fi
  for c in $names; do
    [ -n "$c" ] || continue
    snapshot="$(managed_runner_snapshot "$c")" || { failed=1; continue; }
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    controller_slot_needs_retirement "$c" "$id" "$provider" "$index" && continue
    if [ "$provider" = github ] && [ "$GH_SCOPE" = repo ] && [ -f "$RUNDIR/github-withdraw.$id" ]; then
      withdraw_repo=recover remove_runner "$c" false "$id" github \
        || log "autoscale: retaining $c after incomplete withdrawal"
      continue
    fi
    st="$(docker inspect -f '{{.State.Status}}' "$id" 2>/dev/null)" \
      || { err "autoscale: could not inspect state for owned runner $c"; failed=1; continue; }
    health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$id" 2>/dev/null)" \
      || { err "autoscale: could not inspect health for owned runner $c"; failed=1; continue; }
    if [ "$provider" = "gitlab" ]; then
      # A positively identified executor job always wins over manager/sidecar
      # health. Never destroy a job because its control plane or daemon probe is
      # transiently unavailable.
      if ! job_container="$(gitlab_job_container "$c")"; then
        log "autoscale: retaining $c because its GitLab executor state could not be enumerated"
        failed=1
        continue
      fi
      [ -n "$job_container" ] && { log "autoscale: retaining $c while GitLab job $job_container is active"; continue; }
      if [ "$st" = "running" ]; then
        phase="$(gitlab_runner_state "$c")"
        [ "$phase" = busy ] && { log "autoscale: retaining positively busy GitLab manager $c"; continue; }
      fi
    fi
    if [ "$provider" = "gitlab" ] && [ "$st" = "running" ]; then
      sock="$(gitlab_socket_path "$c")"
      if [ "$sock" != "/var/run/docker.sock" ]; then
        side="$(gitlab_sidecar_name "$c")"
        sidecars="$(docker ps --format '{{.Names}}')" \
          || { err "autoscale: could not enumerate GitLab sidecars for owned runner $c"; failed=1; continue; }
        if ! grep -qx "$side" <<< "$sidecars" \
           || ! docker --host "unix://$sock" info >/dev/null 2>&1; then
          # A single nested-daemon probe can fail during dockerd GC or host I/O.
          # Require two consecutive fleet evaluations before destructive repair;
          # positively detected jobs/busy metrics were already protected above.
          failf="$RUNDIR/gitlab-sidecar-fail.$c"; failcount=0
          [ -f "$failf" ] && read -r failcount < "$failf"
          case "$failcount" in ''|*[!0-9]*) failcount=0 ;; esac
          failcount=$((failcount+1)); printf '%s\n' "$failcount" > "$failf"
          if [ "$failcount" -lt 2 ]; then
            log "autoscale: deferring repair of $c after first private Docker daemon probe failure"
            continue
          fi
          log "autoscale: reaping GitLab manager $c because its private Docker daemon is unavailable"
          st=dead
        else
          rm -f "$RUNDIR/gitlab-sidecar-fail.$c" 2>/dev/null || true
        fi
      fi
    fi
    if [ "$provider" = "github" ] && [ "$st" = "running" ] && [ "$github_liveness_ready" = true ] \
       && github_offline_runner_confirmed "$c"; then
      log "autoscale: reaping $c because GitHub reports its runner offline"
      st=dead
    fi
    case "$st" in
      exited|dead)
        log "autoscale: reaping dead runner $c (state=$st)" ;;
      running)
        [ "$health" = "unhealthy" ] || continue
        log "autoscale: reaping unhealthy runner $c (disconnected; health=$health)" ;;
      *) continue ;;
    esac
    if remove_runner "$c" true "$id" "$provider"; then
      rm -f "$RUNDIR/github-offline.$c" 2>/dev/null || true
      rm -f "$RUNDIR/gitlab-sidecar-fail.$c" 2>/dev/null || true
    else
      log "autoscale: failed to remove dead runner $c; will retry"
      failed=1
    fi
  done
  return "$failed"
}

# A runner whose nested dockerd crashed mid-build can be left with dangling
# buildkit lease metadata or missing snapshot parents in its persistent DinD
# root: every later build on that slot fails while the container stays running,
# healthy, and registered — so it keeps taking (and failing)
# jobs, invisible to reap_dead_runners, which only sees dead containers and
# lost registrations. The provider scan classifies a slot as build-poisoned by
# supported signatures (GitHub reads recent failed-job logs, the only place the
# error is visible — the nested daemon does not log solve failures) and drops a
# poison-pending flag; this pass repairs flagged IDLE slots by stopping the
# container, clearing ONLY the buildkit/ subdir of its DinD root (the warm
# image/layer caches survive), and starting the same container again (runner
# registration persists across stop/start). Conservative by design: busy slots
# are never touched, each slot gets at most one reset attempt per
# POISON_HEAL_MIN_INTERVAL, and a flag whose container was replaced since
# detection is discarded (replacements always start with a fresh DinD root).
# Like the reaper this runs from the autoscale tick under the fleet lock; with
# autoscaling off, an operator recycle remains the repair path.
heal_poisoned_runners() {
  provider_build_poison_scan \
    || err "selfheal: build-poison scan failed; acting on existing flags only"
  local f c snapshot id provider role index gen flagged_id root now last healf failed=0
  for f in "$RUNDIR"/poison-pending.*; do
    [ -e "$f" ] || break
    c="${f##*/poison-pending.}"
    printf '%s' "$c" | grep -qE "^${NAME_PREFIX}-[0-9]+$" || { rm -f "$f"; continue; }
    flagged_id="$(head -1 "$f" 2>/dev/null)"
    if ! snapshot="$(managed_runner_snapshot "$c" 2>/dev/null)"; then
      log "selfheal: dropping poison flag for $c (slot no longer present)"
      rm -f "$f"; continue
    fi
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    [ "$provider" = github ] || { rm -f "$f"; continue; }
    controller_slot_needs_retirement "$c" "$id" "$provider" "$index" && continue
    if [ "$flagged_id" != "$id" ]; then
      log "selfheal: dropping poison flag for $c (container replaced since detection)"
      rm -f "$f"; continue
    fi
    healf="$RUNDIR/poison-healed.$c"; last=0
    [ -f "$healf" ] && read -r last < "$healf"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    now="$(date +%s)"
    if [ $((now - last)) -lt "$POISON_HEAL_MIN_INTERVAL" ]; then
      log "selfheal: $c flagged again after a recent buildkit reset; waiting out the per-slot bound"
      continue
    fi
    if runner_busy "$c"; then
      log "selfheal: $c is build-poisoned but busy; deferring its buildkit reset"
      continue
    fi
    root="$(crf_safe_cache_root)" \
      || { err "selfheal: refusing buildkit reset under unsafe CACHE_ROOT '$CACHE_ROOT'"; return 1; }
    # Stamp the ATTEMPT before acting: whatever fails below, this slot cannot
    # be stop/start-cycled more than once per bound interval.
    echo "$now" > "$healf"
    log "selfheal: $c is build-poisoned (corrupt buildkit metadata) -> stop, clear buildkit metadata, restart"
    provider_stop_owned_runner "$c" "$id" "$provider" \
      || { err "selfheal: could not stop $c for its buildkit reset"; failed=1; continue; }
    if rm -rf "$root/docker/$c/buildkit" 2>/dev/null; then
      rm -f "$f"
    else
      err "selfheal: could not clear $root/docker/$c/buildkit; restarting $c unrepaired"
      failed=1
    fi
    if start_owned_container "$c" "$id" >/dev/null 2>&1; then
      log "selfheal: $c restarted with fresh buildkit metadata (image/layer cache preserved)"
    else
      # A slot left stopped is not lost capacity for long: the reaper removes
      # it and the floor refills it with a freshly registered runner.
      err "selfheal: could not restart $c after its buildkit reset; the reaper will replace it"
      failed=1
    fi
  done
  return "$failed"
}

# ── Layer-integrity self-heal ────────────────────────────────────────────────
# A persistent DinD store can hold a cached layer whose diff no longer matches
# the per-file checksums recorded when the layer was registered. The image still
# runs, but `docker push` and `docker save` fail with "file integrity checksum
# failed", and every later build on that slot reuses the layer from cache and
# fails the same way. The files that reach this state are the ones written
# through shared memory maps (SQLite -shm/-wal, Berkeley DB __db.*), so
# layer-integrity.pl checks only those entries: a few KB per affected layer.
#
# Two read-only scan points find bad layers: slot creation, before the new
# container exists, so the store is idle; and idle slots on the lifecycle tick.
# Scans are incremental (layers already checked are cached per slot), bounded
# in time and bytes, run at idle CPU/IO priority, and leave very young layers
# for a later pass. The eviction runs only in an idle, running slot: it removes
# the images that reference the bad layers and prunes that slot's build cache,
# which also holds the layers. It rechecks for a job before every step. Every
# failure is logged and never blocks a runner start or the tick.

layer_log() { log "layer-integrity: $*" >&2; }

layer_integrity_enabled() {
  [ "$CI_PROVIDER" = github ] && [ "$DIND" = true ] && [ "$SHARE_DOCKER_SOCK" != true ] || return 1
  command -v perl >/dev/null 2>&1 && command -v gzip >/dev/null 2>&1 \
    && command -v sha256sum >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1
}

# The slot's own Docker data root, only when it is a real directory at its
# canonical path under the validated cache root.
layer_integrity_store() {
  local root store
  root="$(crf_safe_cache_root 2>/dev/null)" || return 1
  store="$root/docker/$1"
  [ -d "$store" ] && [ ! -L "$store" ] && [ "$(realpath -m -- "$store")" = "$store" ] || return 1
  printf '%s' "$store"
}

# Image IDs whose layer chain contains one of the newline-separated chain IDs
# in $2. Chain IDs follow the OCI definition:
# chain(1) = diff(1); chain(n) = sha256(chain(n-1) + " " + diff(n)).
layer_integrity_images() {
  local store="$1" bad="$2" f image d chain
  for f in "$store"/image/overlay2/imagedb/content/sha256/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    image="${f##*/}"
    printf '%s' "$image" | grep -qE '^[0-9a-f]{64}$' || continue
    chain=""
    for d in $(grep -oE '"diff_ids"[[:space:]]*:[[:space:]]*\[[^]]*\]' "$f" 2>/dev/null | grep -oE 'sha256:[0-9a-f]{64}'); do
      if [ -z "$chain" ]; then
        chain="$d"
      else
        chain="sha256:$(printf '%s %s' "$chain" "$d" | sha256sum | cut -c1-64)"
      fi
      if grep -qxF -- "${chain#sha256:}" <<< "$bad"; then
        printf 'sha256:%s\n' "$image"
        break
      fi
    done
  done
}

# Scan one slot's store and keep $RUNDIR/layer-corrupt.<slot> current. Always
# returns 0: a scan problem is logged and retried on a later pass.
layer_integrity_scan() {
  local c="$1" budget="${2:-$LAYER_SCAN_BUDGET}" store out bad images flag
  flag="$RUNDIR/layer-corrupt.$c"
  layer_integrity_enabled || return 0
  store="$(layer_integrity_store "$c")" || return 0
  [ -d "$store/image/overlay2/layerdb" ] || return 0
  date +%s > "$RUNDIR/layer-scan.$c" 2>/dev/null || true
  local low=(nice -n 19)
  command -v ionice >/dev/null 2>&1 && low=(ionice -c 3 nice -n 19)
  out="$(timeout -k 2 $((budget + 30)) "${low[@]}" perl "$SCRIPT_DIR/layer-integrity.pl" \
    "$store" "$RUNDIR/layer-verified.$c" "$budget" "$LAYER_SCAN_MIN_AGE" "$LAYER_SCAN_MAX_FILE" 2>/dev/null)" \
    || { layer_log "scan of $c did not complete; will retry on a later pass"; return 0; }
  bad="$(printf '%s\n' "$out" | awk '$1 == "BAD" && $2 ~ /^[0-9a-f]+$/ && length($2) == 64 { print $2 }' | sort -u)"
  if [ -z "$bad" ]; then
    # A partial scan may not have reached a previously flagged layer.
    if [ -f "$flag" ] && ! grep -q '^SUMMARY .* partial' <<< "$out"; then
      rm -f "$flag"
      layer_log "$c no longer holds corrupt layers; cleared its pending eviction"
    fi
    return 0
  fi
  images="$(layer_integrity_images "$store" "$bad")"
  { printf 'chain %s\n' $bad
    [ -z "$images" ] || printf 'image %s\n' $images
  } > "$flag.tmp" 2>/dev/null && mv -f "$flag.tmp" "$flag" \
    || { rm -f "$flag.tmp"; layer_log "could not record corrupt layers for $c"; return 0; }
  layer_log "$c holds $(printf '%s\n' "$bad" | grep -c .) cached layer(s) that cannot be exported, used by $(printf '%s\n' "$images" | grep -c .) image(s); eviction pending until the slot is idle"
  awk '$1 == "BAD" { print substr($2, 1, 12), $3, $4; if (++n == 10) exit }' <<< "$out" \
    | while read -r chain reason path; do
        case "$reason" in missing) reason="missing or unreadable file" ;; *) reason="$reason mismatch" ;; esac
        layer_log "$c   layer $chain: $reason: $path"
      done
  return 0
}

# Slot creation: the old container is gone and the new one does not exist yet,
# so nothing writes to the store while it is read. A busy farm's ephemeral
# slots rarely sit idle long enough for the in-container eviction, so a store
# that is flagged at this point is evicted on disk before the new container
# starts.
layer_integrity_precreate() {
  local store
  layer_integrity_enabled || return 0
  store="$(layer_integrity_store "$1")" || return 0
  [ -d "$store/image/overlay2/layerdb" ] || return 0
  docker inspect "$1" >/dev/null 2>&1 && return 0
  layer_integrity_scan "$1" || true
  [ -f "$RUNDIR/layer-corrupt.$1" ] || return 0
  layer_integrity_evict_store "$1" "$store" || true
}

# With no daemon running on it, the only consistent partial cleanup of a Docker
# root is the whole root: removing image/layer metadata alone would leave
# BuildKit records that point at missing snapshots. Move the store aside with
# a same-filesystem rename (instant, so the fleet lock is not held for a large
# delete), recreate it empty, and delete the old tree in the background at idle
# priority. The slot's next build is cold. Any doubt keeps the store.
layer_integrity_evict_store() {
  local c="$1" store="$2" root trash dest refs kind ref
  root="${store%/docker/"$c"}"
  [ "$root/docker/$c" = "$store" ] || return 0
  refs="$(crf_docker_storage_references)" \
    || { layer_log "could not confirm that no container uses $c's Docker store; keeping it"; return 0; }
  while IFS='|' read -r kind ref; do
    [ -n "$ref" ] || continue
    case "$kind" in
      consumer)
        crf_mount_destinations_overlap "$store" "$ref" \
          && { layer_log "$c's Docker store has another consumer; keeping it"; return 0; } ;;
      mount)
        case "$ref" in "$store"|"$store"/*) layer_log "$c's Docker store contains a mount; keeping it"; return 0 ;; esac ;;
      *) return 0 ;;
    esac
  done <<< "$refs"
  trash="$root/docker-evicted"
  mkdir -p "$trash" 2>/dev/null && [ ! -L "$trash" ] && [ "$(realpath -m -- "$trash")" = "$trash" ] \
    || { layer_log "no safe place to move $c's Docker store aside; keeping it"; return 0; }
  dest="$trash/$c.$(date +%s).$$"
  mv -T -- "$store" "$dest" 2>/dev/null \
    || { layer_log "could not move $c's Docker store aside; keeping it"; return 0; }
  mkdir -p "$store" 2>/dev/null || true
  rm -f "$RUNDIR/layer-corrupt.$c" "$RUNDIR/layer-verified.$c" \
    "$RUNDIR/layer-scan.$c" "$RUNDIR/layer-healed.$c"
  layer_log "evicted $c's Docker store before start because it held corrupt layers; its next build is cold"
  layer_integrity_reap_evicted "$trash"
}

# The mount that holds <path>. findmnt sees a bind mount of the same
# filesystem, which stat's device number and %m cannot.
crf_mount_of() {
  findmnt -n -o TARGET --target "$1" 2>/dev/null || stat -c %m -- "$1" 2>/dev/null
}

# Move <path> into folder <trash> with a same-filesystem rename, so that a
# large tree can be deleted in the background instead of under fleet.lock.
# Returns 0 when <path> is gone (moved, or absent), and 1 when a rename is not
# safe: <path> is a symlink or its own mount, the trash folder does not resolve
# to itself, or the two are on different filesystems or mounts (a rename must
# never turn into a copy). The caller then deletes in place, as before. The
# moved folder is stamped now, so its age tells how long it has waited.
crf_stage_aside() {
  local path="$1" trash="$2" name="$3" device mount dest
  [ -e "$path" ] || [ -L "$path" ] || return 0
  [ ! -L "$path" ] && [ -d "$path" ] || return 1
  device="$(stat -c %d -- "$path" 2>/dev/null)" && mount="$(crf_mount_of "$path")" && [ -n "$mount" ] || return 1
  [ "$device" = "$(stat -c %d -- "${path%/*}" 2>/dev/null)" ] && [ "$mount" = "$(crf_mount_of "${path%/*}")" ] || return 1
  [ ! -L "$trash" ] && mkdir -p -- "$trash" 2>/dev/null \
    && [ "$(realpath -e -- "$trash" 2>/dev/null)" = "$trash" ] \
    && [ "$device" = "$(stat -c %d -- "$trash" 2>/dev/null)" ] \
    && [ "$mount" = "$(crf_mount_of "$trash")" ] || return 1
  dest="$trash/$name.$(date +%s).$$.$RANDOM"
  mv -T -- "$path" "$dest" 2>/dev/null || return 1
  touch -c -- "$dest" 2>/dev/null || true
  [ ! -e "$path" ] && [ ! -L "$path" ]
}

# Delete moved-aside stores in the background, one reaper at a time. The child
# closes the inherited fleet-lock descriptors so it never holds the lock.
layer_integrity_reap_evicted() {
  local trash="$1"
  (
    exec 7>&- 8>&- 9>&-
    exec 9>"$RUNDIR/layer-evicted.lock" || exit 0
    flock -n 9 || exit 0
    # Up to three passes, so a store moved aside during a pass is not left
    # waiting for the next trigger.
    for pass in 1 2 3; do
      found=false
      for d in "$trash"/*; do
        [ -d "$d" ] && [ ! -L "$d" ] || continue
        found=true
        if command -v ionice >/dev/null 2>&1; then
          ionice -c 3 nice -n 19 rm -rf --one-file-system -- "$d"
        else
          nice -n 19 rm -rf --one-file-system -- "$d"
        fi
      done
      [ "$found" = true ] || break
    done
  ) </dev/null >/dev/null 2>&1 &
}

# Restart the background deletes when moved-aside trees are left over, for
# example after a restart during a delete. Cheap when there is nothing to do.
# A tree still there after six hours cannot be deleted (an immutable file, a
# nested mount); it is reported at most once an hour.
crf_reap_staged_stores() {
  local root stuck mark="$RUNDIR/staged-stuck.logged"
  root="$(crf_safe_cache_root 2>/dev/null)" || return 0
  # A trash folder is used only when it resolves to itself, so no symlink in
  # its path can point the delete somewhere else.
  if [ "$(realpath -e -- "$root/work/.trash" 2>/dev/null)" = "$root/work/.trash" ] \
    && [ -n "$(ls -A "$root/work/.trash" 2>/dev/null)" ]; then
    github_work_trash_sweep_async
  fi
  [ "$(realpath -e -- "$root/docker-evicted" 2>/dev/null)" = "$root/docker-evicted" ] \
    && [ -n "$(ls -A "$root/docker-evicted" 2>/dev/null)" ] || return 0
  layer_integrity_reap_evicted "$root/docker-evicted"
  stuck="$(find "$root/docker-evicted" -mindepth 1 -maxdepth 1 -mmin +360 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${stuck:-0}" -gt 0 ] && [ -z "$(find "$mark" -mmin -60 2>/dev/null)" ]; then
    touch "$mark" 2>/dev/null || true
    err "storage: $stuck moved-aside Docker store(s) in $root/docker-evicted could not be deleted for over six hours; check them"
  fi
}

# Evict one slot's corrupt layers inside its idle runner. Exit 20 means a job
# arrived; the eviction stops before touching anything else.
layer_integrity_heal() {
  local c="$1" f="$RUNDIR/layer-corrupt.$1" healf="$RUNDIR/layer-healed.$1" now last images rc=0
  last=0
  [ -f "$healf" ] && read -r last < "$healf"
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  now="$(date +%s)"
  if [ $((now - last)) -lt "$LAYER_HEAL_MIN_INTERVAL" ]; then
    layer_log "$c still holds corrupt layers after a recent eviction; waiting out the per-slot bound"
    return 0
  fi
  images="$(awk '$1 == "image" && $2 ~ /^sha256:[0-9a-f]+$/ && length($2) == 71 { print $2 }' "$f" 2>/dev/null)"
  # Stamp the attempt first: whatever fails below, one slot is evicted at most
  # once per bound interval.
  echo "$now" > "$healf"
  # shellcheck disable=SC2086 # image IDs are validated hex digests
  timeout -k 5 300 docker exec "$c" sh -c '
    command -v pgrep >/dev/null 2>&1 || exit 23
    busy() { pgrep -x Runner.Worker >/dev/null 2>&1; }
    busy && exit 20
    for image in "$@"; do
      docker image inspect "$image" >/dev/null 2>&1 || continue
      busy && exit 20
      docker image rm --force "$image" >/dev/null 2>&1 || exit 21
    done
    busy && exit 20
    docker builder prune --all --force >/dev/null 2>&1 || exit 22
  ' sh $images >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0)
      rm -f "$f" "$RUNDIR/layer-scan.$c"
      layer_log "healed $c: removed $(printf '%s\n' "$images" | grep -c .) image(s) that referenced corrupt layers and pruned its build cache; a rescan confirms on the next idle pass"
      ;;
    20)
      rm -f "$healf"
      layer_log "$c took a job during its eviction; stopped early and will retry when idle"
      ;;
    *)
      err "layer-integrity: could not evict corrupt layers from $c (exit $rc); the runner keeps running"
      return 1
      ;;
  esac
}

# Lifecycle pass: scan idle slots whose last scan is older than
# LAYER_SCAN_INTERVAL (within LAYER_SCAN_TICK_BUDGET), then evict at most one
# flagged idle slot. A slot is idle only when its container is running and the
# provider's busy test reports idle; busy, starting, and unknown slots are left
# alone.
heal_corrupt_layers() {
  layer_integrity_enabled || return 0
  local names c snapshot id provider role index gen f last now started due budget root healed=false failed=0
  names="$(managed_names)" || return 1
  started="$(date +%s)"
  # Finish deleting stores a previous reaper left behind (for example after a
  # restart mid-delete).
  root="$(crf_safe_cache_root 2>/dev/null)" \
    && [ -d "$root/docker-evicted" ] && [ ! -L "$root/docker-evicted" ] \
    && [ -n "$(ls -A "$root/docker-evicted" 2>/dev/null)" ] \
    && layer_integrity_reap_evicted "$root/docker-evicted"
  for c in $names; do
    [ -n "$c" ] || continue
    snapshot="$(managed_runner_snapshot "$c" 2>/dev/null)" || continue
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    [ "$provider" = github ] && [ "$role" = runner ] || continue
    f="$RUNDIR/layer-corrupt.$c"
    last=0
    [ -f "$RUNDIR/layer-scan.$c" ] && read -r last < "$RUNDIR/layer-scan.$c"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    now="$(date +%s)"
    due=false
    if [ $((now - last)) -ge "$LAYER_SCAN_INTERVAL" ] \
      && [ $((now - started)) -lt "$LAYER_SCAN_TICK_BUDGET" ]; then
      due=true
    fi
    [ "$due" = true ] || { [ -f "$f" ] && [ "$healed" = false ]; } || continue
    [ "$(docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null)" = true ] || continue
    [ "$(runner_state "$c" 2>/dev/null)" = idle ] || continue
    if [ "$due" = true ]; then
      budget=$((LAYER_SCAN_TICK_BUDGET - (now - started)))
      [ "$budget" -le "$LAYER_SCAN_BUDGET" ] || budget="$LAYER_SCAN_BUDGET"
      layer_integrity_scan "$c" "$budget"
    fi
    [ -f "$f" ] && [ "$healed" = false ] || continue
    # One eviction per tick: it runs under the fleet lock.
    healed=true
    layer_integrity_heal "$c" || failed=1
  done
  return "$failed"
}

# Read a provider-matching queue cache only while it is inside the same 60-second
# freshness window used by cmd_queued_json. Unknown data must not suppress the
# normal idle-headroom growth decision.
autoscale_queue_depth() {
  local now cache_provider ts count age
  [ -f "$RUNDIR/queued.cache" ] || { printf '%s\n' -1; return 0; }
  now="$(date +%s)"
  read -r cache_provider ts count < "$RUNDIR/queued.cache"
  case "$cache_provider" in
    github|gitlab) ;;
    *) count="$ts"; ts="$cache_provider"; cache_provider=github ;;
  esac
  [ "$cache_provider" = "$CI_PROVIDER" ] || { printf '%s\n' -1; return 0; }
  case "$ts" in ''|*[!0-9]*) printf '%s\n' -1; return 0 ;; esac
  case "$count" in ''|*[!0-9]*) printf '%s\n' -1; return 0 ;; esac
  age=$(( now - ts ))
  [ "$age" -ge 0 ] && [ "$age" -le 60 ] || { printf '%s\n' -1; return 0; }
  printf '%s\n' "$count"
}

# one autoscaling evaluation: keep AUTOSCALE_MIN_IDLE warm runners, within [MIN,MAX]
# Timed (phase-timing.sh): one "op=autoscale-tick" line per tick.
autoscale_tick() {
  local _tm_start _tm_last _tm_parts rc
  crf_timing_begin
  autoscale_tick_steps "$@"
  rc=$?
  crf_timing_end autoscale-tick - "$rc"
  return "$rc"
}

autoscale_tick_steps() {
  if pnpm_recovery_pending; then pnpm_recovery_tick; return $?; fi
  runner_starts_allowed || return 0
  [ "$AUTOSCALE" = "true" ] || return 0
  if [ -n "${CRF_BOUND_CACHE_ROOT:-}" ]; then
    controller_cache_binding_matches && github_drain_recover scale-down || return 1
  fi
  growth_gate_reset
  # Keep a recent CPU usage sample for load-aware placement.
  [ "${CPU_PINNING:-false}" != true ] || crf_cpu_usage_refresh >/dev/null 2>&1 || true
  crf_timing_mark cpu_usage
  crf_storage_pressure_cleanup
  crf_timing_mark pressure_cleanup
  if pool_mode_enabled; then
    validate_runner_mode || return 1
    crf_timing_mark validate
    start_stopped_managed || return 1
    crf_timing_mark start_stopped
    local reconciled=0 started=0
    reconcile_stale_runners || reconciled=$?
    crf_timing_mark reconcile
    [ "$reconciled" = 0 ] || [ "$reconciled" = 2 ] || return 1
    start_configured_capacity || started=$?
    crf_timing_mark capacity
    growth_state_publish
    crf_timing_mark publish
    return "$started"
  fi
  reap_dead_runners || return 1  # drop dead containers first so idle accounting is real
  local cur=0 busy=0 idle=0 statef over target queue_target qdepth
  # GitHub retains its original cur-busy semantics; GitLab counts only explicit
  # idle managers so disconnected/starting slots are not phantom headroom.
  provider_call autoscale_counts \
    || { err "autoscale: could not enumerate and inspect the managed fleet"; return 1; }
  case "$cur:$busy:$idle" in
    *[!0-9:]*) err "autoscale: provider returned invalid fleet counts"; return 1 ;;
  esac
  local -a repo_targets=()
  local -A repo_idle=()
  local repo_donor="" repo_plan=false
  if github_multi_repo_autoscale; then
    # The UI cache counts runs. Never use it to place or size job-driven growth.
    qdepth=-1
    if github_plan_assignments; then
      repo_plan=true
      qdepth=${#repo_targets[@]}
    else
      log "autoscale: repository demand unavailable; using idle buffer only"
    fi
  else
    qdepth="$(autoscale_queue_depth)"
  fi
  local unmet=${#repo_targets[@]}
  statef="${RUNDIR}/autoscale.state"; over=0
  [ -f "$statef" ] && over=$(cat "$statef" 2>/dev/null || echo 0)
  # over feeds $(( over + 1 )) below, which evaluates whatever the file held; a
  # truncated or tampered state file restarts the anti-flap counter instead.
  case "$over" in ''|*[!0-9]*|0[0-9]*) over=0 ;; esac

  # runner churn (crash, reap, or ephemeral exit) can drop the fleet below the
  # floor between ticks; the grow branch below only ever adds STEP to the
  # current count, so enforce AUTOSCALE_MIN unconditionally first. Clamp the
  # floor to AUTOSCALE_MAX so a floor misconfigured above the ceiling can
  # never bypass the resource cap.
  local floor
  floor="$(autoscale_floor)"
  if [ "$cur" -lt "$floor" ]; then
    log "autoscale: count $cur < floor $floor -> grow to $floor"
    cmd_scale "$floor" >/dev/null; echo 0 > "$statef"
    GROWTH_POOL_TARGET[default]="$floor"; GROWTH_POOL_RUNNERS[default]="$cur"
    growth_state_publish
    return 0
  fi

  # A live ceiling reduction takes priority over placing additional jobs.
  if [ "$repo_plan" = true ] && [ "$cur" -gt "$AUTOSCALE_MAX" ]; then
    local excess=$((cur - AUTOSCALE_MAX))
    [ "$excess" -le "$AUTOSCALE_STEP" ] || excess="$AUTOSCALE_STEP"
    scale_down_idle "$excess" ceiling || return 1
    echo 0 > "$statef"
  elif [ "$unmet" -gt 0 ] || { [ "$idle" -lt "$AUTOSCALE_MIN_IDLE" ] && [ "$cur" -lt "$AUTOSCALE_MAX" ]; }; then
    target=$(( cur + AUTOSCALE_STEP )); [ "$target" -gt "$AUTOSCALE_MAX" ] && target=$AUTOSCALE_MAX
    if [ "$qdepth" -gt 0 ]; then
      queue_target=$(( cur + qdepth ))
      [ "$queue_target" -gt "$target" ] && target="$queue_target"
      [ "$target" -gt "$AUTOSCALE_MAX" ] && target=$AUTOSCALE_MAX
    fi
    # Growth above the floor waits for host headroom when backpressure is on.
    local granted="$cur"
    while [ "$granted" -lt "$target" ] \
      && growth_gate_admit default "$((granted + 1))" "runner $((granted + 1))"; do
      granted=$((granted + 1))
    done
    GROWTH_POOL_TARGET[default]="$target"
    if [ "$granted" -gt "$cur" ]; then
      target="$granted"
      log "autoscale: idle=$idle/$cur queued=$qdepth buffer $AUTOSCALE_MIN_IDLE -> grow to $target"
      cmd_scale "$target" >/dev/null
    elif [ "$unmet" -gt 0 ] && [ -n "$repo_donor" ]; then
      github_reassign_idle "$repo_donor" "${repo_targets[0]}" || err "autoscale: could not reassign $repo_donor"
    fi
    echo 0 > "$statef"
  elif [ "$idle" -gt $(( AUTOSCALE_MIN_IDLE + AUTOSCALE_STEP )) ] && [ "$cur" -gt "$floor" ]; then
    over=$(( over + 1 )); echo "$over" > "$statef"
    if [ "$over" -ge "$AUTOSCALE_IDLE_GRACE" ]; then
      log "autoscale: idle=$idle/$cur high for $over checks -> shrink by $AUTOSCALE_STEP"
      scale_down_idle "$AUTOSCALE_STEP" || return 1
      echo 0 > "$statef"
    fi
  else
    echo 0 > "$statef"
  fi
  # Self-heal build-poisoned slots after the scale math: healing stop/starts an
  # idle container inside the tick, which would otherwise perturb the idle/busy
  # counts above. Non-fatal so a failed repair never blocks reconciliation.
  heal_poisoned_runners \
    || err "autoscale: one or more build-poisoned runners could not be repaired this tick"
  # Continuous safety net behind the Apply-triggered drain: migrate one runner still on a
  # previous baked config onto the current one (idle only). Also the path that eventually
  # picks up a direct cfg edit, or a runner whose job outlasted the Apply drain timeout.
  # Runs LAST so it never perturbs the scale math above; already under the fleet lock.
  local reconciled=0
  reconcile_stale_runners || reconciled=$?
  [ -n "${GROWTH_POOL_TARGET[default]:-}" ] || GROWTH_POOL_TARGET[default]="$cur"
  GROWTH_POOL_RUNNERS[default]="$cur"
  growth_state_publish
  return "$reconciled"
}

# Never reuse a previous tick's jobs after a runner could have accepted one.
# Validate the pre-lock observation against the configuration reloaded under lock.
autoscale_check() {
  local -A repo_demand=()
  local demand_ready=false demand_deadline=$((SECONDS + 60))
  local demand_repos="$GH_REPOS" demand_labels="$RUNNER_LABELS"
  if [ "$AUTOSCALE" = true ] && github_multi_repo_autoscale && github_collect_demand; then
    demand_ready=true
  fi
  with_fleet_lock "$1" autoscale_tick
}

# long-running loop; re-reads config each tick so UI changes apply live
autoscale_daemon() {
  # Disown any inherited fleet-lock fd. This daemon is nohup'd from cmd_start, which
  # runs under `with_fleet_lock wait` (fd 8 flock HELD) — without this the child would
  # inherit that locked fd and hold the fleet lock for its entire life, so (a) its own
  # `with_fleet_lock try` ticks could never re-acquire it (autoscale silently never
  # runs) and (b) every UI start/stop/scale/recycle would block 20s then fail "fleet
  # busy". Closing fd 8 here releases the inherited lock; with_fleet_lock reopens it
  # fresh per tick. (7/9 closed too, defensively, for any future locked spawn path.)
  { exec 8>&- 7>&- 9>&-; } 2>/dev/null || true
  log "autoscale daemon up (min=$AUTOSCALE_MIN max=$AUTOSCALE_MAX buffer=$AUTOSCALE_MIN_IDLE step=$AUTOSCALE_STEP every ${AUTOSCALE_INTERVAL}s)"
  while true; do
    load_cfg
    reload_secret_files
    [ "$AUTOSCALE" = "true" ] || { log "autoscale disabled -> daemon exit"; rm -f "$AUTOSCALE_PID"; growth_state_publish_stopped; break; }
    # Timestamp each tick so autoscale.log lines can be correlated with jobs.
    log "autoscale tick $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    autoscale_check try
    sleep "${AUTOSCALE_INTERVAL:-30}"
  done
}

autoscale_start() {
  [ "$AUTOSCALE" = "true" ] || return 0
  autoscale_stop || return 1
  nohup "$0" autoscale-daemon >>"${RUNDIR}/autoscale.log" 2>&1 &
  echo $! > "$AUTOSCALE_PID"
  log "autoscale daemon started (pid $(cat "$AUTOSCALE_PID"))"
}

# Keep job-transition telemetry alive even when no Fleet tab is open. The UI
# still uses the same usage cache, so this reduces duplicate Docker/provider
# work instead of creating a second observation path.
recommendation_history_daemon() {
  local sleeper=""
  { exec 8>&- 7>&- 9>&-; } 2>/dev/null || true
  trap 'if [ -n "$sleeper" ]; then if jobs -pr | grep -qx "$sleeper"; then kill "$sleeper" 2>/dev/null || true; fi; wait "$sleeper" 2>/dev/null || true; fi; rm -f "$HISTORY_PID" 2>/dev/null || true' EXIT
  trap 'exit 0' HUP INT TERM
  log "recommendation history daemon up (every 30s)"
  while true; do
    load_cfg
    [ "$CI_PROVIDER" = gitlab ] || CI_PROVIDER=github
    reload_secret_files
    ( flock -n 9 || exit 0; "$0" usage-refresh ) 9>"$RUNDIR/usage.lock" >/dev/null 2>&1 &
    # Waiting on a background child lets Bash run TERM immediately. A foreground
    # sleep delays the trap beyond the native stop worker's two-second grace.
    sleep 30 &
    sleeper=$!
    wait "$sleeper" || true
    sleeper=""
  done
}

recommendation_history_start() {
  recommendation_history_stop || return 1
  nohup "$0" history-daemon >>"${RUNDIR}/history.log" 2>&1 &
  ( umask 077; printf '%s\n' "$!" > "$HISTORY_PID" ) \
    || { err "could not publish recommendation history PID"; return 1; }
  log "recommendation history daemon started (pid $(cat "$HISTORY_PID"))"
}

recommendation_history_stop() {
  stop_worker_group "recommendation history" "$HISTORY_PID" '[r]unner-farm.sh history-daemon'
}

stop_worker_group() {
  local label="$1" pidfile="$2" pattern="$3" pids i
  pids="$(pgrep -f "$pattern" 2>/dev/null || true)"
  if [ -n "$pids" ]; then
    # pgrep returns numeric PIDs only. Target the live command line rather than a
    # stale PID file that could have been recycled for an unrelated process.
    kill $pids 2>/dev/null || true
    for i in $(seq 1 20); do
      pgrep -f "$pattern" >/dev/null 2>&1 || break
      sleep 0.1
    done
  fi
  rm -f "$pidfile" 2>/dev/null || {
    err "could not remove $label PID file"
    return 1
  }
  if pgrep -f "$pattern" >/dev/null 2>&1; then
    err "$label worker is still running"
    return 1
  fi
}

autoscale_stop() {
  stop_worker_group "autoscale" "$AUTOSCALE_PID" '[r]unner-farm.sh autoscale-daemon' || return 1
  growth_state_publish_stopped
}
autoscale_status() {
  if [ -f "$AUTOSCALE_PID" ] && kill -0 "$(cat "$AUTOSCALE_PID" 2>/dev/null)" 2>/dev/null; then
    echo "running (pid $(cat "$AUTOSCALE_PID"))"
  else echo "stopped"; fi
}

autoscale_running() {
  local pid=""
  read -r pid 2>/dev/null < "$AUTOSCALE_PID" \
    && pgrep -f '[r]unner-farm.sh autoscale-daemon$' | grep -Fxq "$pid"
}

# Called by the native controller under the fleet lock when no worker was
# found. Recheck under the lock before creating a replacement.
autoscale_ensure() {
  [ "$AUTOSCALE" = true ] || return 0
  runner_starts_allowed || return 1
  autoscale_running && return 0
  autoscale_start || return 1
  local attempt
  for attempt in 1 2 3 4 5; do
    autoscale_running && return 0
    sleep 0.1
  done
  return 1
}

# Run the provider lifecycle watchdog independently of autoscaling. A fixed-size
# farm must receive the same cleanup and recycle protection as an autoscaled one.
# Timed (phase-timing.sh): one "op=lifecycle-tick" line per tick.
lifecycle_tick() {
  local _tm_start _tm_last _tm_parts rc
  crf_timing_begin
  lifecycle_tick_steps "$@"
  rc=$?
  crf_timing_end lifecycle-tick - "$rc"
  return "$rc"
}

lifecycle_tick_steps() {
  if pnpm_recovery_pending; then pnpm_recovery_tick; return $?; fi
  runner_starts_allowed || return 0
  growth_gate_reset
  # Keep a recent CPU usage sample for load-aware placement.
  [ "${CPU_PINNING:-false}" != true ] || crf_cpu_usage_refresh >/dev/null 2>&1 || true
  crf_timing_mark cpu_usage
  crf_storage_pressure_cleanup
  crf_timing_mark pressure_cleanup
  crf_retired_slot_cleanup
  crf_reap_staged_stores
  crf_timing_mark retired_cleanup
  crf_runner_image_prune
  crf_timing_mark image_prune
  replenish_fixed_github_capacity || return 1
  crf_timing_mark replenish
  local candidates candidate failed=0 yield=false
  candidates="$(provider_call lifecycle_candidates)" \
    || { err "lifecycle: provider could not inspect idle job scope"; failed=1; }
  crf_timing_mark candidates
  # Replace the whole batch: a burst of short jobs must not wait one interval
  # per slot. A slot that fails or is not reached stays a candidate for the next
  # tick.
  for candidate in $candidates; do
    if [ "$yield" = true ]; then lifecycle_yield || break; crf_timing_mark yield; fi
    yield=true
    lifecycle_replace "$candidate" || failed=1
    crf_timing_mark replace
  done
  # Non-fatal: a failed eviction is logged and retried on a later tick.
  heal_corrupt_layers \
    || err "lifecycle: corrupt cached layers could not be evicted from one or more idle runners this tick"
  crf_timing_mark heal_layers
  # Pool layouts have no reap pass, so stale GitHub registrations are cleaned
  # here for every layout. Non-fatal and rate-limited by the inventory cache.
  github_reap_stale_registrations \
    || err "lifecycle: stale GitHub runner registrations could not be cleaned this tick"
  crf_timing_mark reap_registrations
  return "$failed"
}

# Hand fleet.lock to any waiter between slots, as drain_and_recreate does. A
# drain or stop gives up after 20 seconds, and a drain that gives up stays
# paused, so one batch must not hold the lock for its whole length. Resume only
# from the snapshot that exists after the lock is reacquired.
lifecycle_yield() {
  crf_lock_release_begin
  flock -u 8 2>/dev/null
  sleep "$LIFECYCLE_YIELD"
  flock -n 8 2>/dev/null || return 1
  crf_lock_release_end
  reload_locked_snapshot || return 1
  runner_starts_allowed
}

# Replace one provider-selected slot, rechecking its exact owner first because
# earlier replacements in the batch take time.
lifecycle_replace() {
  local candidate="$1" snapshot provider role index gen
  printf '%s' "$candidate" | grep -qE '^ci-runner-([0-9]+|[a-z][a-z0-9-]{0,23}-[0-9]+)$' \
    || { err "lifecycle: provider returned an invalid recycle target"; return 1; }
  snapshot="$(managed_runner_snapshot "$candidate")" \
    || { err "lifecycle: recycle target is not an owned managed runner"; return 1; }
  IFS='|' read -r _ provider role index gen <<< "$snapshot"
  [ "$role" = runner ] || { err "lifecycle: recycle target is not a runner slot"; return 1; }
  controller_slot_needs_retirement "$candidate" "${snapshot%%|*}" "$provider" "$index" && return 0
  if [ "$provider" = github ]; then
    github_runner_exited "${snapshot%%|*}" || return 0
  else
    [ "$(runner_state "$candidate")" = idle ] || return 0
  fi
  # A finished runner of a removed pool is removed, not recreated.
  if runner_pool_retired "$candidate"; then
    retire_runner "$candidate" "${snapshot%%|*}" "$provider"
    return
  fi
  # A slot above the autoscale floor is growth: keep it exited, never removed,
  # until the host has headroom. Refills up to the floor are never gated.
  growth_gate_admit_slot "$candidate" "$index" || return 0
  log "lifecycle: replacing positively exited $candidate"
  cmd_recycle "$candidate" >/dev/null \
    || { err "lifecycle: could not recycle $candidate; will retry"; return 1; }
}

# Fixed fleets have no autoscale tick to restore a removed completed slot.
# Their saved slot configuration is also the retry authority after a failed
# replacement or a crash between cleanup and creation.
replenish_fixed_github_capacity() {
  [ "$CI_PROVIDER" = github ] && [ "$AUTOSCALE" != true ] || return 0
  validate_runner_mode || return 1
  local names pools=default pool wanted idx name
  names="$(managed_names)" || return 1
  if pool_mode_enabled; then pools="$(pool_records | cut -d'|' -f2)"; fi
  for pool in $pools; do
    pool_activate "$pool" || return 1
    wanted="$RUNNER_COUNT"
    if pool_mode_enabled; then wanted="$(pool_fixed "$pool")" || return 1; fi
    case "$wanted" in ''|*[!0-9]*) return 1 ;; esac
    [ "$wanted" -ge 1 ] && [ "$wanted" -le 64 ] || return 1
    for ((idx=1; idx<=wanted; idx++)); do
      name="$NAME_PREFIX-$idx"
      grep -Fxq -- "$name" <<< "$names" && continue
      validate_runner_mode && provider_token_ready && provider_validate_settings && provision_base || return 1
      start_one "$idx" || return 1
    done
  done
}

# ---- exit-driven replacement -------------------------------------------------
# A single-use runner exits as soon as its job ends. Between ticks its slot is
# dead capacity, and a tick needs two confirmations, so a short job could leave
# its slot dead for longer than the job ran. The lifecycle daemon therefore also
# reads Docker's "die" events for farm-owned containers and replaces an exited
# slot within seconds. It uses the same lock, the same exit check, the same
# growth gate and the same recycle path as the tick (lifecycle_replace), so the
# two cannot both start a slot. The tick stays as the fallback for an event that
# is missed, for example while Docker restarts.
#
# Only a clean exit (code 0) is replaced at once. A finished runner exits 0. A
# runner that fails while it starts usually exits with an error, and the tick's
# confirmations then keep its retries to the old pace instead of a fast loop.
LIFECYCLE_EVENT_LOCK_WAIT="${CRF_LIFECYCLE_EVENT_LOCK_WAIT:-60}" # seconds an exit batch waits for fleet.lock
LIFECYCLE_EVENT_BATCH_WAIT="${CRF_LIFECYCLE_EVENT_BATCH_WAIT:-1}" # seconds to collect more exits into one batch
LIFECYCLE_EVENT_BATCH_MAX=64
LIFECYCLE_EVENT_BATCH_SPAN=3 # most seconds one batch keeps collecting
LIFECYCLE_EVENT_FD=""
LIFECYCLE_EVENT_PID=""
LIFECYCLE_SLEEP_PID=""
LIFECYCLE_EVENT_ACTED=false

# Start reading die events of farm-owned containers, one "ID name exit-code"
# line each.
lifecycle_events_open() {
  exec {LIFECYCLE_EVENT_FD}< <(exec docker events --filter type=container --filter event=die \
    --filter "label=${MANAGED_LABEL}" \
    --format '{{.Actor.ID}} {{.Actor.Attributes.name}} {{.Actor.Attributes.exitCode}}' 2>/dev/null)
  LIFECYCLE_EVENT_PID=$!
}

lifecycle_events_close() {
  if [ -n "$LIFECYCLE_EVENT_PID" ]; then
    kill "$LIFECYCLE_EVENT_PID" 2>/dev/null || true
    wait "$LIFECYCLE_EVENT_PID" 2>/dev/null || true
  fi
  if [ -n "$LIFECYCLE_EVENT_FD" ]; then exec {LIFECYCLE_EVENT_FD}<&- 2>/dev/null || true; fi
  LIFECYCLE_EVENT_FD=""; LIFECYCLE_EVENT_PID=""
}

# Sleep in the background, so that a stop signal ends the daemon at once.
lifecycle_sleep() {
  [ "$1" -gt 0 ] || return 0
  sleep "$1" &
  LIFECYCLE_SLEEP_PID=$!
  wait "$LIFECYCLE_SLEEP_PID" 2>/dev/null || true
  LIFECYCLE_SLEEP_PID=""
}

# The tick has a confirmation delay. An exit event acts at once, so it also
# stays out of the way of work that is stopping or moving the fleet:
#   - when autoscaling is on, the autoscale daemon must be running. A drain for
#     a host reboot stops autoscale first and then this daemon, and no slot may
#     start in between.
#   - no settings drain may be running. The drain recycles slots itself.
lifecycle_event_allowed() {
  if [ "$AUTOSCALE" = true ] && [ "$(growth_autoscale_running)" != 1 ]; then
    log "lifecycle: $1 exited while autoscale is stopped; not replacing it"
    return 1
  fi
  if pgrep -f '[r]unner-farm.sh reconcile-drain' >/dev/null 2>&1; then
    log "lifecycle: $1 exited during a settings drain; the drain or the next tick replaces it"
    return 1
  fi
}

# Replace slot $2 if it still holds the container $1 that exited. Runs under
# fleet.lock. Every check is repeated here because the event is only a hint:
# a tick, a recycle or a stop can have changed the slot before the lock came.
# Sets LIFECYCLE_EVENT_ACTED when it tried a replacement.
lifecycle_event_replace() {
  local id="$1" name="$2" current provider role
  [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 0
  [[ "$name" =~ ^ci-runner-([0-9]+|[a-z][a-z0-9-]{0,23}-[0-9]+)$ ]] || return 0
  [ "$CI_PROVIDER" = github ] || return 0
  runner_starts_allowed || return 0
  # A slot that was removed, or that already holds a newer container, is done.
  current="$(docker inspect -f '{{.Id}}|{{ index .Config.Labels "net.unraid.ci-runner-farm.provider" }}|{{ index .Config.Labels "net.unraid.ci-runner-farm.role" }}' "$name" 2>/dev/null)" \
    || return 0
  IFS='|' read -r current provider role <<< "$current"
  [ "$current" = "$id" ] || return 0
  # Releases before provider labels have no provider or role label. Validation
  # containers carry the managed label too but are never fleet slots.
  case "$provider:$role" in github:runner|'<no value>:<no value>'|:) ;; *) return 0 ;; esac
  lifecycle_event_allowed "$name" || return 0
  LIFECYCLE_EVENT_ACTED=true
  lifecycle_replace "$name"
}

# Keep the exits that may be replaced at once, as "ID name" lines.
lifecycle_event_candidates() {
  local id name code
  while read -r id name code; do
    [[ "$id" =~ ^[0-9a-f]{64}$ ]] || continue
    [[ "$name" =~ ^ci-runner-([0-9]+|[a-z][a-z0-9-]{0,23}-[0-9]+)$ ]] || continue
    if [ "$code" != 0 ]; then
      log "lifecycle: $name exited with code ${code:-unknown}; the periodic check replaces it" >&2
      continue
    fi
    printf '%s %s\n' "$id" "$name"
  done <<< "$1"
}

# Hand fleet.lock to any waiter between replacements, as the tick does, then
# wait for it again. Resume only from the snapshot after the lock returns.
lifecycle_event_yield() {
  crf_lock_release_begin
  flock -u 8 2>/dev/null
  sleep "$LIFECYCLE_YIELD"
  flock -w "$LIFECYCLE_EVENT_LOCK_WAIT" 8 2>/dev/null || return 1
  crf_lock_release_end
  reload_locked_snapshot
}

# Replace one batch of exits ("ID name exit-code" lines) under one lock. Like
# one tick, the batch has one growth-gate budget, so a burst of exits above the
# pool minimum cannot start more runners at once than a tick could.
lifecycle_event_dispatch() {
  local candidates
  # The engine treats every provider value except gitlab as github.
  [ "$CI_PROVIDER" != gitlab ] || return 0
  candidates="$(lifecycle_event_candidates "$1")"
  [ -n "$candidates" ] || return 0
  # Timed (phase-timing.sh): one "op=event-batch" line per batch, with the
  # first lock wait, the waits after yields, and the time spent replacing.
  ( local _tm_start _tm_last _tm_parts slots
    slots="$(wc -l <<< "$candidates" | tr -d ' ')"
    crf_timing_begin
    flock -w "$LIFECYCLE_EVENT_LOCK_WAIT" 8 \
      || { crf_timing_mark lock_wait; crf_timing_end event-batch "slots-$slots" busy
           log "lifecycle: fleet.lock stayed busy; the next tick replaces $(cut -d' ' -f2 <<< "$candidates" | tr '\n' ' ')"; exit 0; }
    crf_timing_mark lock_wait
    reload_locked_snapshot || { crf_timing_end event-batch "slots-$slots" 1; exit 1; }
    growth_gate_reset
    [ "${CPU_PINNING:-false}" != true ] || crf_cpu_usage_refresh >/dev/null 2>&1 || true
    crf_timing_mark setup
    failed=0
    while read -r id name; do
      if [ "$LIFECYCLE_EVENT_ACTED" = true ]; then
        lifecycle_event_yield \
          || { crf_timing_mark yield_wait; log "lifecycle: fleet.lock stayed busy; the next tick replaces the rest of this batch"; break; }
        crf_timing_mark yield_wait
        LIFECYCLE_EVENT_ACTED=false
      fi
      lifecycle_event_replace "$id" "$name" || failed=1
      crf_timing_mark replace
    done <<< "$candidates"
    crf_timing_end event-batch "slots-$slots" "$failed"
    exit "$failed" ) 8>"$RUNDIR/fleet.lock"
}

lifecycle_daemon() {
  # This daemon is nohup'd from cmd_start under fleet.lock. Do not inherit that
  # lock or the worker would hold it for its entire lifetime.
  { exec 8>&- 7>&- 9>&-; } 2>/dev/null || true
  trap 'lifecycle_events_close; [ -z "$LIFECYCLE_SLEEP_PID" ] || kill "$LIFECYCLE_SLEEP_PID" 2>/dev/null || true' EXIT
  trap 'exit 0' HUP INT TERM
  log "lifecycle watchdog up (every ${LIFECYCLE_INTERVAL}s and on runner exit)"
  local next=0 now line batch count rc until
  while true; do
    # Open the event stream before the tick, so exits during the tick wait in
    # the pipe instead of being lost.
    [ -n "$LIFECYCLE_EVENT_FD" ] || lifecycle_events_open
    now="$(date +%s)"
    if [ "$now" -ge "$next" ]; then
      load_cfg
      reload_secret_files
      # Runners and helpers started under the lock must not hold the event
      # pipe open after this daemon ends.
      with_fleet_lock try lifecycle_tick {LIFECYCLE_EVENT_FD}<&-
      next=$(( $(date +%s) + LIFECYCLE_INTERVAL ))
      continue
    fi
    rc=0
    IFS= read -r -t "$((next - now))" -u "$LIFECYCLE_EVENT_FD" line || rc=$?
    if [ "$rc" -eq 0 ]; then
      # Jobs often end together. Collect the exits that follow closely.
      batch="$line"; count=1; until=$((SECONDS + LIFECYCLE_EVENT_BATCH_SPAN))
      while [ "$count" -lt "$LIFECYCLE_EVENT_BATCH_MAX" ] && [ "$SECONDS" -lt "$until" ] \
        && IFS= read -r -t "$LIFECYCLE_EVENT_BATCH_WAIT" -u "$LIFECYCLE_EVENT_FD" line; do
        batch+=$'\n'"$line"; count=$((count + 1))
      done
      load_cfg
      reload_secret_files
      lifecycle_event_dispatch "$batch" {LIFECYCLE_EVENT_FD}<&-
    elif [ "$rc" -le 128 ]; then
      # The event stream ended, for example because Docker restarted. Ticks
      # continue, and the stream opens again after the next tick.
      log "lifecycle: Docker event stream ended; replacing exited runners on ticks until it reopens"
      lifecycle_events_close
      now="$(date +%s)"
      lifecycle_sleep "$((next - now))"
    fi
  done
}

lifecycle_start() {
  if [ -f "$LIFECYCLE_PID" ] && kill -0 "$(cat "$LIFECYCLE_PID" 2>/dev/null)" 2>/dev/null \
     && pgrep -f '[r]unner-farm.sh lifecycle-daemon' >/dev/null 2>&1; then
    return 0
  fi
  lifecycle_stop || return 1
  nohup "$0" lifecycle-daemon >>"${RUNDIR}/lifecycle.log" 2>&1 &
  echo $! > "$LIFECYCLE_PID"
  log "lifecycle watchdog started (pid $(cat "$LIFECYCLE_PID"))"
}

lifecycle_stop() {
  stop_worker_group "lifecycle" "$LIFECYCLE_PID" '[r]unner-farm.sh lifecycle-daemon'
}

lifecycle_status() {
  if [ -f "$LIFECYCLE_PID" ] && kill -0 "$(cat "$LIFECYCLE_PID" 2>/dev/null)" 2>/dev/null; then
    echo "running (pid $(cat "$LIFECYCLE_PID"))"
  else echo "stopped"; fi
}

# ---- image auto-update -----------------------------------------------------
# Keep the runner image current without operator intervention: a daemon pulls
# the configured image on a schedule and, when its digest moves, recreates each
# runner on the new image — draining (waiting for the current job to finish)
# first so no build is interrupted. Also refreshes the shared pull-through
# mirror image in place. Lifecycle mirrors the autoscale daemon: started by
# cmd_start when IMAGE_AUTOUPDATE=true, self-exits when the flag is turned off.

image_id() { docker image inspect --format '{{.Id}}' "$1" 2>/dev/null; }

# Pull the runner image (when it's a pullable remote ref) and the mirror image.
# Returns 0 iff the RUNNER image digest moved (that's what triggers a roll; the
# mirror is refreshed in place and never rolls the fleet), 1 otherwise. Uses a
# return code, not stdout, so the log() lines below don't pollute the signal. A
# builtin image is locally built and has no upstream to pull — rebuild it via
# build-image instead.
imageupdate_pull() {
  local changed=1 before after img
  img="$(effective_image)"
  provider_imageupdate_pull && changed=0
  if [ "$IMAGE_SOURCE" = "remote" ] && [ -n "$IMAGE" ] \
     && provider_remote_image_host_pull_required \
     && provider_remote_image_update_allowed; then
    before="$(image_id "$img")"
    provider_prepare_remote_image "$img" >/dev/null 2>&1 \
      || { err "image-update: provider image preparation failed"; return 1; }
    after="$(image_id "$img")"
    if [ -n "$after" ] && [ "$before" != "$after" ]; then
      changed=0; log "image-update: $img ${before:-none} -> $after"
    fi
  elif [ "$IMAGE_SOURCE" != "remote" ] || [ -z "$IMAGE" ]; then
    log "image-update: image source is builtin ($img) — nothing to pull; rebuild via build-image to update"
  else
    # GitLab DinD refreshes through the slot daemon. Explicit host-socket
    # An explicit if-not-present policy likewise prohibits this scheduled host pull.
    rm -f "$HOST_DOCKER_CONFIG/config.json" 2>/dev/null || true
    log "image-update: provider job-image pull policy does not permit a scheduled host pull"
  fi
  # keep the shared pull-through mirror image current too (recreate in place if it moved)
  if [ "$SHARED_IMAGE_CACHE" = "true" ] && [ "$DIND" = "true" ]; then
    before="$(image_id registry:2)"
    docker pull registry:2 >/dev/null 2>&1
    after="$(image_id registry:2)"
    if [ -n "$after" ] && [ "$before" != "$after" ]; then
      log "image-update: mirror image registry:2 changed -> recreating $MIRROR_NAME"
      mirror_remove_owned || return 1
      ensure_mirror || return 1
    fi
  fi
  return $changed
}

# Drain one runner (wait for its current job to finish), then recreate it on the
# freshly-pulled image. Never interrupts a running job. If it stays busy past
# IMAGE_DRAIN_TIMEOUT, leave it on the old image — the next cycle retries.
drain_and_recreate() {
  local c="$1" waited=0 limit all_names drained_id
  limit="${IMAGE_DRAIN_TIMEOUT:-3600}"
  drained_id="$(docker inspect -f '{{.Id}}' "$c" 2>/dev/null)" || drained_id=""
  # Wait for the runner to finish its job WITHOUT holding the fleet lock across the
  # (up to IMAGE_DRAIN_TIMEOUT — hours) idle-wait. fd 8 is the fleet mutex, held by our
  # with_fleet_lock caller; we hand it back during each sleep and re-take it only to
  # mutate, so the operator's Stop/Scale/Recycle (and daemon ticks) aren't starved for
  # the whole drain — and Stop can actually abort a runaway rollover.
  while runner_busy "$c"; do
    if [ "$limit" -gt 0 ] && [ "$waited" -ge "$limit" ]; then
      log "image-update: $c still busy after ${limit}s — leaving on old image this cycle"
      return 1
    fi
    crf_lock_release_begin
    flock -u 8 2>/dev/null                 # release the fleet lock while idle-waiting
    sleep 15; waited=$((waited+15))
    flock -w 20 8 2>/dev/null || { log "image-update: fleet busy elsewhere — deferring $c to next cycle"; return 1; }
    crf_lock_release_end
    # Another action may have changed provider settings or removed a credential
    # while this drain deliberately released fleet.lock. Resume only from the
    # snapshot that exists after the lock was reacquired.
    reload_locked_snapshot || return 1
  done
  # Re-holding the lock here. If the runner vanished while we were unlocked (the
  # operator hit Stop/Recycle mid-drain), do NOT recreate it — never resurrect a
  # runner the operator just removed.
  all_names="$(docker ps -a --format '{{.Names}}')" \
    || { err "image-update: could not enumerate Docker containers after reacquiring the fleet lock"; return 1; }
  grep -qx "$c" <<< "$all_names" \
    || { log "image-update: $c no longer present — skipping recreate"; return 0; }
  # A single-use runner exits when its job ends, and the lifecycle daemon can
  # replace it while this drain sleeps. The replacement is already on the
  # current image and may have a job, so it must not be recycled again.
  if [ -n "$drained_id" ]; then
    local current_id
    current_id="$(docker inspect -f '{{.Id}}' "$c" 2>/dev/null)" \
      || { log "image-update: could not inspect $c after its drain — deferring it to the next cycle"; return 1; }
    if [ "$current_id" != "$drained_id" ]; then
      log "image-update: $c was replaced while it drained — skipping recreate"
      return 0
    fi
  fi
  if growth_gate_enabled && [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" != true ]; then
    local index="${c##*-}"
    growth_gate_admit_slot "$c" "$index" \
      || { log "image-update: $c is stopped and growth backpressure withholds its restart — deferring"; return 1; }
  fi
  log "image-update: $c idle -> validating and recycling onto the current provider image"
  if ! cmd_recycle "$c" >/dev/null; then
    log "image-update: validated recycle of $c failed; existing capacity was preserved when possible"
    return 1
  fi
}

# Roll the whole fleet onto the new image, one runner at a time so capacity stays
# up while each drains. Re-reads managed_names each loop (recreated names persist).
imageupdate_rollover() {
  local retry_only="${1:-false}" c names failed=0 pending_tmp final_count
  pending_tmp="$(mktemp "${IMAGEUPDATE_PENDING}.XXXXXX" 2>/dev/null)" \
    || { err "image-update: cannot create rollover retry state"; return 1; }
  if [ "$retry_only" = true ]; then
    names="$([ -f "$IMAGEUPDATE_PENDING" ] && cat "$IMAGEUPDATE_PENDING")"
  else
    if ! names="$(managed_names)"; then
      rm -f "$pending_tmp"
      err "image-update: could not enumerate the managed fleet before rollover"
      return 1
    fi
  fi
  for c in $names; do
    [ -n "$c" ] || continue
    # A manual Stop/Recycle may have removed a previously pending slot. Do not
    # resurrect it merely because an older image-update pass recorded its name.
    docker inspect "$c" >/dev/null 2>&1 || continue
    # A runner of a removed pool has no pool to be recreated in. Reconcile
    # retires it, so it must not halt the roll for the slots after it.
    runner_pool_retired "$c" && continue
    if [ "$failed" -ne 0 ]; then
      # Stop at the first unsafe slot. Preserve every unattempted name so this
      # pass cannot drain the rest of the fleet after one fail-closed recycle.
      printf '%s\n' "$c" >> "$pending_tmp"
      continue
    fi
    if ! drain_and_recreate "$c"; then
      printf '%s\n' "$c" >> "$pending_tmp"
      failed=1
    fi
  done
  if [ -s "$pending_tmp" ]; then
    if ! mv "$pending_tmp" "$IMAGEUPDATE_PENDING"; then
      rm -f "$pending_tmp"
      err "image-update: could not publish rollover retry state"
      return 1
    fi
    log "image-update: rollover incomplete; $(grep -c . "$IMAGEUPDATE_PENDING") slot(s) will retry next cycle"
  else
    final_count="$(current_count)" || {
      rm -f "$pending_tmp"
      err "image-update: rollover finished but the managed fleet could not be verified"
      return 1
    }
    rm -f "$pending_tmp" "$IMAGEUPDATE_PENDING"
    log "image-update: rollover complete ($final_count runner(s) on $(effective_image))"
  fi
  return "$failed"
}

# One update evaluation. A digest change starts a full roll; any slot that could
# not drain or replace is persisted by name and retried on later ticks even though
# the local image tag has already advanced and a subsequent pull is unchanged.
# A fleet already running a superseded image rolls too, even when this tick's own
# pull was a no-op because the new image was already in the local store.
imageupdate_tick() {
  [ "$IMAGE_AUTOUPDATE" = "true" ] || return 0
  if imageupdate_pull; then
    log "image-update: a provider runtime/job image changed -> draining + recreating fleet"
    imageupdate_rollover false
  elif [ -s "$IMAGEUPDATE_PENDING" ]; then
    log "image-update: retrying the slots left on an older provider image"
    imageupdate_rollover true
  elif runner_image_drift; then
    log "image-update: runners are on a superseded image -> draining + recreating fleet"
    imageupdate_rollover false
  fi
}

# long-running loop; re-reads config each tick so UI changes apply live
imageupdate_daemon() {
  { exec 8>&- 7>&- 9>&-; } 2>/dev/null || true   # disown inherited lock fds (see autoscale_daemon)
  log "image-update daemon up (every ${IMAGE_AUTOUPDATE_INTERVAL}s, drain-timeout ${IMAGE_DRAIN_TIMEOUT}s)"
  while true; do
    load_cfg
    reload_secret_files
    [ "$IMAGE_AUTOUPDATE" = "true" ] || { log "image auto-update disabled -> daemon exit"; rm -f "$IMAGEUPDATE_PID"; break; }
    with_fleet_lock try imageupdate_tick
    sleep "${IMAGE_AUTOUPDATE_INTERVAL:-1800}"
  done
}

imageupdate_start() {
  [ "$IMAGE_AUTOUPDATE" = "true" ] || return 0
  imageupdate_stop || return 1
  nohup "$0" imageupdate-daemon >>"${RUNDIR}/imageupdate.log" 2>&1 &
  echo $! > "$IMAGEUPDATE_PID"
  log "image-update daemon started (pid $(cat "$IMAGEUPDATE_PID"))"
}
imageupdate_stop() {
  stop_worker_group "image-update" "$IMAGEUPDATE_PID" '[r]unner-farm.sh imageupdate-daemon'
}
imageupdate_status() {
  if [ -f "$IMAGEUPDATE_PID" ] && kill -0 "$(cat "$IMAGEUPDATE_PID" 2>/dev/null)" 2>/dev/null; then
    echo "running (pid $(cat "$IMAGEUPDATE_PID"))"
  else echo "stopped"; fi
}

# Inspect CACHE_ROOT and describe any problem that would break the fleet (empty
# output = OK). Split out from check_cache_root so the settings page can surface
# the SAME problems live, before the user clicks Start. Two classes:
#   - root filesystem (rootfs/tmpfs/overlay): RAM-backed, lost on reboot.
#   - FUSE user share (/mnt/user, fuse.shfs) while DinD is on: each runner's
#     Docker data root lands here, and overlay2 cannot run on FUSE, so buildx
#     and 'services:' jobs die with "mount overlay ... invalid argument".
cache_root_problem() {
  local root probe resolved line fstype target
  # A valid cache leaf need not exist before the first Start/Validate. Resolve
  # the guarded path first, then ask df about its nearest existing ancestor.
  # Using the canonical path (and canonicalizing the ancestor again) means an
  # existing symlink cannot redirect this probe outside the safe root between
  # the shape check and df. If the configured pool is not mounted yet, the walk
  # reaches /mnt and df reports rootfs, so the existing hard failure is retained.
  root="$(crf_safe_cache_root 2>/dev/null)" || {
    echo "CACHE_ROOT ($CACHE_ROOT) is unsafe — point it at a dedicated subdirectory under /mnt/<pool>."
    return
  }
  probe="$root"
  while [ ! -e "$probe" ] && [ "$probe" != "/" ]; do
    probe="${probe%/*}"
    [ -n "$probe" ] || probe="/"
  done
  resolved="$(realpath -e -- "$probe" 2>/dev/null)" || {
    echo "CACHE_ROOT ($CACHE_ROOT) could not be resolved to a stable existing pool path."
    return
  }
  case "$root" in
    "$resolved"|"$resolved"/*) probe="$resolved" ;;
    *)
      echo "CACHE_ROOT ($CACHE_ROOT) changed while it was being checked; retry after verifying the path."
      return ;;
  esac
  line=$(df -PT -- "$probe" 2>/dev/null | awk 'NR==2')
  fstype=$(echo "$line" | awk '{print $2}')
  target=$(echo "$line" | awk '{print $NF}')
  case "$fstype" in
    rootfs|tmpfs|overlay|"")
      echo "CACHE_ROOT ($CACHE_ROOT) is on '${fstype:-unknown}' — the root filesystem, not a pool. Caches would fill RAM and vanish on reboot. Point it at a pool dataset, e.g. /mnt/<pool>/github-runner."
      return ;;
  esac
  [ "$target" = "/" ] && { echo "CACHE_ROOT ($CACHE_ROOT) resolves to '/'. Point it at a pool dataset, e.g. /mnt/<pool>/github-runner."; return; }
  if [ "$DIND" = "true" ]; then
    case "$fstype" in
      fuse.shfs|fuse*)
        echo "CACHE_ROOT ($CACHE_ROOT) is a /mnt/user share (FUSE/$fstype). With Docker-in-Docker on, each runner's Docker data root lives here and overlay2 cannot run on FUSE — buildx and 'services:' jobs fail with \"mount overlay ... invalid argument\". Point CACHE_ROOT at a pool dataset (e.g. /mnt/<pool>/github-runner), not /mnt/user/..."
        return ;;
    esac
  fi
}

# Hard guard before provisioning (start/scale/validate/boot): print the problem
# and fail. cache_root_problem() carries the detail and remediation.
check_cache_root() {
  # Location guard FIRST: CACHE_ROOT must resolve under /mnt/<pool> and not a system
  # dir or share root. This gates the mkdir/chown -R (ensure_dirs) and the bind mount
  # into every runner (build_args), so a value like /boot or /mnt/user/... — which
  # passes the fs-type check below — is rejected here before it can chown the flash
  # or expose a host path (and the PAT) to untrusted workflow code.
  crf_safe_cache_root >/dev/null 2>&1 || { err "CACHE_ROOT ($CACHE_ROOT) is unsafe — point it at a pool dataset under /mnt/<pool>, not a share root or system dir"; return 1; }
  local p; p="$(cache_root_problem)"
  [ -z "$p" ] && return 0
  err "$p"
  return 1
}

# ---- host-side GitHub runner tokens ----------------------------------------
# The long-lived PAT must NEVER enter a runner container: a job step could read
# it straight out of its own environment (`printenv ACCESS_TOKEN`), and a repo/org
# PAT is far more powerful than the per-job GITHUB_TOKEN. So we keep the PAT here
# on the host (where it already lives) and hand each container only a short-lived
# (~1h), single-purpose runner REGISTRATION token. The base image (myoung34) uses
# RUNNER_TOKEN directly when set and only falls back to minting from ACCESS_TOKEN
# when RUNNER_TOKEN is absent — so passing the token and omitting the PAT works.

# Thin GitHub REST helper: gh_api METHOD PATH -> response body on stdout (empty on
# failure). Requires ACCESS_TOKEN. Used for the token + deregistration calls below.
# GitLab API telemetry is deliberately separate from the reusable runner
# authentication token. The optional read_api token never enters a container or
# argv: like the GitHub PAT, curl reads its header from stdin. Callers use this
# only for the operator-configured GITLAB_PROJECTS list; runner polling itself
# works without it.
# Capture both body and response headers. GitLab's pagination X-Total header is
# the only efficient way to count all pending jobs without downloading an
# arbitrary number of pages.
# RFC 3986 percent encoding for GitLab project paths. Implemented locally so
# the runtime does not depend on jq/Python/PHP being available in PATH.
urlencode() {
  local LC_ALL=C s="$1" out="" c hex
  while [ -n "$s" ]; do
    c="${s:0:1}"; s="${s:1}"
    case "$c" in
      [A-Za-z0-9.~_-]) out+="$c" ;;
      *) printf -v hex '%02X' "'$c"; out+="%$hex" ;;
    esac
  done
  printf '%s' "$out"
}

# Mint a runner registration token for a scope. $1 = "org:<name>" or
# "repo:<owner/repo>". Echoes the token (empty on failure). GitHub's
# registration-token endpoint returns {"token":"...","expires_at":"..."}.
# Deregister a runner from GitHub host-side, by name, using the PAT. This replaces
# the base image's in-container SIGTERM deregister (we disable it via
# DISABLE_AUTOMATIC_DEREGISTRATION) — that path re-mints from ACCESS_TOKEN and so
# required the PAT inside the container. Doing it here is both safer (PAT stays on
# the host) and more robust (runs even when the container is hard-killed).
# Best-effort: a busy runner can't be deleted (GitHub 422) and a leftover offline
# entry is harmless — the next Start re-registers the same name with --replace.
deregister_runner_api() {
  local c="$1" provider
  provider="$(container_provider "$c")"
  "${provider}_deregister_runner_api" "$c"
}

# Fetch one GitHub REST endpoint for EVERY repo in GH_REPOS concurrently, writing each
# repo's raw response body to "$outdir/<n>" (n = 1-based position of the non-empty repo
# in GH_REPOS). The three background refreshers (queued, stats, public-repo) each sweep
# every target repo; doing it serially made refresh latency scale with repo count
# (N x per-call round-trip). Fan-out is chunked — drain every $maxpar — so a large repo
# list can't spawn hundreds of simultaneous curls or trip GitHub's concurrent-request
# secondary limit. Callers re-walk GH_REPOS with the SAME skip-empty rule so file <n>
# lines up with the right repo. Requires $ACCESS_TOKEN in scope.
# The single biggest footgun: pointing privileged runners at a PUBLIC repo. A
# fork PR on a public repo runs attacker-controlled code, and here that code runs
# in a --privileged DinD container (or with the host docker.sock mounted) — i.e.
# root on the Unraid box. This asks GitHub, using the PAT, whether any repo-scope
# target is public while privileged, and returns a warning describing it (empty
# = nothing to warn about). It WARNS, never blocks — an operator who knows what
# they're doing (e.g. an internal-only public repo) isn't trapped. Only relevant
# for repo scope; org scope should use a runner group restricted to private repos.
# Result is cached with a TTL (SECURITY_TTL) so the UI's 5s status poll doesn't
# hit the GitHub API on every refresh.
security_cache_get() {
  [ -f "$SECURITY_CACHE" ] || return 1
  local age first
  age=$(( $(date +%s) - $(stat -c %Y "$SECURITY_CACHE" 2>/dev/null || echo 0) ))
  [ "$age" -ge 0 ] && [ "$age" -lt "$SECURITY_TTL" ] || return 1
  first="$(head -1 "$SECURITY_CACHE" 2>/dev/null)"
  case "$first" in
    github|gitlab) [ "$first" = "$CI_PROVIDER" ] || return 1; tail -n +2 "$SECURITY_CACHE" ;;
    *) [ "$CI_PROVIDER" = github ] || return 1; cat "$SECURITY_CACHE" ;; # pre-provider cache
  esac
}

security_cache_put() {
  { printf '%s\n' "$CI_PROVIDER"; printf '%s' "$1"; } > "$SECURITY_CACHE" 2>/dev/null || true
}

public_repo_problem() {
  provider_public_problem
}

# docker login on the HOST so it can pull a private runner IMAGE (e.g. a private
# GHCR image). No-op unless server+username+token are all configured.
registry_login() {
  if [ "$IMAGE_SOURCE" != remote ] || [ -z "$REGISTRY_SERVER" ]; then
    rm -f "$HOST_DOCKER_CONFIG/config.json" 2>/dev/null || true
    return 0
  fi
  local user="$REGISTRY_USERNAME" pass="$REGISTRY_TOKEN"
  provider_registry_credentials
  mkdir -p "$HOST_DOCKER_CONFIG" || return 1
  chmod 700 "$HOST_DOCKER_CONFIG" 2>/dev/null || true
  if [ -z "$user" ] || [ -z "$pass" ]; then
    rm -f "$HOST_DOCKER_CONFIG/config.json" 2>/dev/null || true
    return 0
  fi
  if printf '%s' "$pass" | docker --config "$HOST_DOCKER_CONFIG" login -u "$user" --password-stdin -- "$REGISTRY_SERVER" >/dev/null 2>&1; then
    chmod 600 "$HOST_DOCKER_CONFIG/config.json" 2>/dev/null || true
    log "registry: logged in to $REGISTRY_SERVER as $user"
  else
    # Never retain the previously working credential after a failed rotation;
    # later pulls must fail closed instead of silently using stale cached auth.
    rm -f "$HOST_DOCKER_CONFIG/config.json" 2>/dev/null || true
    err "registry: docker login to $REGISTRY_SERVER failed (check server/username/token; GHCR needs read:packages on the PAT)"
    return 1
  fi
}

# 0 when $1 is a digest reference (repo@sha256:<64 hex>) and the host already
# holds that exact image.
image_digest_present() {
  [[ "$1" =~ @sha256:[0-9a-f]{64}$ ]] && image_ref_is_safe "$1" || return 1
  docker image inspect "$1" >/dev/null 2>&1
}

host_docker_pull() {
  mkdir -p "$HOST_DOCKER_CONFIG" || return 1
  chmod 700 "$HOST_DOCKER_CONFIG" 2>/dev/null || true
  docker --config "$HOST_DOCKER_CONFIG" pull -- "$1"
}

ensure_dirs() {
  mkdir -p "$CACHE_ROOT/work"
  local m dir
  for m in $CACHE_MOUNTS; do
    [ -n "$m" ] || continue
    dir="$(crf_safe_mount_subdir "${m%%:*}")" || { err "skipping unsafe cache mount '${m%%:*}' — it escapes CACHE_ROOT"; continue; }
    # Only ever chown -R a cache dir WE create here. A pre-existing dir is left
    # untouched: we never recurse ownership into a tree we didn't make — on a shared
    # cache root that could be the operator's own data whose name happens to collide
    # with a cache mount (e.g. a 'docker'/'npm' dir already on the pool). When runners
    # are non-root, a freshly created (empty) dir is handed to RUNNER_UID:RUNNER_GID so
    # the 'runner' user can populate it. (Re-owning an existing cache after a
    # RUN_AS_ROOT flip is a one-time 'prune-cache', not a silent chown -R of live data.)
    [ -d "$dir" ] && continue
    mkdir -p "$dir" || { err "could not create cache dir '$dir'"; continue; }
    [ "$RUN_AS_ROOT" != "true" ] && chown -R "$RUNNER_UID:$RUNNER_GID" "$dir" 2>/dev/null || true
  done
  write_dind_config
}

# Dedicated user-defined bridge for the fleet (created when NETWORK_ISOLATION is
# on). Docker isolates user-defined bridges from each other, so runners here can't
# reach your OTHER Unraid containers. Docker auto-allocates the subnet; strict mode
# reads it back for the egress rules. No-op (and never created) when isolation=off.
network_owned() {
  [ "$(docker network inspect -f '{{ index .Labels "net.unraid.ci-runner-farm" }}' "$1" 2>/dev/null)" = 1 ]
}

controller_runner_bridge_ready() {
  if firewall_unmanaged && [ "$NETWORK_ISOLATION" = isolate ]; then
    ensure_network
  fi
}

ensure_network() {
  [ "$NETWORK_ISOLATION" = "off" ] && return 0
  local -a network=(docker network)
  if firewall_unmanaged; then network=(timeout --kill-after=1 5 docker network); fi
  if "${network[@]}" inspect "$RUNNER_NETWORK" >/dev/null 2>&1; then
    if firewall_unmanaged; then
      local actual
      if actual="$("${network[@]}" inspect --format \
        '{{.Driver}}|{{index .Labels "net.unraid.ci-runner-farm"}}' "$RUNNER_NETWORK")" \
        && [ "$actual" = 'bridge|1' ]; then
        return 0
      fi
      err "dedicated runner networking requires an owned Docker bridge: $RUNNER_NETWORK"
      return 1
    fi
    if network_owned "$RUNNER_NETWORK"; then
      return 0
    fi
    if [ "$NETWORK_ISOLATION" = strict ]; then
      err "strict isolation refuses unowned pre-existing network $RUNNER_NETWORK; remove/rename the collision or select an owned runner network"
      return 1
    fi
    log "warning: using pre-existing unowned network $RUNNER_NETWORK; it will be preserved on Stop"
    return 0
  fi
  log "creating isolated runner network $RUNNER_NETWORK"
  # Label our networks so they're identifiable as plugin-created. (RUNNER_NETWORK
  # defaults to the plugin-specific 'ci-runner-net'; a foreign network deliberately
  # pointed at by a hand-edited RUNNER_NETWORK is not verified here to preserve
  # upgrade compatibility with pre-label networks — see docs on isolation caveats.)
  "${network[@]}" create --driver bridge --label net.unraid.ci-runner-farm=1 "$RUNNER_NETWORK" >/dev/null \
    || { err "could not create network $RUNNER_NETWORK"; return 1; }
}

# A failed bring-up can leave a runner-network endpoint without its container.
# Docker then refuses every later start under that name, including a recreated
# slot. Docker keys such an endpoint "ep-<id>" instead of a container ID. Remove
# it by name only while no container holds that name: with a container present,
# a forced disconnect would detach that container instead. Callers hold fleet.lock.
clear_dangling_endpoint() {
  local name="$1" names endpoints key endpoint dangling=false
  [ "$NETWORK_ISOLATION" != off ] || return 0
  names="$(docker ps -a --format '{{.Names}}')" \
    || { err "could not enumerate containers before creating $name"; return 1; }
  grep -Fxq -- "$name" <<< "${names//,/$'\n'}" && return 0
  endpoints="$(docker network inspect -f '{{range $key, $endpoint := .Containers}}{{$key}}|{{$endpoint.Name}}{{println}}{{end}}' "$RUNNER_NETWORK")" \
    || { err "could not inspect $RUNNER_NETWORK endpoints before creating $name"; return 1; }
  while IFS='|' read -r key endpoint; do
    [ "$endpoint" = "$name" ] || continue
    case "$key" in
      ep-*) dangling=true ;;
      *) return 0 ;;  # A container still owns this endpoint.
    esac
  done <<< "$endpoints"
  [ "$dangling" = true ] || return 0
  log "removing dangling $RUNNER_NETWORK endpoint left by a previous $name"
  docker network disconnect -f "$RUNNER_NETWORK" "$name" >/dev/null \
    || { err "could not remove the dangling $RUNNER_NETWORK endpoint for $name"; return 1; }
}

# Does container $1 sit on the network the CURRENT isolation mode expects? Used to
# detect a mid-flight NETWORK_ISOLATION change (off <-> isolate/strict) so the mirror
# and runners left on the old network get recreated on Start. off => default 'bridge';
# isolate/strict => the dedicated $RUNNER_NETWORK.
on_expected_network() {
  local nets; nets=" $(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$1" 2>/dev/null) "
  if [ "$NETWORK_ISOLATION" = "off" ]; then
    echo "$nets" | grep -q " bridge "
  else
    echo "$nets" | grep -q " $RUNNER_NETWORK "
  fi
}

# Shared pull-through registry mirror so all DinD runners reuse pulled images
# (docker.io) from one cache on the pool instead of each pulling cold. When network
# isolation is on the mirror joins the dedicated bridge and runners reach it by name
# ($MIRROR_NAME:5000) over that bridge — so it keeps working even in strict mode,
# where host access is blocked. Otherwise it's published on the host ($MIRROR_PORT)
# and reached via host.docker.internal (the legacy path).
mirror_labelled_id() {
  local id="$1"
  [ -n "$id" ] \
    && [ "$(docker inspect -f '{{ index .Config.Labels "net.unraid.ci-runner-farm.resource" }}' "$id" 2>/dev/null)" = true ] \
    && [ "$(docker inspect -f '{{ index .Config.Labels "net.unraid.ci-runner-farm.role" }}' "$id" 2>/dev/null)" = mirror ]
}

# v1.8 and earlier created this plugin-specific mirror without ownership labels.
# Keep upgrades working, but recognize that legacy object only by a complete
# immutable provenance tuple: exact name, official image/config, and the exact
# plugin cache bind source. A merely colliding name never authorizes deletion.
mirror_legacy_owned_id() {
  local id="$1" name image source expected env
  [ -n "$id" ] || return 1
  name="$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null)" || return 1
  image="$(docker inspect -f '{{.Config.Image}}' "$id" 2>/dev/null)" || return 1
  source="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/registry"}}{{.Source}}{{end}}{{end}}' "$id" 2>/dev/null)" || return 1
  env="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$id" 2>/dev/null)" || return 1
  expected="$CACHE_ROOT/registry-mirror"
  [ "$name" = "/$MIRROR_NAME" ] \
    && [ "$image" = registry:2 ] \
    && [ "$source" = "$expected" ] \
    && grep -qx 'REGISTRY_PROXY_REMOTEURL=https://registry-1.docker.io' <<< "$env"
}

mirror_owned_id() {
  mirror_labelled_id "$1" || mirror_legacy_owned_id "$1"
}

mirror_resolve_owned_id() {
  local id
  id="$(docker inspect -f '{{.Id}}' "$MIRROR_NAME" 2>/dev/null)" || return 1
  controller_verify_cache_owner "$id" "$MIRROR_NAME" || return 1
  mirror_owned_id "$id" || {
    err "refusing fixed-name collision: $MIRROR_NAME is not owned by CI Runner Farm"
    return 1
  }
  if ! mirror_labelled_id "$id"; then
    log "recognized legacy CI Runner Farm mirror by its exact image/cache provenance; it will be recreated with ownership labels on the next mirror refresh" >&2
  fi
  printf '%s\n' "$id"
}

# Delete the immutable object we inspected, never a name that another actor could
# reuse between the ownership check and Docker rm.
mirror_remove_owned() {
  local id
  if ! docker inspect "$MIRROR_NAME" >/dev/null 2>&1; then return 0; fi
  id="$(mirror_resolve_owned_id)" || return 1
  docker rm -f "$id" >/dev/null 2>&1 \
    || { err "could not remove owned shared image cache $MIRROR_NAME"; return 1; }
  if docker inspect "$id" >/dev/null 2>&1; then
    err "owned shared image cache $MIRROR_NAME still exists after removal"
    return 1
  fi
}

ensure_mirror() {
  [ "$SHARED_IMAGE_CACHE" = "true" ] && [ "$DIND" = "true" ] || return 0
  mkdir -p "$CACHE_ROOT/registry-mirror" \
    || { err "could not create shared image cache directory under $CACHE_ROOT"; return 1; }
  local existing_id=""
  if docker inspect "$MIRROR_NAME" >/dev/null 2>&1; then
    existing_id="$(mirror_resolve_owned_id)" || return 1
  fi
  # If the mirror is up but on the wrong network for the current mode (operator
  # switched NETWORK_ISOLATION without a full Stop/Start), drop it so it's recreated
  # below on the right network — otherwise runners can't reach it by name and strict's
  # firewall keys off its stale IP. Its cache is on the pool volume, so this is cheap.
  if [ -n "$existing_id" ] && ! on_expected_network "$existing_id"; then
    log "network mode changed -> recreating shared image cache ($MIRROR_NAME)"
    mirror_remove_owned || return 1
    existing_id=""
  fi
  if ! docker ps --format '{{.Names}}' | grep -qx "$MIRROR_NAME"; then
    if [ -n "$existing_id" ]; then
      mirror_remove_owned || return 1
      existing_id=""
    fi
    local netargs=()
    if [ "$NETWORK_ISOLATION" != "off" ]; then
      ensure_network || return 1
      netargs=( --network "$RUNNER_NETWORK" )
      log "starting shared image cache ($MIRROR_NAME) on $RUNNER_NETWORK"
    else
      # Bind the published mirror to the docker0 bridge gateway (where runners reach
      # it via host.docker.internal:host-gateway) instead of 0.0.0.0 — so it is NOT an
      # open, unauthenticated Docker Hub proxy exposed to the LAN/WAN. Fall back to
      # localhost if the gateway can't be resolved (safe: the mirror is only a cache,
      # so an unreachable one just means direct pulls — never a wildcard bind).
      local gwip; gwip="$(docker network inspect bridge -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null)"
      netargs=( -p "${gwip:-127.0.0.1}:${MIRROR_PORT}:5000" )
      # Pre-flight: a wildcard 0.0.0.0:PORT held by ANY other container/process blocks
      # the publish on every interface (Docker's allocator treats the port as globally
      # taken), so give an actionable error up front instead of a doomed docker run.
      if command -v ss >/dev/null 2>&1 && ss -ltnH 2>/dev/null | awk -v port="$MIRROR_PORT" '$4 ~ ("[:.]" port "$") { found = 1 } END { exit !found }'; then
        err "shared image cache: host port ${MIRROR_PORT} is already in use by another service — set MIRROR_PORT to a free port in /boot/config/plugins/ci-runner-farm/ci-runner-farm.cfg, then Restart the fleet"
        return 1
      fi
      log "starting shared image cache ($MIRROR_NAME) on ${gwip:-127.0.0.1}:$MIRROR_PORT"
    fi
    # Capture the real docker error (don't swallow it): "port is already allocated",
    # an image-pull failure, etc. were otherwise lost, leaving only a generic message.
    local mout
    if ! mout="$(docker run -d --restart=unless-stopped --name "$MIRROR_NAME" \
        --label net.unraid.ci-runner-farm.resource=true \
        --label net.unraid.ci-runner-farm.role=mirror \
        "${netargs[@]}" \
        -v "$CACHE_ROOT/registry-mirror:/var/lib/registry" \
        -e REGISTRY_PROXY_REMOTEURL="https://registry-1.docker.io" \
        registry:2 2>&1)"; then
      err "could not start $MIRROR_NAME: ${mout##*: }"
      # A failed run can leave a Created residue. The labels above make that
      # residue safe to clear through the same immutable-ID ownership check.
      mirror_remove_owned >/dev/null 2>&1 || true
      return 1
    fi
  fi
}

# daemon.json the inner dockerd of each DinD runner uses. Pins
# storage-driver=overlay2 — on a pool-backed data root the auto-detector may
# pick the zfs/btrfs driver and fail to start a fresh daemon, whereas overlay2
# runs on any of them (this matches how the Unraid host's own docker is set up).
# Adds the shared pull-through mirror when that's enabled.
write_dind_config() {
  [ "$DIND" = "true" ] || return 0
  local mirror="" ep
  if [ "$SHARED_IMAGE_CACHE" = "true" ]; then
    # Isolated: reach the mirror by container name over the dedicated bridge (works
    # in strict mode, where host access is blocked). Legacy: via the published host
    # port. The inner dockerd shares the runner's netns, so Docker DNS resolves the
    # name for it.
    if [ "$NETWORK_ISOLATION" != "off" ]; then ep="${MIRROR_NAME}:5000"; else ep="host.docker.internal:${MIRROR_PORT}"; fi
    mirror=$(printf ',"registry-mirrors":["http://%s"],"insecure-registries":["%s"]' "$ep" "$ep")
  fi
  printf '{"storage-driver":"overlay2"%s}\n' "$mirror" > "$CACHE_ROOT/dind-daemon.json"
}

# --- strict-mode egress firewall (DOCKER-USER) ------------------------------
# strict isolation blocks runners from reaching the Unraid host and your LAN while
# still allowing the internet (GitHub, package registries) and the shared mirror.
# We drive Docker's DOCKER-USER chain (the supported hook for user rules on
# forwarded container traffic). Rules are scoped to the runner network's subnet, so
# nothing else on the box is affected. Strict means fail closed: inability to
# inspect or install any required rule aborts Start/reconcile before a manager is
# allowed to accept work.

# Remove every rule we previously added (matched by our comment tag), highest line
# number first so deletes don't renumber out from under us. Covers the scoped
# FORWARD hooks, DOCKER-USER policy, and INPUT rules for the host's own IPs.
# Idempotent.
# The containerized controller (CRF_FIREWALL=unmanaged) has no permission to change
# host firewall rules. It never installs any, so there is nothing to clear, and
# strict isolation is refused instead of silently running unrestricted.
firewall_unmanaged() { [ "${CRF_FIREWALL:-managed}" = unmanaged ]; }
firewall_unmanaged_strict_error() {
  err "strict isolation needs host firewall access, which this controller does not have; use NETWORK_ISOLATION=off or isolate"
}

firewall_clear() {
  firewall_unmanaged && return 0
  command -v iptables >/dev/null 2>&1 || return 0
  local chain n listing failed=0
  for chain in FORWARD DOCKER-USER INPUT; do
    if ! listing="$(iptables -w -L "$chain" --line-numbers -n 2>/dev/null)"; then
      err "could not enumerate $chain while removing CI Runner Farm firewall rules"
      failed=1
      continue
    fi
    for n in $(printf '%s\n' "$listing" \
               | awk -v t="$FW_TAG" 'index($0,t){print $1}' | sort -rn); do
      if ! iptables -w -D "$chain" "$n" 2>/dev/null; then
        err "could not remove CI Runner Farm firewall rule $chain line $n"
        failed=1
      fi
    done
  done
  return "$failed"
}

# Idempotently add one rule at the head of a chain. `iptables -C` distinguishes
# an already-present rule from one that needs insertion; a failed insertion is a
# hard error in strict mode even if a later rule would happen to succeed.
firewall_ensure_rule() {
  local chain="$1"; shift
  if iptables -w -C "$chain" "$@" >/dev/null 2>&1; then
    return 0
  fi
  if ! iptables -w -I "$chain" 1 "$@" >/dev/null 2>&1; then
    err "strict isolation: could not install required $chain firewall rule"
    return 1
  fi
}

firewall_delete_exact_rule() {
  local chain="$1"; shift
  if ! iptables -w -D "$chain" "$@" >/dev/null 2>&1; then
    err "strict isolation: could not retire temporary $chain fail-closed guard"
    return 1
  fi
}

# Insert an ordered rule while building an authoritative policy from scratch.
firewall_insert_rule() {
  local chain="$1" position="$2"; shift 2
  if ! iptables -w -I "$chain" "$position" "$@" >/dev/null 2>&1; then
    err "strict isolation: could not install required $chain firewall rule at position $position"
    return 1
  fi
}

# VPNs can place an accepting FORWARD hook before Docker's DOCKER-USER hook.
# Consult the existing policy first, only for subnets protected by our rules.
# Include preserved old subnets while busy runners drain. Keep other owners'
# relative order and retain superseded hooks until empty-fleet firewall_clear.
firewall_ensure_forward_hooks() {
  local policy subnets subnet forward leading
  if ! policy="$(iptables -w -S DOCKER-USER 2>/dev/null)"; then
    err "strict isolation: could not inspect runner forwarding policy"
    return 1
  fi
  subnets="$(printf '%s\n' "$policy" | awk -v tag="$FW_TAG:" \
    '$1=="-A" && $2=="DOCKER-USER" && $3=="-s" && index($0,tag) {print $4}' | sort -u)"
  [ -n "$subnets" ] || { err "strict isolation: no protected runner subnet"; return 1; }
  for subnet in $subnets; do
    if ! forward="$(iptables -w -S FORWARD 2>/dev/null)"; then
      err "strict isolation: could not inspect forwarding hook order"
      return 1
    fi
    # Only our exact source-scoped jumps may precede this subnet's hook.
    # A foreign jump/ACCEPT ahead of it requires promotion, even if -C finds it.
    leading="$(printf '%s\n' "$forward" | awk -v tag="$FW_TAG:forward" '
      $1!="-A" {next}
      {gsub(/"/, "")}
      NF==10 && $2=="FORWARD" && $3=="-s" && $5=="-m" && $6=="comment" &&
        $7=="--comment" && $8==tag && $9=="-j" && $10=="DOCKER-USER" {print $4; next}
      {exit}')"
    if grep -Fxq -- "$subnet" <<< "$leading" &&
       iptables -w -C FORWARD -s "$subnet" -m comment --comment "$FW_TAG:forward" \
         -j DOCKER-USER >/dev/null 2>&1; then
      continue
    fi
    firewall_insert_rule FORWARD 1 -s "$subnet" -m comment --comment "$FW_TAG:forward" \
      -j DOCKER-USER || return 1
  done
}

# Resolve the explicitly configured CI and artifact endpoints that may
# legitimately live on a private/LAN address. Strict mode otherwise drops every
# RFC1918/CGNAT destination. Output is "IPv4 port label" and is consumed only as
# validated iptables arguments; arbitrary URLs never reach the shell command.
configured_strict_endpoints() {
  local kind spec hostport host port ip
  for kind in provider registry artifact; do
    if [ "$kind" = provider ]; then
      spec="$(provider_strict_endpoint)"; [ -n "$spec" ] || continue
      spec="${spec#https://}"; port=443; kind="$CI_PROVIDER"
    elif [ "$kind" = artifact ]; then
      [ -n "$ARTIFACT_ENDPOINT" ] || continue
      # This is a service origin, never credentials, a CIDR or a URL path.
      [[ "$ARTIFACT_ENDPOINT" =~ ^https?://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?/?$ ]] || continue
      spec="$ARTIFACT_ENDPOINT"
      case "$spec" in http://*) port=80 ;; *) port=443 ;; esac
      spec="${spec#https://}"; spec="${spec#http://}"
    else
      # GitLab jobs/services may override a built-in default image, so their
      # explicitly configured registry still needs its narrow LAN exception.
      # Preserve GitHub's historical remote-default-only registry behavior.
      [ -n "$REGISTRY_SERVER" ] \
        && { [ "$CI_PROVIDER" = gitlab ] || [ "$IMAGE_SOURCE" = remote ]; } \
        || continue
      spec="$REGISTRY_SERVER"
      case "$spec" in http://*) port=80 ;; *) port=443 ;; esac
      spec="${spec#https://}"; spec="${spec#http://}"
    fi
    hostport="${spec%%/*}"; host="$hostport"
    # IPv4/hostname endpoints cover Unraid's iptables-based strict mode. IPv6
    # destinations are outside this plugin's existing IPv4 firewall contract.
    case "$hostport" in
      *:*:*) continue ;;
      *:*) host="${hostport%:*}"; port="${hostport##*:}" ;;
    esac
    printf '%s' "$host" | grep -qE '^[A-Za-z0-9][A-Za-z0-9.-]*$' || continue
    case "$port" in ''|*[!0-9]*) continue ;; esac
    # iptables parses leading-zero ports as octal. Emit the decimal origin port
    # and bound its length before numeric comparisons can overflow.
    port="${port#"${port%%[!0]*}"}"
    port="${port:-0}"
    [ "${#port}" -le 5 ] || continue
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || continue
    {
      getent ahostsv4 "$host" 2>/dev/null | awk '{print $1}'
      getent hosts "$host" 2>/dev/null | awk '{print $1}'
    } | grep -E '^[0-9]+(\.[0-9]+){3}$' | sort -u | while read -r ip; do
      [ -n "$ip" ] && printf '%s %s %s\n' "$ip" "$port" "$kind"
    done
  done
}

validate_artifact_endpoint() {
  [ "$NETWORK_ISOLATION" = strict ] && [ -n "$ARTIFACT_ENDPOINT" ] || return 0
  local endpoints
  endpoints="$(configured_strict_endpoints)"
  if ! grep -q ' artifact$' <<< "$endpoints"; then
    err "artifact endpoint must resolve to IPv4 and use an HTTP(S) origin with a valid TCP port"
    return 1
  fi
}

# Add the COMPLETE policy for the current runner subnet without deleting tagged
# rules for an old subnet or endpoint.  This is used while a mixed/stale fleet is
# draining: a runner still attached to the old network must remain protected and
# able to reach its old control plane, while its replacement needs the current
# network, mirror and endpoint policy immediately.  All allows are inserted after
# the drops below, so they finish above both the new and any pre-existing drops.
# Exact -C checks make the operation idempotent across repeated Start/reconcile
# cycles.
firewall_allow_current_policy() {
  [ "$NETWORK_ISOLATION" = strict ] || return 0
  validate_artifact_endpoint || return 1
  command -v iptables >/dev/null 2>&1 \
    || { err "strict isolation needs iptables — egress NOT restricted"; return 1; }
  docker network inspect "$RUNNER_NETWORK" >/dev/null 2>&1 \
    || { err "strict isolation: $RUNNER_NETWORK missing — egress NOT restricted"; return 1; }
  local s gw mip host_service_ip epip epport eplabel
  s="$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' "$RUNNER_NETWORK" 2>/dev/null)"
  gw="$(docker network inspect -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' "$RUNNER_NETWORK" 2>/dev/null)"
  [ -n "$s" ] || { err "strict isolation: could not resolve $RUNNER_NETWORK subnet — egress NOT restricted"; return 1; }
  mip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$MIRROR_NAME" 2>/dev/null)"
  host_service_ip="$(runner_host_service_ipv4)" \
    || { err "strict isolation: could not resolve the local runner-farm service address"; return 1; }

  # Install a broad temporary egress guard before touching a live subnet. If any
  # later insert fails, the guard remains and the operation fails closed (jobs
  # lose egress instead of gaining LAN/host access). Exact current allows are
  # inserted at the head and the guard is retired only after the whole policy is
  # present. INPUT's broad drop is itself the final host-protection rule.
  firewall_ensure_rule DOCKER-USER -s "$s" -j DROP -m comment --comment "$FW_TAG:install-guard" || return 1
  firewall_ensure_forward_hooks || return 1
  firewall_ensure_rule INPUT -s "$s" -j DROP -m comment --comment "$FW_TAG:in-drop" || return 1

  # Specific drops first. Later -I 1 allows are guaranteed to precede them.
  firewall_ensure_rule DOCKER-USER -s "$s" -d 100.64.0.0/10 -j DROP -m comment --comment "$FW_TAG:cgnat" || return 1
  firewall_ensure_rule DOCKER-USER -s "$s" -d 192.168.0.0/16 -j DROP -m comment --comment "$FW_TAG:lan192" || return 1
  firewall_ensure_rule DOCKER-USER -s "$s" -d 172.16.0.0/12 -j DROP -m comment --comment "$FW_TAG:lan172" || return 1
  firewall_ensure_rule DOCKER-USER -s "$s" -d 10.0.0.0/8 -j DROP -m comment --comment "$FW_TAG:lan10" || return 1
  if [ -n "$gw" ]; then
    firewall_ensure_rule DOCKER-USER -s "$s" -d "$gw" -j DROP -m comment --comment "$FW_TAG:host" || return 1
  fi
  # Reach only the SSH transport for the QA VM provider colocated on this farm.
  # No other host or LAN service is opened by this exception.
  firewall_ensure_rule DOCKER-USER -s "$s" -d "$host_service_ip" -p tcp --dport 22 \
    -j RETURN -m comment --comment "$FW_TAG:local-qavm" || return 1
  firewall_ensure_rule INPUT -s "$s" -d "$host_service_ip" -p tcp --dport 22 \
    -j RETURN -m comment --comment "$FW_TAG:in-local-qavm" || return 1
  while read -r epip epport eplabel; do
    [ -n "$epip" ] || continue
    firewall_ensure_rule DOCKER-USER -s "$s" -d "$epip" -p tcp --dport "$epport" \
      -j RETURN -m comment --comment "$FW_TAG:$eplabel" || return 1
    firewall_ensure_rule INPUT -s "$s" -d "$epip" -p tcp --dport "$epport" \
      -j RETURN -m comment --comment "$FW_TAG:in-$eplabel" || return 1
  done <<< "$(configured_strict_endpoints)"
  firewall_ensure_rule DOCKER-USER -d "$s" -m conntrack --ctstate ESTABLISHED,RELATED \
    -j RETURN -m comment --comment "$FW_TAG:estab" || return 1
  if [ -n "$mip" ]; then
    firewall_ensure_rule DOCKER-USER -s "$s" -d "$mip" -p tcp --dport 5000 \
      -j RETURN -m comment --comment "$FW_TAG:mirror" || return 1
  fi
  firewall_ensure_rule INPUT -s "$s" -m conntrack --ctstate ESTABLISHED,RELATED \
    -j RETURN -m comment --comment "$FW_TAG:in-estab" || return 1
  firewall_delete_exact_rule DOCKER-USER -s "$s" -j DROP -m comment --comment "$FW_TAG:install-guard"
}

# Replacements avoid a fleet-wide clear/reapply gap. If no tagged policy exists,
# firewall_apply decides whether an authoritative empty-fleet build is safe or a
# fail-closed additive live-fleet install is required. Otherwise add the complete
# current policy alongside old rules still protecting stale managers.
firewall_prepare_replacement() {
  [ "$NETWORK_ISOLATION" = strict ] || return 0
  if firewall_unmanaged; then firewall_unmanaged_strict_error; return 1; fi
  command -v iptables >/dev/null 2>&1 \
    || { err "strict isolation needs iptables — egress NOT restricted"; return 1; }
  local rules
  if ! rules="$(iptables -w -L DOCKER-USER -n 2>/dev/null)"; then
    err "strict isolation: could not inspect DOCKER-USER before replacement"
    return 1
  fi
  if ! grep -qF "$FW_TAG" <<< "$rules"; then
    log "strict isolation: installing initial firewall policy"
    firewall_apply
  else
    firewall_allow_current_policy
  fi
}

# Apply firewall state without ever clearing rules underneath a managed runner.
# A live fleet receives only the additive fail-closed policy above; obsolete
# tagged rules are intentionally retained until Stop leaves the fleet empty.
# With no managed runner, an authoritative clear/rebuild is safe (and removes old
# strict rules when the selected mode is now off/isolate).
firewall_apply() {
  validate_artifact_endpoint || return 1
  if firewall_unmanaged; then
    [ "$NETWORK_ISOLATION" != strict ] && return 0
    firewall_unmanaged_strict_error
    return 1
  fi
  local live
  live="$(managed_names)" \
    || { err "could not verify the managed fleet before applying firewall state"; return 1; }
  if [ -n "$live" ]; then
    if [ "$NETWORK_ISOLATION" = strict ]; then
      firewall_allow_current_policy
    else
      log "preserving tagged strict firewall rules until the remaining managed fleet is stopped"
    fi
    return
  fi

  firewall_clear || return 1
  [ "$NETWORK_ISOLATION" = "strict" ] || return 0
  command -v iptables >/dev/null 2>&1 || { err "strict isolation needs iptables — egress NOT restricted"; return 1; }
  docker network inspect "$RUNNER_NETWORK" >/dev/null 2>&1 || { err "strict isolation: $RUNNER_NETWORK missing — egress NOT restricted"; return 1; }
  local s gw mip host_service_ip i=1 epip epport eplabel ini=2
  s="$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' "$RUNNER_NETWORK" 2>/dev/null)"
  gw="$(docker network inspect -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' "$RUNNER_NETWORK" 2>/dev/null)"
  [ -n "$s" ] || { err "strict isolation: could not resolve $RUNNER_NETWORK subnet — egress NOT restricted"; return 1; }
  mip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$MIRROR_NAME" 2>/dev/null)"
  host_service_ip="$(runner_host_service_ipv4)" \
    || { err "strict isolation: could not resolve the local runner-farm service address"; return 1; }
  # Order matters (top-down): allow mirror + established replies, THEN drop host +
  # every private range. Inserting at increasing indices keeps them in this order
  # ahead of Docker's trailing RETURN.
  if [ -n "$mip" ]; then
    firewall_insert_rule DOCKER-USER "$i" -s "$s" -d "$mip" -p tcp --dport 5000 -j RETURN -m comment --comment "$FW_TAG:mirror" || return 1
    i=$((i+1))
  fi
  firewall_insert_rule DOCKER-USER "$i" -d "$s" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN -m comment --comment "$FW_TAG:estab" || return 1
  i=$((i+1))
  firewall_insert_rule DOCKER-USER "$i" -s "$s" -d "$host_service_ip" -p tcp --dport 22 -j RETURN -m comment --comment "$FW_TAG:local-qavm" || return 1
  i=$((i+1))
  # Narrow exceptions for an explicitly configured self-managed GitLab and/or
  # private job-image registry. These precede the LAN drops and match only the
  # resolved IPv4 plus the endpoint's configured TCP port.
  while read -r epip epport eplabel; do
    [ -n "$epip" ] || continue
    firewall_insert_rule DOCKER-USER "$i" -s "$s" -d "$epip" -p tcp --dport "$epport" -j RETURN -m comment --comment "$FW_TAG:$eplabel" || return 1
    i=$((i+1))
  done <<< "$(configured_strict_endpoints)"
  if [ -n "$gw" ]; then
    firewall_insert_rule DOCKER-USER "$i" -s "$s" -d "$gw" -j DROP -m comment --comment "$FW_TAG:host" || return 1
    i=$((i+1))
  fi
  firewall_insert_rule DOCKER-USER "$i" -s "$s" -d 10.0.0.0/8 -j DROP -m comment --comment "$FW_TAG:lan10" || return 1; i=$((i+1))
  firewall_insert_rule DOCKER-USER "$i" -s "$s" -d 172.16.0.0/12 -j DROP -m comment --comment "$FW_TAG:lan172" || return 1; i=$((i+1))
  firewall_insert_rule DOCKER-USER "$i" -s "$s" -d 192.168.0.0/16 -j DROP -m comment --comment "$FW_TAG:lan192" || return 1; i=$((i+1))
  firewall_insert_rule DOCKER-USER "$i" -s "$s" -d 100.64.0.0/10 -j DROP -m comment --comment "$FW_TAG:cgnat" || return 1; i=$((i+1))
  # DOCKER-USER is in the FORWARD path only. A runner reaching the Unraid host's OWN
  # ip (e.g. the webGUI on the LAN address, or the host's tailscale ip) is delivered
  # locally via INPUT and never forwarded, so the rules above miss it — that leaves
  # the management UI reachable. Drop new traffic from the runner subnet to the host
  # here too; the runner needs nothing that originates host-side (the mirror is a
  # container = forwarded, DNS is Docker's embedded resolver inside the netns).
  firewall_insert_rule INPUT 1 -s "$s" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN -m comment --comment "$FW_TAG:in-estab" || return 1
  firewall_insert_rule INPUT "$ini" -s "$s" -d "$host_service_ip" -p tcp --dport 22 -j RETURN -m comment --comment "$FW_TAG:in-local-qavm" || return 1
  ini=$((ini+1))
  while read -r epip epport eplabel; do
    [ -n "$epip" ] || continue
    firewall_insert_rule INPUT "$ini" -s "$s" -d "$epip" -p tcp --dport "$epport" -j RETURN -m comment --comment "$FW_TAG:in-$eplabel" || return 1
    ini=$((ini+1))
  done <<< "$(configured_strict_endpoints)"
  firewall_insert_rule INPUT "$ini" -s "$s" -j DROP -m comment --comment "$FW_TAG:in-drop" || return 1
  firewall_ensure_forward_hooks || return 1
  log "strict isolation: egress locked to internet+mirror+configured CI endpoints+local QA VM MCP for $s (other host/LAN access blocked)"
}

# Resolve the provider's executable/default-job image: the locally built tag or
# a remote ref. GitLab's manager image is deliberately separate.
image_ref_is_safe() {
  printf '%s' "$1" | grep -qE '^[A-Za-z0-9][A-Za-z0-9_./:@-]*$'
}

effective_image() {
  local image="$IMAGE"
  if [ "$IMAGE_SOURCE" = "remote" ] && [ -n "$image" ]; then
    image_ref_is_safe "$image" \
      || { err "IMAGE is not a safe Docker image reference"; return 1; }
    printf '%s\n' "$image"
  else
    builtin_image
  fi
}

# Verify a recycle replacement without pulling a GitLab DinD job image through
# the wrong daemon. Remote images belong to the provider-selected daemon;
# locally built images must already exist in the host store.
recycle_image_preflight() {
  local image="$1"
  if [ "$IMAGE_SOURCE" = remote ]; then
    provider_prepare_remote_image "$image" >/dev/null 2>&1
  else
    docker image inspect "$image" >/dev/null 2>&1
  fi
}

# Provider adapters own the complete docker argv contract.
build_args() { provider_call build_args "$@"; }

# An adapter may stage secret material for its argv (a mode-0600 --env-file, so a
# credential never reaches /proc/<pid>/cmdline) and publish that directory as
# ARGS_TMPDIR. ARGS outlives the adapter call and has more than one consumer, so
# the engine retires the directory once the run it was built for is dispatched.
# Like every other destructive path here the target is validated first: realpath -m
# collapses ../ . and trailing slashes lexically so the guard checks the REAL
# location, and only a path strictly under RUNDIR — never an empty value — may be
# removed, so a stale or misdirected ARGS_TMPDIR cannot delete anything else.
clear_args_tmpdir() {
  local dir="${ARGS_TMPDIR:-}" resolved root
  ARGS_TMPDIR=""
  [ -n "$dir" ] || return 0
  resolved="$(realpath -m -- "$dir" 2>/dev/null)"
  root="$(realpath -m -- "$RUNDIR" 2>/dev/null)"
  [ -n "$resolved" ] && [ -n "$root" ] \
    || { err "refusing to remove unresolvable temporary argv dir '$dir'"; return 1; }
  case "$resolved" in
    "$root"/?*) ;;
    *) err "refusing to remove temporary argv dir '$dir' outside $RUNDIR"; return 1 ;;
  esac
  rm -rf "${resolved:?}" 2>/dev/null \
    || { err "could not remove temporary argv dir '$dir'"; return 1; }
}

start_one() {
  runner_starts_allowed || return 1
  local idx="$1" name="${NAME_PREFIX}-$1" snapshot
  if docker inspect "$name" >/dev/null 2>&1; then
    snapshot="$(managed_runner_snapshot "$name")" \
      || { err "refusing fixed-name collision while starting $name"; return 1; }
    log "owned runner $name already exists; skipping"
    return 0
  fi
  provider_call start_one "$idx" "$name"
}

# Growth uses only current native process evidence on immutable owned IDs.
# Logs cannot prove idle. Unknown/paused/starting owners retain their exact slots
# and suppress growth. This target calculation never removes a runner.
pool_start_target() {
  local pool="$1" maximum minimum warm names c observed_pool snapshot id provider idx state processes counts listeners workers
  local busy=0 highest=0 unknown=false target
  maximum="$(pool_max "$pool")" || return 1
  minimum="$(pool_min "$pool")" || return 1
  warm="$(pool_idle "$pool")" || return 1
  [ "$warm" -gt 0 ] || warm=1
  names="$(managed_names)" || return 1
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    observed_pool="$(runner_pool "$c")" || return 1
    [ "$observed_pool" = "$pool" ] || continue
    snapshot="$(managed_runner_snapshot "$c")" || return 1
    IFS='|' read -r id provider _ idx _ <<< "$snapshot"
    controller_slot_needs_retirement "$c" "$id" "$provider" "$idx" && continue
    [ "$idx" -le "$maximum" ] || return 1
    [ "$idx" -le "$highest" ] || highest="$idx"
    state="$(docker inspect --format '{{.State.Status}}|{{.State.Paused}}' "$id")" || return 1
    case "$state" in
      exited\|false) continue ;;
      running\|false) ;;
      *) unknown=true; continue ;;
    esac
    processes="$(docker top "$id" -eo pid,comm)" || { unknown=true; continue; }
    # A process name can contain spaces (rootless Podman runs "podman pause"),
    # so the command is everything after the PID, matched exactly. Only a
    # missing header, a non-numeric PID or a missing command makes the list
    # unreadable; unrelated processes never do.
    counts="$(printf '%s\n' "$processes" | awk '
      NR==1 { if ($1 != "PID" || $2 != "COMMAND") bad=1; next }
      NF < 2 || $1 !~ /^[0-9]+$/ { bad=1; next }
      {
        name = $0
        sub(/^[ \t]*[0-9]+[ \t]+/, "", name)
        sub(/[ \t]+$/, "", name)
      }
      name == "Runner.Listener" { listeners++ }
      name == "Runner.Worker" { workers++ }
      END { if (bad) exit 1; print listeners+0 "|" workers+0 }')" || { unknown=true; continue; }
    IFS='|' read -r listeners workers <<< "$counts"
    if [ "$listeners" -ne 1 ] || [ "$workers" -gt 1 ]; then
      unknown=true
    elif [ "$workers" -eq 1 ]; then
      busy=$((busy + 1))
    fi
  done <<< "$names"
  target="$highest"
  if [ "$unknown" = false ] && [ "$target" -lt $((busy + warm)) ]; then target=$((busy + warm)); fi
  [ "$target" -ge "$minimum" ] || target="$minimum"
  [ "$target" -le "$maximum" ] || target="$maximum"
  printf '%s\n' "$target"
}

start_configured_capacity() {
  local startn="$RUNNER_COUNT" i rec pool failed=0 present
  if pool_mode_enabled; then
    while IFS= read -r rec; do
      pool="$(printf '%s' "$rec" | cut -d'|' -f2)"
      pool_activate "$pool" || { growth_pool_setup_failed "$pool"; failed=1; continue; }
      if [ "$AUTOSCALE" = true ]; then
        startn="$(pool_start_target "$pool")" || { growth_pool_setup_failed "$pool"; failed=1; continue; }
        GROWTH_POOL_TARGET["$pool"]="$startn"
      else
        startn="$(pool_fixed "$pool")" || { failed=1; continue; }
      fi
      # The provider logs in only when it must pull.
      if [ "$IMAGE_SOURCE" = remote ] && provider_remote_image_host_pull_required; then
        provider_prepare_remote_image "$(effective_image)" >/dev/null \
          || { err "could not prepare image $(effective_image) for pool $pool"; growth_pool_setup_failed "$pool"; failed=1; continue; }
      fi
      # Both callers check the ownership of every managed slot in another pass
      # (start_stopped_managed before this, and current_count after it in
      # cmd_start), so a slot that exists needs no second inspect here. A name
      # that is missing from this list goes to start_one, which still refuses
      # a container that someone else made with that name. When the list is
      # unavailable, every slot goes to start_one and its own check, as before.
      present="$(managed_names 2>/dev/null)" || present=""
      for i in $(seq 1 "$startn"); do
        # A pattern match, not printf | grep -q: under pipefail an early grep
        # exit can fail the printf, and the slot would be checked twice.
        case $'\n'"$present"$'\n' in *$'\n'"${NAME_PREFIX}-$i"$'\n'*) continue ;; esac
        # Starting a missing slot above the pool minimum is growth: it waits
        # for host headroom when backpressure is on.
        if growth_gate_enabled && ! docker inspect "${NAME_PREFIX}-$i" >/dev/null 2>&1 \
          && ! growth_gate_admit "$pool" "$i" "${NAME_PREFIX}-$i"; then
          break
        fi
        start_one "$i" || failed=1
      done
    done < <(pool_records)
  else
    if [ "$AUTOSCALE" = true ]; then
      startn="$AUTOSCALE_MIN"
      if [ -n "${CRF_BOUND_CACHE_ROOT:-}" ] && [ "$GH_SCOPE" = org ]; then
        startn="$(autoscale_floor)"
      fi
    fi
    pool_activate default
    for i in $(seq 1 "$startn"); do start_one "$i" || failed=1; done
  fi
  return "$failed"
}

# Recreate a stopped managed runner when its provider/config requires it. GitHub
# needs a fresh short-lived registration token; a stale/provider-switched GitLab
# manager must unregister its old persisted identity before replacement.
recreate_stopped_runner() {
  local c="$1" supplied_snapshot="${2:-}" snapshot id provider role idx gen pool
  snapshot="$supplied_snapshot"
  [ -n "$snapshot" ] || snapshot="$(managed_runner_snapshot "$c")" || return 1
  IFS='|' read -r id provider role idx gen <<< "$snapshot"
  pool="$(runner_pool "$c")" || return 1
  pool_activate "$pool" || { err "runner $c belongs to unknown pool $pool"; return 1; }
  crf_storage_start_admit "$c" || return 1
  remove_runner "$c" false "$id" "$provider" || return 1
  start_one "$idx"
}

# Bring back managed containers after an array/Docker restart. GitHub slots are
# recreated with fresh registration tokens. An unchanged GitLab manager instead
# starts in place with its persisted config/system ID; unregistering it during a
# routine outage would create needless remote churn and make recovery depend on
# GitLab availability.
start_stopped_managed() {
  runner_starts_allowed || return 1
  local c st provider idx names snapshot id role gen
  names="$(managed_names)" || return 1
  for c in $names; do
    [ -n "$c" ] || continue
    snapshot="$(managed_runner_snapshot "$c")" || return 1
    IFS='|' read -r id provider role idx gen <<< "$snapshot"
    controller_slot_needs_retirement "$c" "$id" "$provider" "$idx" && continue
    st="$(docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null)" \
      || { err "could not inspect stopped/running state for owned runner $c"; return 1; }
    [ "$st" = "true" ] && continue
    # A stopped runner of a removed pool has no pool to be recreated in.
    # Remove it; a failed removal is logged and retried on a later pass.
    if runner_pool_retired "$c"; then
      retire_runner "$c" "$id" "$provider" || true
      continue
    fi
    # A stopped slot above the autoscale floor stays stopped, not removed,
    # until the host has headroom. Refills up to the floor are never gated.
    growth_gate_admit_slot "$c" "$idx" || continue
    if [ "$provider" = gitlab ] && [ "$CI_PROVIDER" = gitlab ] \
      && [ "$gen" = "$(crf_confgen)" ]; then
      log "restarting stopped GitLab manager $c with its persisted system ID"
      gitlab_start_stopped "$c" "$idx" "$id" || return 1
    else
      log "recreating stopped runner $c with current provider credentials"
      recreate_stopped_runner "$c" "$snapshot" || return 1
    fi
  done
}

# Cache/network provisioning shared by cmd_start and the Fleet recycle path before
# they run start_one: validate the cache root (hard guard — aborts on FUSE for
# DIND, etc.), create the cache dirs / isolated network / image-cache mirror, and
# prepare remote-registry access in the daemon that owns job containers. GitHub
# and GitLab host-socket mode login/pull on the host here; GitLab DinD defers to
# the per-slot auth, CA trust, and pull in gitlab_ensure_job_image. Returns
# non-zero (problem already logged) when the
# cache-root guard OR a real registry login fails, so callers can bail before
# provisioning (registry_login is a no-op returning 0 for the built-in image or
# when no remote registry/creds are set, so it only bites an actually-failed remote
# auth). Firewall handling is deliberately NOT here: the strict-mode egress rules
# are keyed on the runner subnet, not per container, so a replacement rejoining
# that subnet is already covered by the fleet's existing rules. cmd_start uses
# authoritative preflight for a fresh/non-strict fleet and additive preparation
# for an existing strict fleet; recycle must NOT clear+reapply rules mid-drain,
# which would briefly drop egress protection for every strict runner.
# (cmd_scale runs its own lighter inline subset and is intentionally not a caller.)
provision_base() {
  check_cache_root || return 1
  ensure_dirs || return 1
  ensure_network || return 1
  ensure_mirror || return 1
  if provider_remote_image_host_pull_required; then
    if [ "$IMAGE_SOURCE" = remote ] && [ -n "$IMAGE" ]; then
      provider_prepare_remote_image "$(effective_image)" >/dev/null \
        || { err "could not prepare configured job/runner image $(effective_image) under the selected pull policy"; return 1; }
    fi
  else
    # A stale host-side login must not survive a switch to GitLab DinD. The
    # adapter writes per-slot auth and the nested daemon performs the pull.
    rm -f "$HOST_DOCKER_CONFIG/config.json" 2>/dev/null || true
  fi
}

# Full Start preflight: shared provisioning followed by safe firewall transition.
# firewall_apply clears authoritatively only for an empty fleet; otherwise it is
# additive (strict) or preserves old tagged protection until Stop (off/isolate).
provision_preflight() {
  provision_base || return 1
  firewall_apply
}

# Serialize all fleet mutation (UI start/stop/restart/scale/recycle AND the autoscale
# / image-update daemon ticks) behind one lock (fd 8), so a manual action and a daemon
# tick can't race into a duplicate docker-run or a false "removed but not recreated"
# (e.g. a "Scale to N" silently reverted by the next autoscale tick). Mode "wait": UI
# commands block briefly. Mode "try": daemon ticks take it non-blocking and simply
# skip a contended tick (retried next interval), so a stuck UI action can never
# deadlock the daemons. Runs the command in a subshell that holds fd 8 for its duration.
# Each use records its wait and hold time in timing.log (phase-timing.sh), and
# a "try" that finds the lock busy records that it skipped.
with_fleet_lock() {
  local mode="$1"; shift
  local lock_conflict=1 lock_wait=20
  [ "$mode" != drain ] || lock_conflict=75
  if [ "$mode" = stop ] && { legacy_drain_enabled || legacy_drain_pending; }; then
    lock_wait=920
  fi
  if [ "$mode" = try ]; then
    ( crf_fleet_lock_requested
      flock -n 8 || { crf_fleet_lock_timing busy "$1"; exit 0; }
      crf_fleet_lock_acquired
      reload_locked_snapshot || { crf_fleet_lock_timing 1 "$1"; exit 1; }; "$@"; rc=$?
      crf_fleet_lock_timing "$rc" "$1"; exit "$rc" ) 8>"$RUNDIR/fleet.lock"
  else
    ( crf_fleet_lock_requested
      lock_status=0
      flock --timeout "$lock_wait" --conflict-exit-code "$lock_conflict" 8 || lock_status=$?
      if [ "$lock_status" -ne 0 ]; then
        if [ "$lock_status" -eq "$lock_conflict" ]; then
          crf_fleet_lock_timing busy "$1"
          err "fleet busy (another start/stop/scale/recycle or a daemon tick is running) — try again"
          exit "$lock_conflict"
        fi
        crf_fleet_lock_timing 1 "$1"
        err "could not acquire the fleet lock (status $lock_status)"
        exit 1
      fi
      crf_fleet_lock_acquired
      reload_locked_snapshot || { crf_fleet_lock_timing 1 "$1"; exit 1; }; "$@"; rc=$?
      crf_fleet_lock_timing "$rc" "$1"; exit "$rc" ) 8>"$RUNDIR/fleet.lock"
  fi
}

crf_fleet_lock_requested() {
  crf_timing_now; CRF_LOCK_REQUESTED="$CRF_NOW_US"; CRF_LOCK_ACQUIRED=""
  CRF_LOCK_RELEASED_US=0; CRF_LOCK_RELEASE_AT=""
}
crf_fleet_lock_acquired() { crf_timing_now; CRF_LOCK_ACQUIRED="$CRF_NOW_US"; }
# <rc or busy> <caller>: one "op=lock" line with wait_ms, hold_ms and
# released_ms (time the command gave the lock back, for example in a yield;
# not part of hold_ms).
crf_fleet_lock_timing() {
  local line released=0
  # A yield that could not take the lock back stays released to the end.
  [ -z "${CRF_LOCK_RELEASE_AT:-}" ] || crf_lock_release_end
  crf_timing_now
  [ -z "${CRF_LOCK_RELEASED_US:-}" ] || released=$(( CRF_LOCK_RELEASED_US / 1000 ))
  if [ -n "$CRF_LOCK_ACQUIRED" ] && [ -n "$CRF_NOW_US" ]; then
    line="wait_ms=$(crf_timing_ms "$CRF_LOCK_REQUESTED" "$CRF_LOCK_ACQUIRED") hold_ms=$(( (CRF_NOW_US - CRF_LOCK_ACQUIRED) / 1000 - released )) released_ms=$released"
  else
    line="wait_ms=$(crf_timing_ms "$CRF_LOCK_REQUESTED" "$CRF_NOW_US") hold_ms=0 released_ms=0"
  fi
  crf_timing_write "op=lock subject=${2:--} rc=$1 $line"
}
cmd_restart() { cmd_stop || return 1; reload_locked_snapshot || return 1; cmd_start; }

legacy_drain_pending() {
  [ -z "${CRF_CONTROL_DIR:-}${CRF_BOUND_CACHE_ROOT:-}" ] && { [ -e "$CFGDIR/graceful-stop" ] || [ -L "$CFGDIR/graceful-stop" ]; }
}

legacy_drain_enabled() {
  [ -z "${CRF_CONTROL_DIR:-}${CRF_BOUND_CACHE_ROOT:-}" ] && [ "$CI_PROVIDER" = github ] && [ -n "$RUNNER_DRAIN_GROUP_ID" ]
}

legacy_drain_begin() {
  local marker="$CFGDIR/graceful-stop" root record
  if [ "$CI_PROVIDER" != github ] || [ "$GH_SCOPE" != org ] || [[ ! "$RUNNER_DRAIN_GROUP_ID" =~ ^[1-9][0-9]{0,14}$ ]]; then
    err "Graceful Stop requires GitHub organization scope and a positive runner drain group ID."
    return 1
  fi
  [[ "$GH_OWNER" =~ ^[a-zA-Z0-9-]+$ ]] || { err "Set a GitHub organization owner before using Graceful Stop."; return 1; }
  root="$(crf_safe_cache_root)" || return 1
  record="$(printf '%s\n%s' "$GH_OWNER" "$root")"
  if legacy_drain_pending; then
    if [ ! -f "$marker" ] || [ -L "$marker" ] || [ "$(head -c 4096 -- "$marker")" != "$record" ]; then
      err "Restore the GitHub organization and cache folder from the pending Graceful Stop before retrying."
      return 1
    fi
  else
    github_drain_record "$marker" "$record" || return 1
  fi
}

# Children inherit the fleet lock from the caller, including the detached UI
# worker. Never let an internal drain command act without that exact lock.
legacy_drain_lock_held() {
  [ "/proc/$$/fd/8" -ef "$RUNDIR/fleet.lock" ] && flock -n 8
}

legacy_drain_pass() {
  legacy_drain_lock_held && legacy_drain_pending && legacy_drain_begin || return 1
  cmd_stop drained
}

legacy_drain_wait() {
  local deadline=$((SECONDS + 900)) remaining rc
  while [ "$SECONDS" -lt "$deadline" ]; do
    remaining=$((deadline - SECONDS))
    rc=0
    timeout --kill-after=10 "$remaining" "$0" legacy-drain-pass || rc=$?
    case "$rc" in
      0) rm -- "$CFGDIR/graceful-stop" && sync -f "$CFGDIR"; return $? ;;
      75)
        remaining=$((deadline - SECONDS))
        [ "$remaining" -gt 0 ] || break
        sleep "$((remaining < 15 ? remaining : 15))"
        ;;
      124|137) break ;;
      *) err "Graceful Stop is incomplete. Review the log and retry Stop."; return 1 ;;
    esac
  done
  err "Graceful Stop timed out. Unfinished runners are preserved. Retry Stop to finish the drain."
  return 1
}

legacy_drain_worker() {
  legacy_drain_lock_held && legacy_drain_pending || return 1
  local action="$1" ready="$2"
  case "$action" in stop|restart) ;; *) return 1 ;; esac
  case "$ready" in "$RUNDIR"/.graceful-stop-ready.*) ;; *) return 1 ;; esac
  [ -f "$ready" ] && [ ! -L "$ready" ] && printf 'ready\n' >"$ready" || return 1
  log "Graceful $action started."
  "cmd_$action" || { err "Graceful $action failed. Review the errors above."; return 1; }
  log "Graceful $action completed."
}

cmd_fleet_ui() {
  local action="$1"
  case "$action" in stop|restart) ;; *) return 1 ;; esac
  if ! legacy_drain_enabled && ! legacy_drain_pending; then
    "cmd_$action"
    return
  fi

  # Prepare the durable fence before returning to the web page. The worker
  # keeps the same open fleet-lock descriptor after the request returns.
  local drain_log="$RUNDIR/graceful-stop.log" ready worker i
  legacy_drain_begin || return 1
  (umask 077; : >"$drain_log") || return 1
  ready="$(umask 077; mktemp "$RUNDIR/.graceful-stop-ready.XXXXXX")" || return 1
  nohup "$0" legacy-drain-worker "$action" "$ready" </dev/null >>"$drain_log" 2>&1 &
  worker=$!
  for ((i=0; i<40; i++)); do
    if grep -Fxq ready "$ready"; then
      rm -- "$ready"
      log "Graceful $action requested. Check the Fleet log for progress."
      return 76
    fi
    kill -0 "$worker" 2>/dev/null || break
    sleep 0.05
  done
  rm -- "$ready"
  err "Could not confirm that Graceful $action started. Check the Fleet log and retry."
  return 1
}

# Operator convenience: (re)start the shared image cache + regenerate the runner DinD
# config to match — WITHOUT a full fleet Start/Restart (useful after changing
# SHARED_IMAGE_CACHE / MIRROR_PORT, or to clear a failed mirror). The mirror is a
# separate container so this doesn't disrupt runners; already-running runners pick up
# the new mirror endpoint only when they are next recreated.
cmd_mirror_up() {
  ensure_mirror || return 1
  write_dind_config || return 1
  if docker ps --format '{{.Names}}' | grep -qx "$MIRROR_NAME"; then
    log "shared image cache ($MIRROR_NAME) is up"
  elif [ "$SHARED_IMAGE_CACHE" = "true" ] && [ "$DIND" = "true" ]; then
    err "shared image cache is not running — see the error above"
  fi
}

# ── Drain-aware config reconciliation ────────────────────────────────────────
# Recycle AT MOST ONE managed runner that predates the current baked config onto the new
# one, while it is IDLE or in an ERROR state — a busy runner keeps its in-flight job and is
# caught on a later pass once it finishes, so a settings change never kills a job. One-per-pass so
# the fleet migrates gradually and never drops all its capacity at once. Lock-free: the
# CALLER must hold the fleet lock (cmd_recycle, which this calls, assumes the dispatch or
# caller already locked). A failed recycle returns non-zero so a drain stops at
# the first unsafe slot rather than walking through and quiescing the whole fleet.
reconcile_stale_runners() {
  runner_starts_allowed || return 0
  # Re-read settings and secret files only after the caller holds fleet.lock.
  # Otherwise a drain waiting for the lock can recreate per-slot files from a
  # token that was cleared/rotated while it waited.
  reload_locked_snapshot || return 1
  local cur c gen names snapshot id provider role index reason ids=() recycled=false recycle_failed=false skipped=0 rc=0
  local scale_cursor="" scale_after=false scale_first="" scale_next="" scale_slot scale_id
  if [ -n "${CRF_BOUND_CACHE_ROOT:-}" ]; then
    read -r scale_cursor 2>/dev/null < "$RUNDIR/scale-down.cursor" || scale_cursor=""
  fi
  names="$(managed_names)" || return 1
  for c in $names; do
    [ -n "$c" ] || continue
    # After this pass's one recycle, an ownership failure ends the pass as it
    # did before retirement existed: the recycle already succeeded.
    snapshot="$(managed_runner_snapshot "$c")" || { [ "$recycled" = true ] && return 0; return 1; }
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    ids+=("$id")
    [ "$c" != "$scale_cursor" ] || scale_after=true
    if controller_slot_needs_retirement "$c" "$id" "$provider" "$index"; then
      # Rotate in managed-slot order so a busy or unreachable slot cannot
      # keep later slots from leaving routing.
      [ -n "$scale_first" ] || scale_first="$c|$id"
      if [ "$scale_after" = true ] && [ "$c" != "$scale_cursor" ] && [ -z "$scale_next" ]; then
        scale_next="$c|$id"
      fi
      continue
    fi
    [ "$recycle_failed" = false ] || continue
    # A runner of a removed pool is retired, never recycled. Retirement is not
    # limited to one per pass and a failure does not stop the pass, so it can
    # never hold back the pools that are still configured.
    if runner_pool_retired "$c"; then
      retire_runner "$c" "$id" "$provider" || true
      continue
    fi
    [ "$recycled" = false ] || continue
    # One runner whose config cannot be worked out (an unreadable label, a pool
    # whose credentials are missing) is skipped, and reported once, so it
    # cannot stop the pass for every other runner.
    if ! cur="$(expected_runner_confgen "$c" 2>"$RUNDIR/reconcile.lookup.err")"; then
      reason="$(head -c 300 "$RUNDIR/reconcile.lookup.err" 2>/dev/null | tr '\n' ' ')"
      reconcile_notice "$id" lookup err "reconcile: could not work out the current config of $c, so it is skipped until that succeeds${reason:+: $reason}"
      skipped=1
      continue
    fi
    reconcile_notice_clear "$id" lookup
    [ "$gen" = "$cur" ] && continue                  # already on the current config
    # Migrate idle runners; also migrate error-state ones (a wedged runner will never
    # reach idle on its own, so leaving it would strand it on the old config forever).
    # Busy/starting runners are left for a later pass.
    case "$(runner_state "$c")" in idle|error) ;; *) continue ;; esac
    # A stale slot that is not running would be started again; above the
    # autoscale floor that is growth and waits for host headroom.
    if growth_gate_enabled && [ "$(docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null)" != true ]; then
      growth_gate_admit_slot "$c" "$index" || continue
    fi
    log "reconcile: $c predates a config change — recycling it onto the current config"
    if ! cmd_recycle "$c" >/dev/null 2>&1; then
      if docker ps -a --format '{{.Names}}' | grep -qx "$c"; then
        log "reconcile: recycle of $c failed but it is still present — will retry next pass"
      else
        # cmd_recycle removed it but the replacement failed to start: the fleet just
        # shrank and no later pass can retry a runner that no longer exists. Record it
        # so the drain reports the loss instead of a clean-migration success.
        log "reconcile: $c was removed but its replacement failed to start — fleet is down one runner"
        echo "$c" >> "$RUNDIR/reconcile.shrink"
      fi
      # Still give an excess slot its retirement attempt. A failed recycle
      # must not prevent progress on independent retiring slots.
      if [ -z "${CRF_BOUND_CACHE_ROOT:-}" ]; then return 1; fi
      recycle_failed=true
      continue
    fi
    recycled=true                                     # one per pass; the drain/tick loop re-invokes
  done
  if [ -n "$scale_first" ]; then
    IFS='|' read -r scale_slot scale_id <<< "${scale_next:-$scale_first}"
    printf '%s\n' "$scale_slot" > "$RUNDIR/scale-down.cursor" || return 1
    github_drain_runner "$scale_slot" scale-down "$scale_id" || rc=$?
    case "$rc" in
      0|75) reconcile_notice_clear "$scale_id" scale-down ;;
      *) reconcile_notice "$scale_id" scale-down err "scale-down of $scale_slot is unresolved; preserving the owner for retry"; skipped=1 ;;
    esac
  fi
  reconcile_notice_prune ${ids[@]+"${ids[@]}"}
  [ "$recycle_failed" = false ] || return 1
  # 2: the pass finished, but at least one runner was skipped because its
  # config could not be worked out. A tick still grows the fleet; the Apply
  # drain stops, because that runner can never migrate.
  [ "$skipped" = 0 ] || return 2
  return 0
}

# Detached worker behind the Settings "Apply" button: migrate every stale runner onto the
# new config as each goes idle, then exit. Re-reads the cfg each pass so an Apply made
# mid-drain retargets the SAME drain (the flock in the dispatch keeps it to one). Gives up
# after IMAGE_DRAIN_TIMEOUT on runners whose job outlasts it — they migrate on their next
# idle via the autoscale tick, or on the next Apply/recycle. Progress is logged to
# autoscale.log, which the farm-log panel tails.
cmd_reconcile_drain() {
  # Disown an inherited fleet-lock fd (this can be nohup'd from cmd_start, which holds
  # fd 8) so our own `with_fleet_lock wait` below isn't self-blocked. Keep fd 7 — the
  # dispatch wrapper holds it as this drain's own reconcile.lock. See autoscale_daemon.
  { exec 8>&- 9>&-; } 2>/dev/null || true
  trap 'rm -f "$RECONCILE_PID" 2>/dev/null || true' EXIT
  trap 'rm -f "$RECONCILE_PID" 2>/dev/null || true; exit 0' HUP INT TERM
  local deadline announced=0 lost paused=0 stale=-1
  rm -f "$RUNDIR/reconcile.shrink"                  # fresh tally of runners lost this drain (see reconcile_stale_runners)
  deadline=$(( $(date +%s) + ${IMAGE_DRAIN_TIMEOUT:-3600} ))
  while :; do
    load_cfg
    [ "$CI_PROVIDER" = gitlab ] || CI_PROVIDER=github
    reload_secret_files
    if ! stale="$(count_stale_runners)"; then
      paused=1
      log "reconcile: could not enumerate/inspect the managed fleet; migration stopped fail-closed"
      break
    fi
    [ "$stale" -eq 0 ] && break
    [ "$announced" = 0 ] && { log "reconcile: config changed — migrating runners onto it as they go idle"; announced=1; }
    local pass=0
    with_fleet_lock wait reconcile_stale_runners || pass=$?
    if [ "$pass" = 2 ]; then
      paused=1
      log "reconcile: migration paused because the current config of a runner could not be worked out (see the error above); fix it and Apply again"
      break
    elif [ "$pass" != 0 ]; then
      paused=1
      log "reconcile: migration paused after a slot failed; no additional runners will be drained until a later retry"
      break
    fi
    if ! stale="$(count_stale_runners)"; then
      paused=1
      log "reconcile: could not verify remaining stale runners; migration stopped fail-closed"
      break
    fi
    [ "$stale" -eq 0 ] && break
    # IMAGE_DRAIN_TIMEOUT=0 means "wait forever" (per the settings help), so only enforce
    # the deadline when it's positive — matching drain_and_recreate's `limit -gt 0` guard.
    [ "${IMAGE_DRAIN_TIMEOUT:-3600}" -gt 0 ] && [ "$(date +%s)" -ge "$deadline" ] && { log "reconcile: $stale runner(s) still on the old config after the drain timeout (finishing jobs or wedged in startup) — they'll migrate on their next idle, or Restart the fleet to force it now"; break; }
    sleep 15
  done
  lost="$([ -f "$RUNDIR/reconcile.shrink" ] && grep -c . "$RUNDIR/reconcile.shrink" 2>/dev/null || echo 0)"
  stale="$(count_stale_runners)" || stale=-1
  if [ "$announced" = 1 ]; then
    if [ "${lost:-0}" -gt 0 ]; then
      if [ "$stale" -eq 0 ]; then
        log "reconcile: migration finished but $lost runner(s) were removed without a replacement — Start/Restart the fleet to restore capacity"
      else
        log "reconcile: migration incomplete, and $lost runner(s) were also removed without a replacement — Start/Restart the fleet to restore capacity"
      fi
    elif [ "$stale" -eq 0 ]; then
      log "reconcile: fleet is now on the current config"
    elif [ "$paused" = 1 ]; then
      if [ "$stale" -ge 0 ]; then
        log "reconcile: $stale stale runner(s) remain after the fail-closed pause; fix the logged lifecycle error and Apply again"
      else
        log "reconcile: remaining stale runners could not be verified after the fail-closed pause; fix Docker/ownership inspection and Apply again"
      fi
    fi
  fi
  rm -f "$RUNDIR/reconcile.shrink"
}

# Kick off the drain detached so the Settings Apply returns immediately (recycling is
# slow). Safe no-op when nothing is stale (the drain exits on the first count). Output
# shows in the Apply progress frame — human text, not JSON.
cmd_reconcile_config() {
  validate_runner_mode || { err "cannot reconcile: $POOL_CONFIG_ERROR"; return 1; }
  if pool_mode_enabled; then
    echo "Named-pool configuration saved. Restart the fleet to apply exact pool membership, images, labels/tags, and resource limits; running jobs are not interrupted by this Apply action."
    return 0
  fi
  local managed
  managed="$(managed_names)" \
    || { err "cannot reconcile: could not enumerate the managed fleet"; return 1; }
  # Saving an empty farm must remain possible before credentials are entered.
  # Once a manager exists, however, Apply can launch a provider-switch drain;
  # require the destination credential before that worker is allowed to start.
  if [ -n "$managed" ]; then
    provider_token_ready \
      || { err "cannot reconcile an existing fleet without a valid $(provider_token_name)"; return 1; }
  fi
  provider_validate_settings \
    || { err "cannot reconcile: invalid $CI_PROVIDER provider settings"; return 1; }
  reconcile_start || { err "could not start configuration reconcile worker"; return 1; }
  local msg="Configuration saved. Any runner on a previous config will migrate as it goes idle (busy jobs finish first)."
  # A NETWORK_ISOLATION change applies per-runner only as each recycles — so running
  # jobs keep their OLD network until they finish. Say so plainly: a gradual, background
  # migration of a security-isolation setting can otherwise read as immediate enforcement.
  [ "$NETWORK_ISOLATION" != off ] && msg="$msg  NOTE: network isolation ($NETWORK_ISOLATION) takes effect on each runner only as it recycles — running jobs keep their current network until they finish. Restart the fleet to enforce it on every runner immediately."
  echo "$msg"
}

cmd_reconcile_network() {
  # Existing policy is additive while any managed runner remains. Changing an
  # endpoint must not clear rules or recycle busy workers. Empty fleets may
  # retire obsolete exceptions through the existing authoritative rebuild.
  [ "$NETWORK_ISOLATION" = strict ] || return 0
  firewall_apply
}

reconcile_start() {
  runner_starts_allowed || return 0
  reconcile_stop || return 1
  nohup "$0" reconcile-drain >>"$RUNDIR/autoscale.log" 2>&1 &
  ( umask 077; printf '%s\n' "$!" > "$RECONCILE_PID" ) \
    || { err "could not publish reconcile worker PID"; return 1; }
}

reconcile_stop() {
  stop_worker_group "reconcile" "$RECONCILE_PID" '[r]unner-farm.sh reconcile-drain'
}

cmd_start() {
  runner_starts_allowed || return 1
  validate_runner_mode || { err "$POOL_CONFIG_ERROR"; return 1; }
  local start_failed=0
  pool_tokens_ready || { err "one or more required $(provider_token_name) credentials are missing or invalid"; return 1; }
  if legacy_drain_enabled || { [ -n "${CRF_BOUND_CACHE_ROOT:-}" ] && [ "$CI_PROVIDER" = github ] && [ "$GH_SCOPE" = org ]; }; then
    github_validate_drain_route || return 1
  fi
  if [ "$CI_PROVIDER" = gitlab ] && ! pool_mode_enabled; then gitlab_validate_settings || return 1; fi
  rm -f "$SECURITY_CACHE"                       # force a fresh public-repo check on an explicit Start
  local secp; secp="$(public_repo_problem)"
  [ -n "$secp" ] && err "SECURITY: $secp"       # warn, do not block (operator's call)
  gitlab_assert_no_orphan_manager_configs || return 1
  # An existing strict fleet may contain busy runners on the previous network or
  # endpoint configuration.  Provision the new base resources, then add its full
  # policy alongside the old one until reconcile drains every stale slot.  Empty
  # fleets and non-strict modes retain the authoritative preflight (including the
  # strict -> off/isolate cleanup of old tagged rules).
  local existing_managed
  existing_managed="$(managed_names)" \
    || { err "could not enumerate the existing managed fleet"; return 1; }
  controller_verify_runner_storage "$existing_managed" || return 1
  if [ -n "${CRF_BOUND_CACHE_ROOT:-}" ]; then
    controller_cache_binding_matches && github_drain_recover scale-down || return 1
  fi
  if [ "$NETWORK_ISOLATION" = strict ] && [ -n "$existing_managed" ]; then
    provision_base || return 1
    firewall_prepare_replacement || return 1
  else
    provision_preflight || return 1
  fi
  gitlab_cleanup_orphan_sidecars || { err "could not safely clean orphaned GitLab sidecars"; return 1; }
  # If NETWORK_ISOLATION changed while the fleet was up, existing runners are still
  # on the old network — they must be recreated so the new mode actually applies (a
  # half-isolated fleet is a false sense of security). Do this in the BACKGROUND: a
  # network change bumps the confgen fingerprint, so the detached reconcile drain
  # migrates each stale runner onto the new network as it goes idle (running jobs
  # finish first), exactly like a Settings Apply. Draining inline here would block
  # this synchronous Start request under the fleet lock for up to IMAGE_DRAIN_TIMEOUT
  # (hours) while a busy runner finishes. Runners already on the right network match
  # and are left untouched, so a normal Start migrates nothing.
  local c need_migrate=0 snapshot
  existing_managed="$(managed_names)" || return 1
  for c in $existing_managed; do
    [ -n "$c" ] || continue
    snapshot="$(managed_runner_snapshot "$c")" || return 1
    ! on_expected_network "$c" && { need_migrate=1; break; }
  done
  [ "$need_migrate" = 1 ] && {
    log "network mode changed -> migrating runners onto the new network in the background as they go idle"
    reconcile_start || start_failed=1
  }
  # bring back any runners Unraid/Docker left exited (array stop, daemon restart)
  start_stopped_managed || start_failed=1
  # Only after stopped slots have been restored should genuinely dead/unhealthy
  # running slots be reaped. This preserves every preexisting autoscale slot
  # across a Docker/array restart instead of collapsing straight to MIN.
  reap_dead_runners || start_failed=1
  # with autoscaling on, start the floor (MIN) and let the daemon grow to demand
  start_configured_capacity || start_failed=1
  local final_count
  final_count="$(current_count)" || start_failed=1
  log "fleet up: ${final_count:-unknown} runner(s)"
  if [ "${final_count:-0}" -gt 0 ]; then lifecycle_start || start_failed=1; fi
  recommendation_history_start || start_failed=1
  if [ "$AUTOSCALE" = "true" ]; then autoscale_start || start_failed=1; fi
  if [ "$IMAGE_AUTOUPDATE" = "true" ]; then imageupdate_start || start_failed=1; fi
  if [ "$start_failed" -ne 0 ]; then
    err "fleet start completed with one or more slots unavailable; see the preceding errors"
    return 1
  fi
  return 0
}

# Tear down a runner: graceful stop, remove the container, and drop its DinD
# data root (the per-runner /var/lib/docker bind dir created in build_args) so
# the pool is reclaimed instead of leaking a tree per retired runner.
provider_stop_container() {
  local slot="$1" c="$1" provider timeout=30
  # remove_runner can bind an immutable ID to the stable slot name through
  # dynamically scoped locals. Provider adapters continue receiving the slot
  # name for GitHub API identity and GitLab config/system-ID paths, while the
  # actual Docker stop/remove cannot be redirected by a name-reuse race.
  if [ -n "${CRF_REMOVE_ID:-}" ] && [ "$slot" = "${CRF_REMOVE_SLOT:-}" ]; then
    c="$CRF_REMOVE_ID"
    provider="$CRF_REMOVE_PROVIDER"
  else
    provider="$(container_provider "$c")"
  fi
  if [ "$provider" = gitlab ]; then
    # Official Runner images already declare STOPSIGNAL SIGQUIT, but make the
    # contract explicit so a pinned compatible image cannot turn an operator
    # Stop into a forceful SIGTERM. The persisted timeout also covers Docker and
    # Unraid array shutdown paths that stop the container directly.
    timeout="$(gitlab_shutdown_timeout)"
  fi
  if [ "$provider" = gitlab ]; then
    docker stop --signal SIGQUIT --timeout "$timeout" "$c"
  else
    # Keep GitHub's existing stop signal while avoiding an empty-array expansion,
    # which is an unbound variable under the macOS Bash 3 test environment.
    docker stop --timeout "$timeout" "$c"
  fi >/dev/null 2>&1 || {
    docker inspect "$c" >/dev/null 2>&1 && { err "could not stop $slot"; return 1; }
  }
}

provider_remove_container() {
  local slot="$1" c="$1"
  if [ -n "${CRF_REMOVE_ID:-}" ] && [ "$slot" = "${CRF_REMOVE_SLOT:-}" ]; then
    c="$CRF_REMOVE_ID"
  fi
  docker rm "$c" >/dev/null 2>&1 || {
    docker inspect "$c" >/dev/null 2>&1 && { err "could not remove $slot"; return 1; }
  }
}

provider_stop_remove_container() {
  provider_stop_container "$1" && provider_remove_container "$1"
}

provider_stop_owned_runner() {
  local slot="$1" immutable_id="$2" provider="$3"
  local CRF_REMOVE_SLOT="$slot" CRF_REMOVE_ID="$immutable_id" CRF_REMOVE_PROVIDER="$provider"
  printf '%s' "$immutable_id" | grep -qE '^[0-9a-f]{64}$' \
    || { err "refusing to stop $slot with an invalid immutable container ID"; return 1; }
  case "$provider" in github|gitlab) ;; *) err "refusing to stop $slot without a validated provider"; return 1 ;; esac
  provider_stop_container "$slot"
}

remove_runner() {
  local c="$1" purge="${2:-true}" immutable_id="${3:-}" provider="${4:-}"
  local snapshot snapshot_id snapshot_provider role index gen
  local CRF_REMOVE_SLOT="" CRF_REMOVE_ID="" CRF_REMOVE_PROVIDER=""
  [ -n "$c" ] || return 0
  snapshot="$(managed_runner_snapshot "$c")" || return 1
  IFS='|' read -r snapshot_id snapshot_provider role index gen <<< "$snapshot"
  if [ -n "$immutable_id" ] \
     && { [ "$immutable_id" != "$snapshot_id" ] || [ "$provider" != "$snapshot_provider" ]; }; then
    err "refusing removal of $c because its immutable ownership changed"
    return 1
  fi
  immutable_id="$snapshot_id"
  provider="$snapshot_provider"
  CRF_REMOVE_SLOT="$c"
  CRF_REMOVE_ID="$immutable_id"
  CRF_REMOVE_PROVIDER="$provider"
  "${provider}_remove_runner" "$c" "$purge"
}

# Stop every running GitLab manager concurrently before a full fleet teardown.
# Signalling them all first prevents later slots from accepting fresh jobs while
# Stop waits for an earlier slot's graceful timeout, and bounds the fleet-wide
# drain by one configured timeout instead of one timeout per manager.
quiesce_gitlab_managers_for_stop() {
  local c pids="" pid failed=0 count=0 names snapshot id provider role index gen
  names="$(managed_names)" || return 1
  for c in $names; do
    [ -n "$c" ] || continue
    snapshot="$(managed_runner_snapshot "$c")" || return 1
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    [ "$provider" = gitlab ] || continue
    if ! docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null | grep -qx true; then
      docker inspect "$id" >/dev/null 2>&1 \
        || { err "could not inspect owned GitLab manager $c before quiescing"; return 1; }
      continue
    fi
    count=$((count+1))
    log "stopping $c accepting new GitLab work; draining its active job"
    provider_stop_owned_runner "$c" "$id" "$provider" &
    pids="$pids $!"
  done
  for pid in $pids; do wait "$pid" || failed=1; done
  [ "$failed" -eq 0 ] \
    || { err "one or more GitLab managers could not be quiesced; preserving the fleet for retry"; return 1; }
  [ "$count" -eq 0 ] || log "$count GitLab manager(s) drained in parallel"
}

cleanup_orphan_github_validations() {
  local names c snapshot id provider role index gen work_bind failed=0
  names="$(docker ps -a \
    --filter 'label=net.unraid.ci-runner-farm.managed=true' \
    --filter 'label=net.unraid.ci-runner-farm.provider=github' \
    --filter 'label=net.unraid.ci-runner-farm.role=validate' \
    --format '{{.Names}}')" \
    || { err "could not enumerate orphaned GitHub validation containers"; return 1; }
  for c in $names; do
    printf '%s' "$c" | grep -qE "^${NAME_PREFIX}-validate-[0-9a-f]{12}$" \
      || { err "refusing unexpected GitHub validation container name: $c"; failed=1; continue; }
    snapshot="$(owned_container_snapshot "$c" 99 github-validate)" \
      || { failed=1; continue; }
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    controller_verify_cache_owner "$id" "$c" || { failed=1; continue; }
    work_bind="$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/_work"}}{{println .Source}}{{end}}{{end}}' "$id")" || work_bind=""
    log "removing orphaned GitHub validation container $c"
    if docker rm -f "$id" >/dev/null 2>&1; then
      github_cleanup_validation_storage "$c" "$work_bind" || failed=1
    elif docker inspect "$id" >/dev/null 2>&1; then
      err "could not remove owned GitHub validation container $c"
      failed=1
    elif [ -e "$CACHE_ROOT/work/$c/podman-root" ] || [ -e "$CACHE_ROOT/work/$c/podman-runner" ]; then
      err "validation removal is unknown; preserving pooled storage"
      failed=1
    fi
  done
  return "$failed"
}

# Full teardown: daemons, runner containers, and the shared pull-through mirror.
# Reached from the UI Stop button AND from plugin uninstall (the .plg remove step
# calls 'stop'), so it must leave nothing running. The mirror's on-pool cache dir
# ($CACHE_ROOT/registry-mirror) is intentionally left behind — like the config and
# token — so a later Start rebuilds the container with its cache warm; only the
# container is removed here, not the cached layers.
cmd_stop() {
  local mode="${1:-legacy}"
  if [ "$mode" = legacy ] && { legacy_drain_enabled || legacy_drain_pending; }; then
    legacy_drain_begin || return 1
    legacy_drain_wait
    return
  fi
  controller_cache_binding_matches || return 1
  # Cancel every process that can create fleet resources before examining the
  # current Docker state. In particular, a sleeping boot worker must not wake
  # after Stop/uninstall and recreate the farm from retained credentials.
  boot_autostart_stop || return 1
  recommendation_history_stop || return 1
  autoscale_stop || return 1
  imageupdate_stop || return 1
  lifecycle_stop || return 1
  reconcile_stop || return 1
  local names c remaining remaining_managers stop_failed=0 drain_waiting=0 rc snapshot id provider gitlab_quiesce_pid=""
  if [ "$mode" = legacy ]; then
    quiesce_gitlab_managers_for_stop || return 1
  fi
  names="$(managed_names)" \
    || { err "could not enumerate managed runners before stop"; return 1; }
  if [ "$mode" = drained ]; then
    controller_verify_runner_storage "$names" || return 1
    github_drain_recover || { err "could not recover interrupted runner cleanup"; return 1; }
    if legacy_drain_pending; then
      # Send GitLab's normal graceful shutdown while GitHub runners leave
      # routing. Neither provider waits for the other before starting.
      quiesce_gitlab_managers_for_stop &
      gitlab_quiesce_pid=$!
    fi
    # No global cleanup until every runner has left routing and stopped.
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      if legacy_drain_pending; then
        snapshot="$(managed_runner_snapshot "$c")" || { stop_failed=1; continue; }
        IFS='|' read -r id provider _ <<< "$snapshot"
        [ "$provider" != gitlab ] || continue
      fi
      rc=0
      github_drain_runner "$c" || rc=$?
      case "$rc" in
        0) ;;
        75) drain_waiting=1 ;;
        *) stop_failed=1 ;;
      esac
    done <<< "$names"
    if [ -n "$gitlab_quiesce_pid" ]; then wait "$gitlab_quiesce_pid" || stop_failed=1; fi
    [ "$stop_failed" -eq 0 ] || return 1
    [ "$drain_waiting" -eq 0 ] || return 75
    names="$(managed_names)" || return 1
    if legacy_drain_pending && [ -n "$names" ]; then
      # The remaining GitLab managers have completed graceful shutdown.
      while IFS= read -r c; do
        snapshot="$(managed_runner_snapshot "$c")" || return 1
        IFS='|' read -r id provider _ <<< "$snapshot"
        [ "$provider" = gitlab ] || { err "runner ownership changed during drain"; return 1; }
        remove_runner "$c" true "$id" "$provider" || return 1
      done <<< "$names"
      names="$(managed_names)" || return 1
    fi
  fi
  if [ -z "$names" ]; then
    log "no managed runners running"
  else
    [ "$mode" != drained ] || { err "runner ownership changed during drain"; return 1; }
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      log "stopping $c (graceful deregister)"
      remove_runner "$c" || stop_failed=1
    done <<< "$names"
  fi
  # A provider removal that failed closed can intentionally leave a manager and
  # its active job/sidecar intact. Do not then perform global cleanup underneath
  # that workload: host-socket job cleanup, mirror removal, and firewall/network
  # teardown would defeat the preservation guarantee and weaken strict egress.
  if ! remaining_managers="$(managed_names)"; then
    err "could not verify that all runner managers stopped"
    return 1
  fi
  if [ -n "$remaining_managers" ]; then
    err "runner managers remain after stop: $(printf '%s' "$remaining_managers" | tr '\n' ' ')"
    return 1
  fi
  if [ "$mode" = drained ]; then
    github_drain_recover || { err "runner cleanup remains unresolved"; return 1; }
  fi
  # The controller supports GitHub only. Host-package GitLab resources may be
  # visible on this Docker daemon but belong to the host package.
  if [ -z "${CRF_BOUND_CACHE_ROOT:-}" ]; then
    # Check saved manager identities before touching their job containers.
    gitlab_assert_no_orphan_manager_configs || return 1
    gitlab_stop_cleanup || stop_failed=1
    gitlab_cleanup_orphan_sidecars || stop_failed=1
    # Refuse to report success while a manager or attributed job could still
    # run or retain credentials that the caller is about to remove.
    if ! remaining="$(docker ps -a --filter 'label=net.unraid.ci-runner-farm.provider=gitlab' --format '{{.Names}}' 2>/dev/null)"; then
      err "could not verify GitLab job/sidecar cleanup"
      return 1
    fi
    if [ -n "$remaining" ]; then
      err "GitLab containers remain after stop: $(printf '%s' "$remaining" | tr '\n' ' ')"
      return 1
    fi
  fi
  # A killed Validate request can leave its detached GitHub test container after
  # the fleet itself is gone. It carries a distinct role and random name, so the
  # numeric-slot loops intentionally ignore it; clean it only through the full
  # immutable validation ownership contract before shared network/cache teardown.
  cleanup_orphan_github_validations || return 1
  # drop the shared image-cache container so uninstall/Stop don't orphan it
  if docker inspect "$MIRROR_NAME" >/dev/null 2>&1; then
    log "removing shared image cache ($MIRROR_NAME)"
    mirror_remove_owned || stop_failed=1
  fi
  # tear down the strict-mode egress rules and the now-empty dedicated network
  if ! firewall_clear; then
    stop_failed=1
  elif [ "$NETWORK_ISOLATION" != "off" ] && docker network inspect "$RUNNER_NETWORK" >/dev/null 2>&1; then
    if network_owned "$RUNNER_NETWORK"; then
      local network_id
      network_id="$(docker network inspect -f '{{.Id}}' "$RUNNER_NETWORK" 2>/dev/null)"
      if [ -z "$network_id" ]; then
        err "could not resolve owned isolated network $RUNNER_NETWORK"
        stop_failed=1
      else
        log "removing owned isolated runner network ($RUNNER_NETWORK)"
        if ! docker network rm "$network_id" >/dev/null 2>&1 \
           || docker network inspect "$network_id" >/dev/null 2>&1; then
          err "could not remove owned isolated runner network $RUNNER_NETWORK"
          stop_failed=1
        fi
      fi
    else
      log "preserving unowned pre-existing network $RUNNER_NETWORK"
    fi
  fi
  return "$stop_failed"
}

# ---- credential removal transactions --------------------------------------
# PHP owns validation and atomic writes, but credential removal also has to
# invalidate files derived by fleet mutations. Keep that whole operation behind
# fleet.lock: a queued Start/Recycle then reloads the now-empty secret snapshot
# instead of recreating an auth/config file from values loaded before it waited.
remove_plugin_file() {
  local file="$1"
  [ -e "$file" ] || [ -L "$file" ] || return 0
  rm -f "$file" 2>/dev/null || return 1
  [ ! -e "$file" ] && [ ! -L "$file" ]
}

scrub_host_registry_auth_locked() {
  local file failed=0
  # HOST_DOCKER_CONFIG normally lives on tmpfs. CFGDIR/docker-auth is its rare
  # fallback when the runtime directory cannot be created during early boot.
  for file in \
    "$HOST_DOCKER_CONFIG/config.json" \
    "$CFGDIR/docker-auth/config.json"; do
    remove_plugin_file "$file" || failed=1
  done
  return "$failed"
}

scrub_gitlab_runner_configs_locked() {
  local file failed=0
  # Remove only the token-bearing generated TOML. The stable system ID is the
  # manager identity and deliberately survives a token rotation/re-registration.
  for file in \
    "$CFGDIR"/gitlab-runners/*/config.toml \
    "$CFGDIR"/gitlab-runners/*/config.toml.tmp \
    "$CFGDIR"/gitlab-token-probe/config.toml \
    "$CFGDIR"/gitlab-token-probe/config.toml.tmp; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    remove_plugin_file "$file" || failed=1
  done
  return "$failed"
}

scrub_gitlab_registry_auth_locked() {
  local file failed=0
  for file in \
    "$CFGDIR"/gitlab-runners/*/docker/config.json \
    "$CFGDIR"/gitlab-runners/*/docker/config.json.tmp; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    remove_plugin_file "$file" || failed=1
  done
  return "$failed"
}

cmd_credential_clear_github_token() {
  local token_removed=false host_auth_removed=false ok=false error=""

  # Preserve the endpoint's historical partial-success contract: attempt the
  # independent host-auth scrub even if flash refuses the token unlink, and
  # report each result so the UI changes its token indicator only when warranted.
  if remove_plugin_file "$TOKEN_FILE"; then
    token_removed=true
    ACCESS_TOKEN=""
  fi
  scrub_host_registry_auth_locked && host_auth_removed=true

  if [ "$token_removed" = true ] && [ "$host_auth_removed" = true ]; then
    ok=true
  elif [ "$token_removed" != true ]; then
    error="could not remove token"
  else
    error="could not remove plugin host-pull Docker auth"
  fi

  if [ "$ok" = true ]; then
    printf '{"ok":true,"action":"clear-token","error":null,"token_removed":true,"host_auth_removed":true}\n'
    return 0
  fi
  printf '{"ok":false,"action":"clear-token","error":%s,"token_removed":%s,"host_auth_removed":%s}\n' \
    "$(printf '%s' "$error" | json_string)" "$token_removed" "$host_auth_removed"
  return 1
}

cmd_credential_clear_gitlab_runner() {
  local confirmed="${1:-0}" active=false token_removed=false
  local fleet_stop_requested=false fleet_stopped=false slot_configs_removed=false
  local stop_log="" remaining="" docker_checked=true failed=0 error=""
  [ "$CI_PROVIDER" = gitlab ] && active=true

  # This is intentionally repeated inside fleet.lock. PHP's fast pre-check is
  # only a UI convenience; Settings Apply may have changed the active provider
  # while this action waited for another lifecycle operation.
  if [ "$active" = true ] && [ "$confirmed" != 1 ]; then
    printf '{"ok":false,"action":"clear-gitlab-runner-token","confirmation_required":true,"error":%s,"token_removed":false,"fleet_stop_requested":true,"fleet_stopped":false,"slot_configs_removed":false,"log":""}\n' \
      "$(printf 'Clearing the active GitLab runner token gracefully drains each manager for up to %s seconds, then stops and unregisters it. Jobs still running after that timeout are forced to stop.' "$(gitlab_shutdown_timeout)" | json_string)"
    return 0
  fi

  # GitLab verification creates a disposable manager row. If its response or
  # immediate manager-only unregister was interrupted, the protected probe
  # config is the only exact cleanup credential. Never remove the bootstrap
  # token or report success until that saved transaction is complete.
  if ! gitlab_recover_pending_probe; then
    printf '{"ok":false,"action":"clear-gitlab-runner-token","error":%s,"token_removed":false,"fleet_stop_requested":false,"fleet_stopped":false,"slot_configs_removed":false,"log":""}\n' \
      "$(printf '%s' 'could not complete pending GitLab token-probe manager cleanup; retry before clearing the token' | json_string)"
    return 1
  fi

  # Remove the bootstrap copy first. If flash is read-only, keep managers and
  # their mounted config intact so a failed request cannot destroy a working farm.
  if ! remove_plugin_file "$GITLAB_RUNNER_TOKEN_FILE"; then
    printf '{"ok":false,"action":"clear-gitlab-runner-token","error":%s,"token_removed":false,"fleet_stop_requested":%s,"fleet_stopped":false,"slot_configs_removed":false,"log":""}\n' \
      "$(printf '%s' 'could not remove gitlab-runner-token' | json_string)" "$active"
    return 1
  fi
  token_removed=true
  GITLAB_RUNNER_TOKEN=""

  if [ "$active" = true ]; then
    fleet_stop_requested=true
    if stop_log="$(cmd_stop 2>&1)"; then
      fleet_stopped=true
    else
      failed=1
      error="could not completely stop and unregister the GitLab fleet"
    fi
    # An unregister warning represents a partial operation even if every local
    # container was subsequently removed; surface the lingering GitLab record.
    case "$stop_log" in
      *"could not unregister GitLab manager"*)
        fleet_stopped=false; failed=1
        error="one or more GitLab managers could not be unregistered" ;;
    esac
  fi

  if ! remaining="$(docker ps -a --filter 'label=net.unraid.ci-runner-farm.provider=gitlab' --format '{{.Names}}' 2>/dev/null)"; then
    docker_checked=false; fleet_stopped=false; failed=1
    error="could not verify that GitLab containers were stopped"
  elif [ -n "$remaining" ]; then
    fleet_stopped=false; failed=1
    if [ "$active" = true ]; then
      error="GitLab containers remain after the stop request"
    else
      # Never stop a GitHub farm (or unexpected GitLab leftovers) from an
      # inactive-provider clear that the operator was not asked to confirm.
      error="GitLab containers remain while GitHub is active; stop them before removing per-slot runner configs"
    fi
  else
    if ! gitlab_assert_no_orphan_manager_configs; then
      failed=1
      fleet_stopped=false
      error="one or more missing GitLab managers still need unregister cleanup or an explicit local Force forget"
    elif [ "$active" = true ] && [ "$failed" = 0 ]; then
      fleet_stopped=true
    fi
  fi

  # A live manager can retain its bind-mounted config even after the host path
  # is unlinked. Only scrub once Docker positively reports no GitLab containers.
  if [ "$failed" = 0 ] && [ "$docker_checked" = true ] && [ -z "$remaining" ]; then
    if scrub_gitlab_runner_configs_locked; then
      slot_configs_removed=true
    else
      failed=1
      [ -n "$error" ] || error="could not remove one or more per-slot GitLab runner configs"
    fi
  fi

  if [ "$failed" = 0 ] && [ "$slot_configs_removed" = true ]; then
    printf '{"ok":true,"action":"clear-gitlab-runner-token","error":null,"token_removed":true,"fleet_stop_requested":%s,"fleet_stopped":%s,"slot_configs_removed":true,"log":%s}\n' \
      "$fleet_stop_requested" "$fleet_stopped" "$(printf '%s' "$stop_log" | json_string)"
    return 0
  fi
  [ -n "$error" ] || error="GitLab runner token was removed, but cleanup was incomplete"
  printf '{"ok":false,"action":"clear-gitlab-runner-token","error":%s,"token_removed":%s,"fleet_stop_requested":%s,"fleet_stopped":%s,"slot_configs_removed":%s,"log":%s}\n' \
    "$(printf '%s' "$error" | json_string)" "$token_removed" "$fleet_stop_requested" \
    "$fleet_stopped" "$slot_configs_removed" "$(printf '%s' "$stop_log" | json_string)"
  return 1
}

cmd_credential_clear_registry_token() {
  local token_removed=false slot_auth_removed=false host_auth_removed=false ok=false
  local reconcile_requested=false reconcile_started=false reconcile_error="" reconcile_log=""
  local warning="" error=""

  # Do not scrub derived files when the source credential could not be removed:
  # a later locked mutation would legitimately repopulate them from that source.
  if ! remove_plugin_file "$REGISTRY_TOKEN_FILE"; then
    printf '{"ok":false,"action":"clear-registry-token","error":%s,"token_removed":false,"slot_auth_removed":false,"host_auth_removed":false,"reconcile_requested":false,"reconcile_started":false,"warning":null}\n' \
      "$(printf '%s' 'could not remove registry-token' | json_string)"
    return 1
  fi
  token_removed=true
  REGISTRY_TOKEN=""

  scrub_gitlab_registry_auth_locked && slot_auth_removed=true
  scrub_host_registry_auth_locked && host_auth_removed=true

  if [ "$CI_PROVIDER" = gitlab ]; then
    reconcile_requested=true
    if reconcile_log="$(cmd_reconcile_config 2>&1)"; then
      reconcile_started=true
    else
      reconcile_error="${reconcile_log:-could not start reconcile}"
    fi
  fi

  if [ "$slot_auth_removed" = true ] && [ "$host_auth_removed" = true ]; then
    ok=true
    if [ "$CI_PROVIDER" = gitlab ]; then
      warning="Per-slot auth files were removed immediately. An image pull that already authenticated may still finish; queued slot reconciliation removes the credential from replacement managers."
    fi
  elif [ "$slot_auth_removed" != true ] && [ "$host_auth_removed" != true ]; then
    error="could not remove per-slot or plugin host-pull Docker auth"
  elif [ "$slot_auth_removed" != true ]; then
    error="could not remove one or more per-slot Docker auth files"
  else
    error="could not remove plugin host-pull Docker auth"
  fi

  printf '{"ok":%s,"action":"clear-registry-token","error":%s,"token_removed":%s,"slot_auth_removed":%s,"host_auth_removed":%s,"reconcile_requested":%s,"reconcile_started":%s' \
    "$ok" "$([ "$ok" = true ] && printf null || printf '%s' "$error" | json_string)" \
    "$token_removed" "$slot_auth_removed" "$host_auth_removed" "$reconcile_requested" "$reconcile_started"
  if [ "$reconcile_requested" = true ] && [ "$reconcile_started" != true ]; then
    printf ',"reconcile_error":%s' "$(printf '%s' "$reconcile_error" | json_string)"
  fi
  if [ -n "$warning" ]; then
    printf ',"warning":%s' "$(printf '%s' "$warning" | json_string)"
  else
    printf ',"warning":null'
  fi
  printf '}\n'
  [ "$ok" = true ]
}

cmd_scale() {
  local target="$1" failed=0
  controller_admission_open || return 1
  pool_mode_enabled && { err "manual scale is not available in named-pool mode; edit each pool's fixed capacity and restart the fleet"; return 1; }
  # Server-side validate + clamp. The form's max="20" is presentation-only, so a
  # crafted POST (n=99999) would otherwise drive an unbounded provisioning loop —
  # a container + a minted GitHub registration token per iteration (host / API
  # exhaustion). The autoscale path is already bounded by AUTOSCALE_MAX; bound the
  # manual path with a hard ceiling too.
  case "$target" in ''|*[!0-9]*) err "scale target must be a non-negative integer"; return 1 ;; esac
  local HARD_MAX=64
  [ "$target" -gt "$HARD_MAX" ] && { log "scale: clamping requested $target to hard max $HARD_MAX"; target=$HARD_MAX; }
  # Guard the cache-root shape BEFORE ensure_dirs runs mkdir/chown under it — on every
  # scale path (down/same, not just up), so an unsafe CACHE_ROOT never gets provisioned.
  crf_safe_cache_root >/dev/null 2>&1 || { err "refusing to scale: CACHE_ROOT ($CACHE_ROOT) is unsafe — point it at a dedicated subdir under /mnt/<pool>, not a bare pool/disk/share root or system dir"; return 1; }
  local current
  current="$(current_count)" \
    || { err "could not count managed runners before scaling"; return 1; }
  if [ "$target" -gt "$current" ]; then
    provider_token_ready || { err "no valid $(provider_token_name) configured"; return 1; }
    [ "$CI_PROVIDER" = "gitlab" ] && gitlab_validate_settings || { [ "$CI_PROVIDER" != "gitlab" ] || return 1; }
    gitlab_assert_no_orphan_manager_configs || return 1
    # Growing an active fleet must not clear and rebuild the entire strict
    # firewall. Provision shared resources, then add only newly configured
    # endpoint exceptions (or repair genuinely missing base rules).
    provision_base || return 1
    firewall_prepare_replacement || return 1
    gitlab_cleanup_orphan_sidecars || { err "could not safely clean orphaned GitLab sidecars"; return 1; }
    # Slot numbers are identities, not a dense array. Failed replacements and
    # manually removed containers can leave holes, so fill only as many free
    # indices as needed to reach the requested count.
    local i=1 name all_names placed=0
    while :; do
      current="$(current_count)" \
        || { err "could not recount managed runners while scaling up"; return 1; }
      [ "$current" -lt "$target" ] && [ "$i" -le "$HARD_MAX" ] || break
      name="${NAME_PREFIX}-${i}"
      all_names="$(docker ps -a --format '{{.Names}}')" \
        || { err "could not enumerate Docker containers while selecting a free runner slot"; return 1; }
      if ! grep -qx "$name" <<< "$all_names"; then
        if ! github_target_repo="${repo_targets[placed]:-}" start_one "$i"; then failed=1; break; fi
        placed=$((placed + 1))
      fi
      i=$((i+1))
    done
  elif [ "$target" -lt "$current" ]; then
    # Remove actual highest-numbered slots; count-derived names are wrong when
    # the fleet contains holes (for example {1,4}).
    local c names snapshot id provider role index gen
    names="$(managed_names)" || return 1
    for c in $(printf '%s\n' "$names" | sort -rV); do
      current="$(current_count)" || return 1
      [ "$current" -le "$target" ] && break
      snapshot="$(managed_runner_snapshot "$c")" || { failed=1; break; }
      IFS='|' read -r id provider role index gen <<< "$snapshot"
      controller_slot_needs_retirement "$c" "$id" "$provider" "$index" && continue
      if remove_runner "$c" true "$id" "$provider"; then
        log "removed $c"
      else
        failed=1
        break
      fi
    done
  fi
  current="$(current_count)" \
    || { err "could not count managed runners after scaling"; return 1; }
  log "scaled to $current runner(s)"
  if [ "$current" -ne "$target" ] || [ "$failed" -ne 0 ]; then
    err "scale requested $target runner(s), but the fleet has $current after one or more lifecycle failures"
    return 1
  fi
  if [ "$current" -gt 0 ]; then lifecycle_start || return 1; else lifecycle_stop || return 1; fi
}

cmd_status() {
  local names; names="$(managed_names)"
  if [ "$AUTOSCALE" = true ] && growth_gate_enabled; then
    printf 'growth backpressure: %s\n' "$(growth_gate_status)"
  fi
  local pressure
  if [ "$AUTOSCALE" = true ] && pressure="$(growth_psi_summary)"; then
    printf 'host pressure: %s\n' "$pressure"
  fi
  printf "%-22s %-10s %-8s %-10s %s\n" "NAME" "STATE" "PHASE" "CPU/MEM" "IMAGE"
  [ -z "$names" ] && { echo "(no managed runners)"; return 0; }
  echo "$names" | while read -r c; do
    [ -z "$c" ] && continue
    local st; st="$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null)"
    local cpus mem; cpus="$(docker inspect -f '{{.HostConfig.NanoCpus}}' "$c" 2>/dev/null)"
    mem="$(docker inspect -f '{{.HostConfig.Memory}}' "$c" 2>/dev/null)"
    local image
    image="$(docker inspect -f '{{.Config.Image}}' "$c" 2>/dev/null)"
    printf "%-22s %-10s %-8s %-10s %s\n" "$c" "$st" "$(runner_state "$c")" "$((cpus/1000000000))c/$((mem/1024/1024/1024))g" "$image"
  done
}

json_escape() { sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\000-\037'; }

# Runner and Docker diagnostics are not a trusted redaction boundary. Filter
# both the currently loaded secrets and recognizable CI-token shapes before any
# container/farm/build log reaches the UI or CLI. Quoted Bash substitution keeps
# arbitrary registry-password punctuation literal and out of subprocess argv.
redact_log_stream() {
  local line secret
  while IFS= read -r line || [ -n "$line" ]; do
    for secret in "$ACCESS_TOKEN" "$GITLAB_RUNNER_TOKEN" "$GITLAB_API_TOKEN" "$REGISTRY_TOKEN"; do
      [ "${#secret}" -ge 4 ] && line="${line//"$secret"/[REDACTED]}"
    done
    printf '%s\n' "$line"
  done | sed -E \
    -e 's/([A-Za-z0-9_.@-]{1,64}-)?glrt(r)?-[A-Za-z0-9_.-]{10,507}/[REDACTED_GITLAB_TOKEN]/g' \
    -e 's/github_pat_[A-Za-z0-9_]{10,}/[REDACTED_GITHUB_TOKEN]/g' \
    -e 's/gh[pousr]_[A-Za-z0-9_.-]{10,}/[REDACTED_GITHUB_TOKEN]/g' \
    -e 's/glpat-[A-Za-z0-9_-]{8,}/[REDACTED_GITLAB_TOKEN]/g'
}
# JSON-encode stdin as a string literal (with surrounding quotes), preserving newlines
# as \n — for multi-line log payloads where json_escape's control-char stripping would
# collapse the log into one line.
json_string() {
  local str; str="$(cat)"
  str="${str//\\/\\\\}"; str="${str//\"/\\\"}"
  str="${str//$'\t'/\\t}"; str="${str//$'\r'/\\r}"; str="${str//$'\n'/\\n}"
  str="$(printf '%s' "$str" | tr -d '\000-\010\013\014\016-\037')"
  printf '"%s"' "$str"
}

cmd_image_info_json() {
  # Image facts for the settings page's Runner image tab: existence, id, age,
  # size, base image, and how many managed runners currently run on it.
  local img c sock inspect_sock=""; img="$(effective_image)"
  local id; id="$(docker image inspect -f '{{.Id}}' "$img" 2>/dev/null)"
  # A remote GitLab DinD image intentionally never enters Unraid's host image
  # store. Inspect a live slot daemon before declaring it absent; if no slot has
  # pulled it yet, the source-aware UI still reports it as remotely configured
  # instead of telling the operator to build an unrelated local image.
  if [ -z "$id" ] && [ "$CI_PROVIDER" = gitlab ] && [ "$IMAGE_SOURCE" = remote ]; then
    for c in $(managed_names); do
      [ "$(container_provider "$c")" = gitlab ] || continue
      sock="$(gitlab_socket_path "$c")"
      [ "$sock" != /var/run/docker.sock ] || continue
      id="$(docker --host "unix://$sock" image inspect -f '{{.Id}}' "$img" 2>/dev/null)"
      if [ -n "$id" ]; then inspect_sock="$sock"; break; fi
    done
  fi
  if [ -z "$id" ]; then
    echo "{\"exists\":false,\"provider\":\"$CI_PROVIDER\",\"image\":\"$(echo "$img"|json_escape)\",\"source\":\"$(echo "$IMAGE_SOURCE"|json_escape)\"}"
    return 0
  fi
  local created size
  if [ -n "$inspect_sock" ]; then
    created="$(docker --host "unix://$inspect_sock" image inspect -f '{{.Created}}' "$img")"
    size="$(docker --host "unix://$inspect_sock" image inspect -f '{{.Size}}' "$img")"
  else
    created="$(docker image inspect -f '{{.Created}}' "$img")"
    size="$(docker image inspect -f '{{.Size}}' "$img")"
  fi
  local df="$CFGDIR/Dockerfile.$CI_PROVIDER"
  [ "$CI_PROVIDER" = github ] && [ ! -f "$df" ] && [ -f "$CFGDIR/Dockerfile" ] && df="$CFGDIR/Dockerfile"
  [ -f "$df" ] || df="/usr/local/emhttp/plugins/$PLUGIN/default.$CI_PROVIDER.Dockerfile"
  local base; base="$(grep -m1 '^FROM ' "$df" 2>/dev/null | awk '{print $2}')"
  local inuse=0 cid configured
  for c in $(managed_names); do
    [ "$(container_provider "$c")" = "$CI_PROVIDER" ] || continue
    if [ "$CI_PROVIDER" = gitlab ]; then
      configured="$(grep -m1 '^[[:space:]]*image[[:space:]]*=' "$(gitlab_slot_config_dir "$c")/config.toml" 2>/dev/null | sed 's/^[^=]*=[[:space:]]*"\([^"]*\)".*/\1/')"
      [ "$configured" = "$img" ] || continue
      sock="$(gitlab_socket_path "$c")"
      if [ "$sock" != /var/run/docker.sock ]; then
        cid="$(docker --host "unix://$sock" image inspect -f '{{.Id}}' "$img" 2>/dev/null)"
        [ "$cid" = "$id" ] || continue
      fi
      inuse=$((inuse+1))
    else
      cid="$(docker inspect -f '{{.Image}}' "$c" 2>/dev/null)"
      [ "$cid" = "$id" ] && inuse=$((inuse+1))
    fi
  done
  echo "{\"exists\":true,\"provider\":\"$CI_PROVIDER\",\"image\":\"$(echo "$img"|json_escape)\",\"id\":\"$(echo "$id" | cut -c8-19)\",\"created\":\"$created\",\"size_mb\":$(( ${size:-0}/1024/1024 )),\"base\":\"$(echo "$base"|json_escape)\",\"in_use\":$inuse,\"dockerfile\":\"$(echo "$df"|json_escape)\",\"source\":\"$(echo "$IMAGE_SOURCE"|json_escape)\"}"
}

# "1.5GiB" / "512MiB" / "900kB" -> integer MiB (docker stats human units)
to_mib() {
  echo "$1" | awk '{
    v=$0; sub(/[A-Za-z]+$/,"",v); u=$0; sub(/^[0-9.]+/,"",u);
    if (u ~ /^G/) v*=1024; else if (u ~ /^k/ || u ~ /^K/) v/=1024; else if (u ~ /^B/) v/=1048576;
    printf "%d", v }'
}

memory_limit_bytes() {
  printf '%s' "$1" | awk '
    BEGIN { IGNORECASE=1 }
    {
      if (!match($0, /^[0-9]+([.][0-9]+)?[kmgt]?$/)) { print 0; exit }
      v=$0; u=tolower(substr(v,length(v),1));
      if (u ~ /[kmgt]/) v=substr(v,1,length(v)-1); else u="";
      if (u=="k") v*=1024; else if (u=="m") v*=1048576;
      else if (u=="g") v*=1073741824; else if (u=="t") v*=1099511627776;
      printf "%.0f", v
    }'
}

cmd_queued_refresh() {
  provider_call queued_refresh
}

# Warm dependency caches can contain live SQLite indexes and must only be
# cleared with the fleet stopped. Package-only clearing excludes work/ and
# docker/, which hold runner workspaces and DinD data.
CACHE_PKG_DIRS="cargo-registry cargo-git sccache npm yarn pnpm-store ms-playwright"

# Resolve + validate CACHE_ROOT for destructive/expensive ops (rm -rf in
# cmd_prune_cache / cmd_cache_clear_pkg, chown -R in ensure_dirs). realpath -m
# collapses ../ . and trailing slashes lexically (target need not exist) so the guard
# checks the REAL location, not the raw string. CACHE_ROOT must be a dedicated
# SUBDIRECTORY under a pool/disk — /mnt/<mount>/<subdir> — never a bare mount root: a
# pool root (/mnt/cache), an array disk (/mnt/disk1), a UD device (/mnt/disks), or a
# share root (/mnt/user) all hold the operator's OTHER data (appdata, VM vdisks,
# docker.img, unrelated shares), so rm -rf / chown -R must never target one. The
# legacy shipped default /mnt/github-runner (a dedicated pool) is grandfathered so
# already-configured installs keep working. Echoes the canonical root on success; a
# reason on stderr and returns 1 otherwise.
crf_safe_cache_root() {
  local root
  root="$(realpath -m -- "$CACHE_ROOT" 2>/dev/null)" || { echo unresolvable >&2; return 1; }
  [ "$root" = "/mnt/github-runner" ] && { printf '%s' "$root"; return 0; }   # legacy default — grandfathered
  # System dirs and FUSE user-share roots are always unsafe.
  case "$root" in
    ""|"/"|"/mnt" \
    |"/mnt/user"|"/mnt/user"/*|"/mnt/user0"|"/mnt/user0"/* \
    |"/boot"*|"/usr"*|"/etc"*|"/var"*|"/root"*|"/bin"*|"/sbin"*|"/lib"*)
      echo unsafe >&2; return 1 ;;
  esac
  # Require a dedicated subdirectory, never a bare mount root. Unassigned Devices,
  # remote (SMB/NFS) mounts, and addons expose each device/share as
  # /mnt/<container>/<name>, where that <name> level is ITSELF a mount root holding
  # the operator's data — so for those containers require one level deeper
  # (e.g. /mnt/disks/<dev>/<subdir>), not just /mnt/disks/<dev>. For pools and array
  # disks, /mnt/<pool>/<subdir> (>=2 levels) is the dedicated subdir.
  case "$root" in
    /mnt/disks/*/*|/mnt/remotes/*/*|/mnt/addons/*/*) printf '%s' "$root"; return 0 ;;
    /mnt/disks/*|/mnt/remotes/*|/mnt/addons/*)
      echo "device/remote mount root (point CACHE_ROOT at a subdirectory under it, e.g. ${root%/}/github-runner)" >&2; return 1 ;;
    /mnt/*/*) printf '%s' "$root"; return 0 ;;
    /mnt/*)   echo "bare-mount-root (point CACHE_ROOT at a subdirectory, e.g. /mnt/<pool>/github-runner)" >&2; return 1 ;;
    *)        echo not-under-mnt >&2; return 1 ;;
  esac
}

# Every slot on a host shares the ms-playwright cache, but each `playwright
# install` deletes any browser build whose recorded installation path is absent
# from its own container. Workspaces are per container, so a job pinned to a
# different Playwright version deletes the browser that another slot is running.
# Runners with this mount therefore get PLAYWRIGHT_SKIP_BROWSER_GC=1. Versioned
# build directories then coexist; cache-clear-pkg reclaims them while idle.
crf_cache_mounts_share_playwright() {
  local m
  for m in $CACHE_MOUNTS; do
    case "$m" in ms-playwright:*) return 0 ;; esac
  done
  return 1
}

# Resolve a CACHE_MOUNTS host subdir against the (canonical) cache root and confirm
# it stays UNDER that root — rejecting `../` traversal or absolute paths in the
# space-separated, web-settable CACHE_MOUNTS list before they reach mkdir/chown -R
# (ensure_dirs) or a bind mount into every runner (build_args). Echoes the safe
# absolute path on success; returns 1 (caller logs + skips the entry) otherwise.
crf_safe_mount_subdir() {
  local root real
  root="$(realpath -m -- "$CACHE_ROOT" 2>/dev/null)" || return 1
  real="$(realpath -m -- "$CACHE_ROOT/$1" 2>/dev/null)" || return 1
  case "$real" in "$root"/*) printf '%s' "$real"; return 0 ;; *) return 1 ;; esac
}

# Validate optional user-share bind mounts independently from CACHE_ROOT. Cache,
# workspace, and Docker-in-Docker data must stay on a pool; these mounts expose
# files only to jobs explicitly routed to this farm.
crf_mount_destinations_overlap() {
  local left="$1" right="$2"
  case "$left" in "$right"|"${right%/}/"*) return 0 ;; esac
  case "$right" in "$left"|"${left%/}/"*) return 0 ;; esac
  return 1
}

crf_user_share_mount_config_problem() {
  local spec source rest dest mode cache_spec cache_dest seen_dest seen_source
  local -a share_specs=() cache_specs=() seen_destinations=() seen_sources=()
  case "$USER_SHARE_MOUNTS" in *$'\n'*|*$'\r'*|*$'\t'*)
    echo "USER_SHARE_MOUNTS must be a space-separated, single-line list"; return 1 ;;
  esac
  read -r -a share_specs <<< "$USER_SHARE_MOUNTS"
  read -r -a cache_specs <<< "$CACHE_MOUNTS"
  for spec in "${share_specs[@]}"; do
    case "$spec" in *:*:*) ;; *) echo "USER_SHARE_MOUNTS entry '$spec' must use host-path:container-path:ro|rw"; return 1 ;; esac
    source="${spec%%:*}"; rest="${spec#*:}"; dest="${rest%:*}"; mode="${rest##*:}"
    case "$rest" in *:*:*) echo "USER_SHARE_MOUNTS entry '$spec' contains an unsupported extra colon"; return 1 ;; esac
    printf '%s' "$source" | grep -qE '^/mnt/user/[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)+$' \
      || { echo "USER_SHARE_MOUNTS source must be /mnt/user/<share>/<subdirectory>"; return 1; }
    printf '%s' "$dest" | grep -qE '^/mnt/[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$' \
      || { echo "USER_SHARE_MOUNTS destination must be a safe path under /mnt in the job container"; return 1; }
    case "$source" in *//*|*/../*|*/./*|*/..|*/.)
      echo "USER_SHARE_MOUNTS source must be lexically canonical"; return 1 ;;
    esac
    case "$dest" in *//*|*/../*|*/./*|*/..|*/.)
      echo "USER_SHARE_MOUNTS destination must be lexically canonical"; return 1 ;;
    esac
    case "$mode" in ro|rw) ;; *) echo "USER_SHARE_MOUNTS mode must be ro or rw"; return 1 ;; esac
    for seen_source in "${seen_sources[@]}"; do
      if crf_mount_destinations_overlap "$source" "$seen_source"; then
        echo "USER_SHARE_MOUNTS sources '$source' and '$seen_source' overlap"; return 1
      fi
    done
    for seen_dest in "${seen_destinations[@]}"; do
      if crf_mount_destinations_overlap "$dest" "$seen_dest"; then
        echo "USER_SHARE_MOUNTS destinations '$dest' and '$seen_dest' overlap"; return 1
      fi
    done
    for cache_spec in "${cache_specs[@]}"; do
      cache_dest="${cache_spec#*:}"
      if crf_mount_destinations_overlap "$dest" "$cache_dest"; then
        echo "USER_SHARE_MOUNTS destination '$dest' overlaps CACHE_MOUNTS destination '$cache_dest'"; return 1
      fi
    done
    seen_sources+=( "$source" )
    seen_destinations+=( "$dest" )
  done
  return 0
}

crf_user_share_mount_source() {
  local source="$1" filesystem resolved
  printf '%s' "$source" | grep -qE '^/mnt/user/[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)+$' \
    || { err "user-share mount source must be /mnt/user/<share>/<subdirectory>"; return 1; }
  filesystem="$(findmnt --noheadings --output FSTYPE --target /mnt/user 2>/dev/null)" \
    || { err "user-share mounts require mounted /mnt/user"; return 1; }
  case "$filesystem" in
    fuse*) ;;
    *) err "user-share mount source is not on the /mnt/user filesystem"; return 1 ;;
  esac
  [ -d "$source" ] && [ ! -L "$source" ] \
    || { err "user-share mount source must be an existing directory, not a symlink"; return 1; }
  resolved="$(realpath -e -- "$source" 2>/dev/null)" \
    || { err "user-share mount source cannot be resolved"; return 1; }
  [ "$resolved" = "$source" ] \
    || { err "user-share mount source must resolve to its configured path"; return 1; }
  printf '%s' "$resolved"
}

crf_validate_user_share_mounts() {
  local spec source
  local -a share_specs=()
  crf_user_share_mount_config_problem || return 1
  read -r -a share_specs <<< "$USER_SHARE_MOUNTS"
  for spec in "${share_specs[@]}"; do
    source="${spec%%:*}"
    crf_user_share_mount_source "$source" >/dev/null || return 1
  done
}

cmd_cache_usage_refresh() {
  # du can be slow on a multi-GB cache, so this runs detached and the result is
  # cached; the UI reads the cache and only triggers a refresh when it is stale.
  local root total=0 pkg=0 d n
  root="$(crf_safe_cache_root 2>/dev/null)" || { echo "$(date +%s) -1 0" > "$RUNDIR/cache-usage.cache"; return 0; }
  [ -d "$root" ] || { echo "$(date +%s) 0 0" > "$RUNDIR/cache-usage.cache"; return 0; }
  # Scope the "cache" total to the warm caches — exclude each runner's Docker data
  # root (docker/), the workspace (work/), the image mirror, and DinD logs, which are
  # the fleet's Docker storage (tens of GB per runner), not clearable cache.
  total="$(du -sb --exclude=docker --exclude=docker-evicted --exclude=.retired-staging --exclude=work --exclude=registry-mirror --exclude=dind-logs "$root" 2>/dev/null | cut -f1)"; [ -n "$total" ] || total=-1
  for d in $CACHE_PKG_DIRS; do
    [ -d "$root/$d" ] && { n="$(du -sb "$root/$d" 2>/dev/null | cut -f1)"; pkg=$(( pkg + ${n:-0} )); }
  done
  echo "$(date +%s) ${total:--1} ${pkg:-0}" > "$RUNDIR/cache-usage.cache"
}

cmd_cache_usage_json() {
  local now ts total pkg age=999999
  now=$(date +%s)
  if [ -f "$RUNDIR/cache-usage.cache" ]; then
    read -r ts total pkg < "$RUNDIR/cache-usage.cache"
    age=$(( now - ${ts:-0} ))
  fi
  if [ "$age" -gt 300 ]; then
    ( flock -n 9 || exit 0; "$0" cache-usage-refresh ) 9>"$RUNDIR/cache-usage.lock" >/dev/null 2>&1 &
  fi
  echo "{\"total\":${total:--1},\"pkg\":${pkg:-0},\"age\":$age}"
}

crf_cache_mutation_idle() {
  local active
  active="$(docker ps -a --filter 'label=net.unraid.ci-runner-farm.managed=true' --format '{{.Names}}' 2>/dev/null)" \
    || { err "cannot verify managed runners before clearing cache"; return 1; }
  [ -z "$active" ] \
    || { err "refusing to clear cache while runner/validation containers exist; Stop the fleet and finish Validate first"; return 1; }
  active="$(docker ps -a --filter 'label=net.unraid.ci-runner-farm.sidecar=true' --format '{{.Names}}' 2>/dev/null)" \
    || { err "cannot verify GitLab sidecars before clearing cache"; return 1; }
  [ -z "$active" ] \
    || { err "refusing to clear cache while GitLab sidecars exist; complete Stop/Force forget first"; return 1; }
  active="$(docker ps -a --filter 'label=com.gitlab.gitlab-runner.managed=true' --filter 'label=net.unraid.ci-runner-farm.provider=gitlab' --format '{{.Names}}' 2>/dev/null)" \
    || { err "cannot verify host-socket GitLab executor containers before clearing cache"; return 1; }
  [ -z "$active" ] \
    || { err "refusing to clear cache while GitLab executor containers exist"; return 1; }
  return 0
}

cmd_cache_clear_pkg() {
  # Clear ONLY the warm package caches (never work/ or docker/). Reuses the
  # prune-cache root-shape guard so a misconfigured CACHE_ROOT can't wipe a share.
  local root d removed=0 failed=0
  crf_cache_mutation_idle || { echo '{"ok":false,"error":"cache is in use or fleet state is unavailable"}'; return 1; }
  root="$(crf_safe_cache_root)" || { echo "{\"ok\":false,\"error\":\"unsafe cache root\"}"; return 1; }
  for d in $CACHE_PKG_DIRS; do
    [ -d "$root/$d" ] || continue
    if rm -rf "${root:?}/${d:?}/"* 2>/dev/null; then removed=$((removed+1)); else failed=$((failed+1)); fi
  done
  # The refresh outlives this command; it must not inherit the fleet lock.
  ( exec 8>&-; "$0" cache-usage-refresh ) >/dev/null 2>&1 &
  if [ "$failed" -gt 0 ]; then
    log "cache clear: $failed dir(s) could not be removed under $root"
    echo "{\"ok\":false,\"error\":\"could not remove $failed dir(s)\",\"cleared\":$removed}"; return 1
  fi
  log "package caches cleared ($removed dir(s)) under $root"
  echo "{\"ok\":true,\"cleared\":$removed}"
}

cmd_stats_refresh() {
  provider_call stats_refresh
}

cmd_stats_json() {
  local now cache_provider ts ok fail cancel other total age=999999 first
  now=$(date +%s)
  if [ -f "$RUNDIR/stats.cache" ]; then
    read -r first ts ok fail cancel other total < "$RUNDIR/stats.cache"
    case "$first" in
      github|gitlab) cache_provider="$first" ;;
      *) cache_provider=github; total="$other"; other="$cancel"; cancel="$fail"; fail="$ok"; ok="$ts"; ts="$first" ;;
    esac
    [ "$cache_provider" = "$CI_PROVIDER" ] && age=$(( now - ${ts:-0} )) || { age=999999; ok=0; fail=0; cancel=0; other=0; total=-1; }
  fi
  if [ "$age" -gt 300 ]; then
    ( flock -n 9 || exit 0; "$0" stats-refresh ) 9>"$RUNDIR/stats.lock" >/dev/null 2>&1 &
  fi
  echo "{\"provider\":\"$CI_PROVIDER\",\"ok\":${ok:-0},\"fail\":${fail:-0},\"cancel\":${cancel:-0},\"other\":${other:-0},\"total\":${total:--1},\"age\":$age}"
}

cmd_queued_json() {
  local now cache_provider ts count age=999999 first
  now=$(date +%s)
  if [ -f "$RUNDIR/queued.cache" ]; then
    read -r first ts count < "$RUNDIR/queued.cache"
    case "$first" in github|gitlab) cache_provider="$first" ;; *) cache_provider=github; count="$ts"; ts="$first" ;; esac
    [ "$cache_provider" = "$CI_PROVIDER" ] && age=$(( now - ${ts:-0} )) || { age=999999; count=-1; }
  fi
  # flock, not a plain lock file: the advisory lock is released by the kernel
  # even on SIGKILL/reboot, so a killed refresh can never wedge future refreshes.
  if [ "$age" -gt 60 ]; then
    ( flock -n 9 || exit 0; "$0" queued-refresh ) 9>"$RUNDIR/queued.lock" >/dev/null 2>&1 &
  fi
  echo "{\"provider\":\"$CI_PROVIDER\",\"queued\":${count:--1},\"age\":$age}"
}

# Append one already-escaped recommendation item to the caller's dynamic JSON
# accumulator. Bash dynamic scope lets this remain a tiny serialization helper
# without introducing another mutable file or a dependency on jq.
crf_recommendation_append() {
  local item="$1"
  [ "$recommendation_count" -gt 0 ] && recommendations+=","
  recommendations+="$item"
  recommendation_count=$((recommendation_count + 1))
}

# Advisory-only job-weight and placement recommendations. This reads the live
# usage cache and the last provider queue snapshot; it never changes runner
# labels, pool capacity, configuration, or provider state.
cmd_recommendations_json() {
  local now queue=-1 queue_age=999999 first qts qcount
  local usage_age=999999 usage="" c cpu mem phase job64 started provider project64 jobid joburl64 ref64 refurl64 repo64 pr branch64 runid
  local elapsed started_epoch weight class score reason target history_key history_count history_p95 history_avg history_min history_max history_last
  local busy=0 idle=0 light=0 standard=0 heavy=0
  local jobs='[' job_count=0 recommendations='[' recommendation_count=0
  local item summary confidence heavy_target='' usage_known=false
  local history_keys=0 history_samples=0 history_last_completed=0 history_source=live-heuristic

  now=$(date +%s)

  if [ -f "$RUNDIR/queued.cache" ]; then
    read -r first qts qcount < "$RUNDIR/queued.cache"
    case "$first" in
      github|gitlab) queue="$qcount"; queue_age=$(( now - ${qts:-0} )) ;;
      *) queue="$qts"; queue_age=$(( now - ${first:-0} )) ;;
    esac
    case "$queue" in ''|*[!0-9]*) queue=-1 ;; esac
    # Do not turn an old provider snapshot into a fresh capacity alarm. The
    # age remains visible in the JSON so the UI/operator can distinguish
    # "empty" from "not recently measured".
    [ "$queue_age" -gt 300 ] && queue=-1
  fi

  if [ -f "$RUNDIR/usage.cache" ]; then
    usage="$(cat "$RUNDIR/usage.cache" 2>/dev/null)"
    usage_age=$(( now - $(stat -c %Y "$RUNDIR/usage.cache" 2>/dev/null || echo 0) ))
    [ -n "$usage" ] && [ "$usage_age" -le 30 ] && usage_known=true
  fi

  IFS='|' read -r history_keys history_samples history_last_completed <<< "$(crf_history_summary)"
  case "$history_keys:$history_samples:$history_last_completed" in
    *[!0-9:]*|'') history_keys=0; history_samples=0; history_last_completed=0 ;;
  esac
  [ "$history_samples" -gt 0 ] && history_source=live-historical

  while read -r c cpu mem phase job64 started provider project64 jobid joburl64 ref64 refurl64 repo64 pr branch64 runid; do
    [ -n "$c" ] || continue
    case "$phase" in
      busy) busy=$((busy + 1)) ;;
      idle) idle=$((idle + 1)) ;;
      *) continue ;;
    esac
    [ "$phase" = busy ] || continue

    job="$(_d64 "$job64")"
    elapsed=0
    if [ "$started" != "_" ] && [ -n "$started" ]; then
      started_epoch="$(date -d "$started" +%s 2>/dev/null || echo 0)"
      case "$started_epoch" in ''|*[!0-9]*) started_epoch=0 ;; esac
      [ "$started_epoch" -gt 0 ] && elapsed=$((now - started_epoch))
      [ "$elapsed" -lt 0 ] && elapsed=0
    fi
    IFS='|' read -r history_key history_count history_p95 history_avg history_min history_max history_last \
      <<< "$(crf_history_stats "$provider" "$job")"
    case "$history_count:$history_p95:$history_avg:$history_min:$history_max:$history_last" in
      *[!0-9:]*|'') history_count=0; history_p95=0; history_avg=0; history_min=0; history_max=0; history_last=0 ;;
    esac
    weight="$(crf_recommendation_weight "$job" "$cpu" "$mem" "$elapsed" "$history_p95" "$history_count")"
    IFS='|' read -r class score reason <<< "$weight"
    target="$(crf_recommendation_target_pool "$class")"
    [ "$class" = heavy ] && heavy=$((heavy + 1))
    [ "$class" = standard ] && standard=$((standard + 1))
    [ "$class" = light ] && light=$((light + 1))
    [ "$class" = heavy ] && [ -z "$heavy_target" ] && heavy_target="$target"

    item="{\"runner\":\"$(printf '%s' "$c" | json_escape)\",\"job\":\"$(printf '%s' "$job" | json_escape)\",\"class\":\"$class\",\"score\":$score,\"target_pool\":\"$(printf '%s' "$target" | json_escape)\",\"elapsed_seconds\":$elapsed,\"reason\":\"$(printf '%s' "$reason" | json_escape)\",\"history\":{\"samples\":$history_count,\"p95_seconds\":$history_p95,\"average_seconds\":$history_avg,\"min_seconds\":$history_min,\"max_seconds\":$history_max,\"last_completed\":$history_last}}"
    [ "$job_count" -gt 0 ] && jobs+=","
    jobs+="$item"
    job_count=$((job_count + 1))
  done <<< "$usage"
  jobs+=']'

  # Prefer actionable diagnostics over a generic status line. The queue value
  # is intentionally advisory: the provider may not expose every job eligible
  # for this farm.
  if [ "$queue" -ge 0 ] 2>/dev/null && [ "$queue" -gt 0 ] && [ "$usage_known" = true ] && [ "$idle" -gt 0 ]; then
    item="{\"priority\":\"high\",\"kind\":\"routing\",\"message\":\"The provider reports queued work while $idle runner(s) are not busy; inspect labels, groups, or workflow routing before adding capacity.\"}"
    crf_recommendation_append "$item"
  elif [ "$queue" -ge 0 ] 2>/dev/null && [ "$queue" -gt 0 ] && [ "$usage_known" = true ] && [ "$idle" -eq 0 ]; then
    item="{\"priority\":\"high\",\"kind\":\"capacity\",\"message\":\"$queue queued run(s) and no idle runner is visible; add capacity or raise the pool ceiling after confirming the queue targets this farm.\"}"
    crf_recommendation_append "$item"
  elif [ "$queue" -ge 0 ] 2>/dev/null && [ "$queue" -gt 0 ]; then
    item="{\"priority\":\"medium\",\"kind\":\"telemetry\",\"message\":\"The provider reports $queue queued run(s), but live runner usage is unavailable; refresh telemetry before changing capacity or routing.\"}"
    crf_recommendation_append "$item"
  fi

  if [ "$heavy" -gt 0 ]; then
    if [ "$heavy_target" = unassigned ] || ! pool_mode_enabled; then
      item="{\"priority\":\"medium\",\"kind\":\"placement\",\"message\":\"$heavy heavy job(s) are using the general fleet; create or select a pool with a size-large/large/heavy label and route build-heavy jobs there.\"}"
    else
      item="{\"priority\":\"medium\",\"kind\":\"placement\",\"message\":\"$heavy heavy job(s) observed; route them to the '$heavy_target' pool and keep that pool isolated from short validation work.\"}"
    fi
    crf_recommendation_append "$item"
  fi

  if [ "$job_count" -eq 0 ]; then
    summary="No active jobs in the live sample; historical tracking has $history_samples completed sample(s) across $history_keys job family(ies)."
    confidence=low
  elif [ "$recommendation_count" -eq 0 ]; then
    summary="$job_count active job(s): $light light, $standard standard, $heavy heavy; $history_samples historical sample(s), no immediate capacity or routing warning."
    confidence=medium
  else
    summary="$job_count active job(s): $light light, $standard standard, $heavy heavy; $history_samples historical sample(s), review the advisory actions below."
    confidence=medium
  fi

  recommendations+=']'
  printf '{"version":1,"source":"%s","confidence":"%s","queue":{"count":%s,"age":%s},"usage_age":%s,"history":{"keys":%s,"samples":%s,"last_completed":%s,"retention_days":90},"summary":"%s","recommendations":%s,"jobs":%s}\n' \
    "$history_source" "$confidence" "$queue" "$queue_age" "$usage_age" "$history_keys" "$history_samples" "$history_last_completed" "$(printf '%s' "$summary" | json_escape)" "$recommendations" "$jobs"
}

# Timed (phase-timing.sh): one "op=recycle" line per recycle. The output and
# the exit status are those of the steps.
cmd_recycle() {
  local _tm_start _tm_last _tm_parts rc
  crf_timing_begin
  cmd_recycle_steps "$@"
  rc=$?
  crf_timing_end recycle "$1" "$rc"
  return "$rc"
}

cmd_recycle_steps() {
  runner_starts_allowed || return 1
  crf_storage_start_admit "$1" || { echo '{"ok":false,"error":"storage admission withheld; existing runner preserved"}'; return 1; }
  # Replace one slot without purging its Docker/cache roots. The old provider
  # owns removal ordering; the selected provider owns replacement startup.
  local name="$1" idx old_provider old_gen cur_gen image pool
  local snapshot target_id target_role current_id current_name
  local was_stale=false
  echo "$name" | grep -qE '^ci-runner-([0-9]+|[a-z][a-z0-9-]{0,23}-[0-9]+)$' \
    || { echo '{"ok":false,"error":"bad name"}'; return 1; }
  snapshot="$(managed_runner_snapshot "$name")" \
    || { echo '{"ok":false,"error":"runner is not an owned managed slot"}'; return 1; }
  IFS='|' read -r target_id old_provider target_role idx old_gen <<< "$snapshot"
  if controller_slot_needs_retirement "$name" "$target_id" "$old_provider" "$idx"; then
    echo '{"ok":false,"error":"runner exceeds its live ceiling or is retiring"}'
    return 1
  fi
  pool="$(runner_pool "$name")" \
    || { echo '{"ok":false,"error":"runner pool identity is unavailable"}'; return 1; }
  pool_activate "$pool" \
    || { echo '{"ok":false,"error":"runner belongs to an unavailable pool"}'; return 1; }
  cur_gen="$(crf_confgen)"
  if [ "$old_provider" != "$CI_PROVIDER" ] || [ "$old_gen" != "$cur_gen" ]; then was_stale=true; fi
  crf_timing_mark checks

  local other other_names other_snapshot stale_count
  other_names="$(managed_names)" \
    || { echo '{"ok":false,"error":"could not enumerate managed runners before recycle"}'; return 1; }
  for other in $other_names; do
    [ -n "$other" ] && [ "$other" != "$name" ] || continue
    other_snapshot="$(managed_runner_snapshot "$other")" \
      || { echo '{"ok":false,"error":"another runner failed its ownership check"}'; return 1; }
    on_expected_network "$other" || {
      log "recycle: WARNING — $other is still on a previous network; this slot will join the current one while the drain continues"
      break
    }
  done
  crf_timing_mark inventory

  provider_token_ready \
    || { echo "{\"ok\":false,\"error\":\"no valid $(provider_token_name | json_escape) configured\"}"; return 1; }
  provider_validate_settings \
    || { echo '{"ok":false,"error":"invalid provider settings"}'; return 1; }
  provision_base \
    || { echo '{"ok":false,"error":"provisioning preflight failed (see log)"}'; return 1; }
  if [ "$NETWORK_ISOLATION" != off ] \
     && ! docker network inspect "$RUNNER_NETWORK" >/dev/null 2>&1; then
    echo '{"ok":false,"error":"runner network unavailable"}'; return 1
  fi
  crf_timing_mark provision

  # Add the new GitLab/registry endpoint ahead of the private-range drops while
  # retaining old endpoint rules for busy stale managers.
  firewall_prepare_replacement || {
    echo '{"ok":false,"error":"strict firewall preparation failed"}'; return 1
  }
  gitlab_assert_no_orphan_manager_configs || {
    echo '{"ok":false,"error":"missing GitLab manager identity requires cleanup before recycle"}'; return 1
  }
  gitlab_cleanup_orphan_sidecars || {
    echo '{"ok":false,"error":"could not safely clean orphaned GitLab sidecars"}'; return 1
  }
  crf_timing_mark firewall

  # Validate replacement images before touching the old manager. GitHub can
  # safely pre-mint its short registration token. GitLab must defer config.toml
  # generation until the old manager has unregistered against its old config.
  if [ "$CI_PROVIDER" = gitlab ]; then
    docker image inspect "$GITLAB_RUNNER_IMAGE" >/dev/null 2>&1 \
      || host_docker_pull "$GITLAB_RUNNER_IMAGE" >/dev/null 2>&1 \
      || { echo '{"ok":false,"error":"cannot pull GitLab manager image"}'; return 1; }
    # Exercise a temporary target-equivalent Docker endpoint, generated TOML,
    # registry auth/CA, pull policy, and inert job before touching the old slot.
    # This is intentionally stronger than a host-side image inspection because
    # GitLab DinD owns its own image store and trust configuration.
    gitlab_validate \
      || { echo '{"ok":false,"error":"GitLab replacement validation failed; existing slot was preserved"}'; return 1; }
    gitlab_verify_manager_token "$name" \
      || { echo '{"ok":false,"error":"GitLab rejected the replacement runner token/system ID; existing slot was preserved"}'; return 1; }
    image="$(effective_image)"
  else
    # A GitLab manager may drain for up to 24 hours, while a GitHub runner
    # registration token expires after one hour. Prove the PAT permission now,
    # but mint the token used by Docker only after the old slot is gone.
    github_replacement_preflight "$idx" \
      || { echo '{"ok":false,"error":"cannot verify GitHub replacement permission"}'; return 1; }
    image="$(effective_image)"
  fi
  crf_timing_mark preflight
  if ! recycle_image_preflight "$image"; then
    if [ "$IMAGE_SOURCE" = remote ]; then
      echo '{"ok":false,"error":"cannot pull replacement image"}'
    else
      echo '{"ok":false,"error":"built-in replacement image is unavailable"}'
    fi
    return 1
  fi
  crf_timing_mark image

  # Replacement preflight may take minutes. Re-resolve both directions without
  # trusting the mutable name before crossing the destructive boundary. Labels
  # themselves are immutable for a container ID and were validated above.
  current_id="$(docker inspect -f '{{.Id}}' "$name" 2>/dev/null || true)"
  current_name="$(docker inspect -f '{{.Name}}' "$target_id" 2>/dev/null || true)"
  if [ "$current_id" != "$target_id" ] || [ "$current_name" != "/$name" ]; then
    echo '{"ok":false,"error":"runner changed during replacement preflight; retry"}'
    return 1
  fi

  # Preparation may be slow; recheck before retiring the verified old owner.
  crf_storage_start_admit "$name" || { echo '{"ok":false,"error":"storage admission changed; existing runner preserved"}'; return 1; }
  controller_runner_bridge_ready || { echo '{"ok":false,"error":"runner bridge unavailable; existing runner preserved"}'; return 1; }
  crf_timing_mark recheck
  if ! remove_runner "$name" false "$target_id" "$old_provider"; then
    echo '{"ok":false,"error":"remove or provider cleanup failed; replacement was not started"}'
    return 1
  fi

  # Never start a replacement over a name that an external Docker client claimed
  # while the old immutable ID was draining or unregistering.
  if docker inspect "$target_id" >/dev/null 2>&1; then
    echo '{"ok":false,"error":"remove returned but the original runner still exists"}'; return 1
  fi
  current_id="$(docker inspect -f '{{.Id}}' "$name" 2>/dev/null || true)"
  if [ -n "$current_id" ]; then
    echo '{"ok":false,"error":"runner name was claimed during replacement; refusing to overwrite it"}'; return 1
  fi
  crf_timing_mark remove

  log "recycling $name (provider $old_provider -> $CI_PROVIDER)"
  if [ "$CI_PROVIDER" = gitlab ]; then
    if ! start_one "$idx"; then
      echo '{"ok":false,"error":"removed but GitLab replacement failed to start"}'; return 1
    fi
  else
    if ! build_args "$idx"; then
      echo '{"ok":false,"error":"removed but the GitHub replacement could not be prepared (registration token or workspace; see log)"}'; return 1
    fi
    # Capture the real docker error (don't swallow it): an image-pull failure,
    # a port collision, or a rejected resource limit was otherwise lost behind
    # the generic message below, with the old runner already removed. Keep it in
    # a variable rather than a temp file so a full RUNDIR cannot stop the
    # replacement from being attempted at all. Docker diagnostics are untrusted,
    # so the detail is redacted on the way to the log.
    local rout
    crf_timing_mark prepare
    layer_integrity_precreate "$name"
    crf_timing_mark layer_scan
    if rout="$(run_owned_github_container "$idx" 2>&1 >/dev/null)"; then :; else
      err "recycle: docker run failed:"
      printf '%s\n' "$rout" | redact_log_stream >&2
      clear_args_tmpdir
      echo '{"ok":false,"error":"removed but not recreated"}'; return 1
    fi
    clear_args_tmpdir
  fi
  crf_timing_mark run

  # Verify final state without converting a failed Docker inspect into zero.
  # A live fleet is finalized additively; obsolete tagged rules are retired only
  # after Stop leaves no managed runner, so this call can never open a clear/readd
  # gap underneath the replacement that just started.
  if [ "$was_stale" = true ] && [ "$NETWORK_ISOLATION" = strict ]; then
    stale_count="$(count_stale_runners)" \
      || { echo '{"ok":false,"error":"replacement started, but stale-runner verification failed"}'; return 1; }
    if [ "$stale_count" -eq 0 ] && ! firewall_apply; then
      echo '{"ok":false,"error":"replacement started, but strict firewall finalization failed"}'
      return 1
    fi
  fi
  echo '{"ok":true}'
}

cmd_force_forget_gitlab() {
  local name="$1"
  # Validate the target before changing fleet-wide daemon state. A stale UI
  # request or fixed-name collision must be a side-effect-free failure.
  gitlab_force_forget_target_ready "$name" || return 1
  boot_autostart_stop || return 1
  recommendation_history_stop || return 1
  autoscale_stop || return 1
  imageupdate_stop || return 1
  lifecycle_stop || return 1
  reconcile_stop || return 1
  gitlab_force_forget_local "$name" || return 1
  log "WARNING: locally forgot $name without contacting GitLab; remove any lingering offline manager from the GitLab UI"
}

cmd_logs_tail() {
  local name="$1" count="${2:-150}" snapshot id rc
  case "$count" in ''|*[!0-9]*) return 1 ;; esac
  [ "$count" -ge 1 ] 2>/dev/null && [ "$count" -le 2000 ] 2>/dev/null || return 1
  snapshot="$(managed_runner_snapshot "$name")" || return 1
  id="${snapshot%%|*}"
  docker logs --tail "$count" "$id" 2>&1 | redact_log_stream
  rc="${PIPESTATUS[0]}"
  return "$rc"
}

# base64 a value for the space-delimited cache (empty -> "_" placeholder); _d64 reverses.
_b64() { local v; v="$(printf '%s' "$1" | base64 -w0 2>/dev/null)"; printf '%s' "${v:-_}"; }
_d64() { [ "$1" = "_" ] && return 0; printf '%s' "$1" | base64 -d 2>/dev/null; }
_uu()  { [ "$1" = "_" ] && return 0; printf '%s' "$1"; }

cmd_usage_refresh() {
  # Everything the 5s status poll would otherwise fork per runner, computed ONCE
  # out-of-band: batched docker stats (cpu/mem), the unified phase, and — for busy
  # runners — the job context. cmd_status_json then paints from this cache + a single
  # batched inspect, so the hot path no longer runs docker logs/exec per runner.
  # Line (all free-form values are base64):
  # name cpu mem phase job started provider project job_id job_url ref ref_url
  # repo pr branch run_id. The final four GitHub fields remain for UI/API
  # compatibility while the provider-neutral fields work for both adapters.
  # Also refresh the status-envelope verdicts here, OFF the poll hot path: cache the
  # cache-root (df) warning and keep the public-repo security cache warm, so
  # cmd_status_json never runs df or the per-repo curls inline (and there's no
  # unlocked stampede — this refresher is flock-guarded via usage.lock).
  cache_root_problem > "$RUNDIR/warn.cache" 2>/dev/null
  # Write the public-repo security verdict to a cache the poll reads (empty when
  # there's nothing to warn about, which also clears a stale warning after the config
  # is fixed) — so cmd_status_json never runs the per-repo curls on its own hot path.
  public_repo_problem > "$RUNDIR/sec.cache" 2>/dev/null
  local names previous_usage current_usage usage_now
  names="$(managed_names)"
  [ -n "$names" ] || { : > "$RUNDIR/usage.cache"; return 0; }
  previous_usage="$(cat "$RUNDIR/usage.cache" 2>/dev/null || true)"
  usage_now="$(date +%s)"
  local statsraw stats_targets="" c provider stat_target
  : > "$RUNDIR/usage.targets.tmp"
  # GitHub work runs in the managed container itself. In isolated GitLab mode,
  # work runs under the outer DinD sidecar cgroup, so sidecar stats represent
  # the aggregate job+services+daemon slot. Host-socket jobs cannot be safely
  # attributed among managers and intentionally report usage unavailable.
  for c in $names; do
    provider="$(container_provider "$c")"
    stat_target="$("${provider}_usage_stat_target" "$c")"
    printf '%s %s %s\n' "$c" "$provider" "$stat_target" >> "$RUNDIR/usage.targets.tmp"
    [ "$stat_target" != _ ] && stats_targets="$stats_targets $stat_target"
  done
  # shellcheck disable=SC2086  # stats_targets is a validated container-name list assembled above
  [ -n "$stats_targets" ] && statsraw="$(docker stats --no-stream --format '{{.Name}}|{{.CPUPerc}}|{{.MemUsage}}' $stats_targets 2>/dev/null)"
  : > "$RUNDIR/usage.cache.tmp"
  for c in $names; do
    [ -z "$c" ] && continue
    local srow cpu="-1" mem_mib=-1 targetrow phase
    targetrow="$(grep -m1 -- "^${c} " "$RUNDIR/usage.targets.tmp")"
    read -r _ provider stat_target <<< "$targetrow"
    if [ "$stat_target" != _ ]; then
      srow="$(grep -m1 -- "^${stat_target}|" <<< "$statsraw")"
      cpu="$(printf '%s' "$srow" | cut -d'|' -f2 | tr -d '%' | grep -oE '^[0-9]+(\.[0-9]+)?' | head -1)"; cpu="${cpu:--1}"
      [ -n "$srow" ] && mem_mib="$(to_mib "$(printf '%s' "$srow" | cut -d'|' -f3 | awk -F' / ' '{print $1}')")"
    fi
    phase="$(runner_state "$c")"
    local job="" jstarted="_" project="" job_id="_" job_url="" ref="" ref_url=""
    local jrepo="" jpr="_" jbranch="" jrun="_"
    if [ "$phase" = "busy" ]; then
      "${provider}_usage_context" "$c"
    fi
    printf '%s %s %s %s %s %s %s %s %s %s %s %s %s %s %s %s\n' \
      "$c" "${cpu:-0}" "${mem_mib:-0}" "$phase" "$(_b64 "$job")" "$jstarted" "$provider" \
      "$(_b64 "$project")" "$job_id" "$(_b64 "$job_url")" "$(_b64 "$ref")" "$(_b64 "$ref_url")" \
      "$(_b64 "$jrepo")" "$jpr" "$(_b64 "$jbranch")" "$jrun" >> "$RUNDIR/usage.cache.tmp"
  done
  current_usage="$(cat "$RUNDIR/usage.cache.tmp" 2>/dev/null || true)"
  crf_history_record_snapshot "$previous_usage" "$current_usage" "$usage_now" || \
    log "recommendation history update was deferred; live usage remains authoritative"
  mv "$RUNDIR/usage.cache.tmp" "$RUNDIR/usage.cache" 2>/dev/null
  rm -f "$RUNDIR/usage.targets.tmp"
}

# The job-completed hook writes one fixed-shape record per slot into the slot's
# host-visible log folder. A job can write there too, so only an exact shape is
# reported; anything else counts as an unreadable record.
CRF_STORE_BUDGET_RECORD='^\{"schema":1,"at":[0-9]{1,12},"budget_bytes":[0-9]{1,16},"before_bytes":[0-9]{1,16},"after_bytes":[0-9]{1,16},"other_bytes":[0-9]{1,16},"evicted_images":[0-9]{1,6},"evicted_images_total":[0-9]{1,9},"skipped_in_use":[0-9]{1,6},"build_cache_pruned":(true|false),"over_budget":(true|false),"complete":(true|false)\}$'
crf_store_budget_status_json() {
  local names="$1" c record slots=0 reporting=0 over=0 unreadable=0 evicted=0 total=0 runners="" first=1 value
  local budget="${DOCKER_STORE_BUDGET_GIB:-0}"
  case "$budget" in ''|*[!0-9]*) budget=0 ;; esac
  for c in $names; do
    [ -n "$c" ] || continue
    case "$c" in .*|*[!A-Za-z0-9._-]*) continue ;; esac
    slots=$((slots + 1))
    record="$CACHE_ROOT/dind-logs/$c/store-budget/state.json"
    [ -f "$record" ] && [ ! -L "$record" ] || continue
    # A job could swap in a FIFO or device; never follow or block on it.
    value="$(dd if="$record" bs=1024 count=1 iflag=nofollow,nonblock 2>/dev/null | head -n 1)"
    if ! [[ "$value" =~ $CRF_STORE_BUDGET_RECORD ]]; then unreadable=$((unreadable + 1)); continue; fi
    reporting=$((reporting + 1))
    [[ "$value" == *'"over_budget":true'* ]] && over=$((over + 1))
    [[ "$value" =~ \"evicted_images\":([0-9]+) ]] && evicted=$((evicted + 10#${BASH_REMATCH[1]}))
    [[ "$value" =~ \"evicted_images_total\":([0-9]+) ]] && total=$((total + 10#${BASH_REMATCH[1]}))
    [ "$first" -eq 1 ] || runners+=","
    runners+="\"$c\":$value"; first=0
  done
  printf '{"budget_gib":%s,"slots":%s,"reporting":%s,"over_budget":%s,"unreadable":%s,"evicted_images_last":%s,"evicted_images_total":%s,"runners":{%s}}' \
    "$((10#$budget))" "$slots" "$reporting" "$over" "$unreadable" "$evicted" "$total" "$runners"
}

cmd_status_json() {
  local names; names="$(managed_names)"
  # Per-runner cpu/mem/phase/job all come from a background-refreshed cache (see
  # cmd_usage_refresh) so this 5s-per-tab call makes just TWO docker calls total (the
  # `docker ps` in managed_names + one batched inspect for live state and resource
  # limits), never per runner; trigger a cache refresh when stale.
  local usage="" uage=999 nowu
  nowu=$(date +%s)
  if [ -f "$RUNDIR/usage.cache" ]; then
    usage="$(cat "$RUNDIR/usage.cache" 2>/dev/null)"
    uage=$(( nowu - $(stat -c %Y "$RUNDIR/usage.cache" 2>/dev/null || echo 0) ))
  fi
  # Trigger the background refresh whenever the cache is stale — even with an EMPTY
  # fleet, so the cache-root (df) and public-repo security warnings stay fresh during
  # first-time setup (before any runner exists), which is exactly when they matter.
  # Decouple the refresh cadence from the 5s poll for LARGE fleets: cmd_usage_refresh
  # runs one `docker exec` per runner (runner_state), so re-firing every poll would
  # saturate the daemon at scale. Small fleets stay snappy (4s); fleets above the UI's
  # 20-runner max throttle to ~9s, trading slightly staler cpu/mem bars for roughly
  # half the background docker load.
  local rthresh=4; [ "$(printf '%s\n' "$names" | grep -c .)" -gt 20 ] && rthresh=9
  if [ "$uage" -gt "$rthresh" ]; then
    ( flock -n 9 || exit 0; "$0" usage-refresh ) 9>"$RUNDIR/usage.lock" >/dev/null 2>&1 &
  fi
  # ONE batched inspect for the whole fleet's live state + cpu/mem limits (perf: was
  # three separate docker inspects per runner). {{.Name}} carries a leading '/'.
  local inspraw="" cur_gen stalec=0 side_names inspect_names
  cur_gen="$(crf_confgen)"
  side_names="$(docker ps -a --filter 'label=net.unraid.ci-runner-farm.sidecar=true' --format '{{.Names}}' 2>/dev/null)"
  inspect_names="$names $side_names"
  # shellcheck disable=SC2086  # $names is intentionally word-split into one arg per runner
  [ -n "$names" ] && inspraw="$(docker inspect -f '{{.Name}}|{{.State.Status}}|{{.HostConfig.NanoCpus}}|{{.HostConfig.Memory}}|{{index .Config.Labels "net.unraid.ci-runner-farm.confgen"}}|{{index .Config.Labels "net.unraid.ci-runner-farm.provider"}}|{{index .Config.Labels "net.unraid.ci-runner-farm.pool"}}' $inspect_names 2>/dev/null)"
  local out="["; local first=1
  for c in $names; do
    [ -z "$c" ] && continue
    local irow st cpus mem cgen row_provider row_pool expected_gen stale=false
    # {{.Name}} carries a leading '/', so field 1 is "/name"; split the pipe-delimited
    # inspect row with one read builtin instead of three cut subshells per runner.
    irow="$(grep -m1 -E "^/?${c}\|" <<< "$inspraw")"
    IFS='|' read -r _ st cpus mem cgen row_provider row_pool <<< "$irow"
    [ "$row_provider" = gitlab ] || row_provider=github
    [ "$row_pool" = '<no value>' ] && row_pool=""
    row_pool="${row_pool:-default}"
    "${row_provider}_status_resources" "$c" "$inspraw"
    # Any managed runner whose baked-config fingerprint differs from the current
    # cfg predates a change. Include stopped fail-closed managers: hiding them
    # would make the UI claim migration is complete while unregister/retry work
    # is still outstanding.
    expected_gen="$(expected_runner_confgen "$c" 2>/dev/null || true)"
    [ -n "$expected_gen" ] || expected_gen="$cur_gen"
    [ "$cgen" != "$expected_gen" ] && { stale=true; stalec=$((stalec+1)); }
    # phase + cpu/mem usage + job context: all from the background cache line
    # New cache rows contain provider-neutral metadata followed by the legacy
    # GitHub fields; pre-provider cache rows are accepted for a seamless upgrade.
    local urow live_provider="$row_provider" phase="starting" cpu_pct=-1 mem_used_mib=-1
    local job="" jstarted="" project="" job_id="" job_url="" ref="" ref_url=""
    local jrepo="" jpr="" jbranch="" jrun=""
    urow="$(grep -m1 -- "^${c} " <<< "$usage")"
    if [ -n "$urow" ]; then
      # shellcheck disable=SC2086  # deliberate positional split of the fixed cache line
      set -- $urow
      if { [ "${7:-}" = github ] || [ "${7:-}" = gitlab ]; } \
         && [ "$#" -ge 16 ] && [ "$7" = "$live_provider" ]; then
        cpu_pct="$2"; mem_used_mib="$3"; phase="$4"; job="$(_d64 "$5" | json_escape)"; jstarted="$(_uu "$6")"
        project="$(_d64 "$8" | json_escape)"; job_id="$(_uu "$9")"
        job_url="$(_d64 "${10}" | json_escape)"; ref="$(_d64 "${11}" | json_escape)"; ref_url="$(_d64 "${12}" | json_escape)"
        jrepo="$(_d64 "${13}" | json_escape)"; jpr="$(_uu "${14}")"
        jbranch="$(_d64 "${15}" | json_escape)"; jrun="$(_uu "${16}")"
      elif [ "${7:-}" != github ] && [ "${7:-}" != gitlab ] \
           && [ "$live_provider" = github ] && [ "$#" -ge 10 ]; then
        # Pre-provider cache rows are valid only for live GitHub containers.
        # Derive the provider-neutral URLs so compatibility consumers receive
        # the same fields as newly refreshed rows.
        cpu_pct="$2"; mem_used_mib="$3"; phase="$4"; job="$(_d64 "$5" | json_escape)"; jstarted="$(_uu "$6")"
        jrepo="$(_d64 "$7" | json_escape)"; jpr="$(_uu "$8")"
        jbranch="$(_d64 "$9" | json_escape)"; jrun="$(_uu "${10}")"
        project="$jrepo"; job_id="$jrun"
        [ -n "$jrepo" ] && [ "$jrun" != _ ] && job_url="https://github.com/$jrepo/actions/runs/$jrun"
        if [ "$jpr" != _ ] && [ -n "$jpr" ]; then
          ref="PR #$jpr"; ref_url="https://github.com/$jrepo/pull/$jpr"
        else
          ref="$jbranch"
          [ -n "$jrepo" ] && [ -n "$jbranch" ] && ref_url="https://github.com/$jrepo/tree/$(urlencode "$jbranch")"
        fi
      fi
    fi
    case "$cpu_pct" in ''|*[!0-9.-]*) cpu_pct=-1 ;; esac
    case "$mem_used_mib" in ''|*[!0-9-]*) mem_used_mib=-1 ;; esac
    case "$jpr" in *[!0-9]*) jpr="" ;; esac
    case "$jrun" in *[!0-9]*) jrun="" ;; esac
    case "$job_id" in *[!0-9]*) job_id="" ;; esac
    [ $first -eq 0 ] && out+=","
    out+="{\"name\":\"$(echo "$c"|json_escape)\",\"provider\":\"$row_provider\",\"pool\":\"$(printf '%s' "$row_pool"|json_escape)\",\"state\":\"${st:-unknown}\",\"phase\":\"$phase\",\"job\":\"${job}\",\"job_started\":\"${jstarted}\",\"project\":\"${project}\",\"job_id\":\"${job_id}\",\"job_url\":\"${job_url}\",\"ref\":\"${ref}\",\"ref_url\":\"${ref_url}\",\"repo\":\"${jrepo}\",\"pr\":\"${jpr}\",\"branch\":\"${jbranch}\",\"run_id\":\"${jrun}\",\"cpus\":$(( ${cpus:-0}/1000000000 )),\"mem_gb\":$(( ${mem:-0}/1024/1024/1024 )),\"cpu_pct\":${cpu_pct:-0},\"mem_used_mib\":${mem_used_mib:-0},\"stale\":${stale}}"
    first=0
  done
  out+="]"
  local store_budget; store_budget="$(crf_store_budget_status_json "$names")"
  local as="off"; [ "$AUTOSCALE" = "true" ] && as="$(autoscale_status)"
  local growth=""
  if [ "$AUTOSCALE" = true ] && growth_gate_enabled; then
    growth="; growth backpressure: $(growth_gate_status | json_escape)"
  fi
  local pressure
  if [ "$AUTOSCALE" = true ] && pressure="$(growth_psi_summary)"; then
    growth+="; host pressure: $(printf '%s' "$pressure" | json_escape)"
  fi
  local iu="off"; [ "$IMAGE_AUTOUPDATE" = "true" ] && iu="$(imageupdate_status) (every $((IMAGE_AUTOUPDATE_INTERVAL/60))m)"
  local warn; warn="$(cat "$RUNDIR/warn.cache" 2>/dev/null | json_escape)"
  # Read the security verdict from cache (written by cmd_usage_refresh) — never call
  # public_repo_problem inline here: on a cold/expired cache that would run the
  # per-repo GitHub curls on the poll's own response path and stall it.
  local sec; sec="$(cat "$RUNDIR/sec.cache" 2>/dev/null | json_escape)"
  local configured="$RUNNER_COUNT" pools='[]' rec pool pfirst=1 pcount labels pimage pjson='['
  if pool_mode_enabled && pool_config_validate "$RUNNER_MODE" "$RUNNER_POOLS" "$GH_SCOPE" "$CI_PROVIDER"; then
    configured=0
    while IFS= read -r rec; do
      pool="$(printf '%s' "$rec" | cut -d'|' -f2)"; pcount="$(pool_fixed "$pool")"
      labels="$(pool_effective_labels "$pool")"; pimage="$(pool_image "$pool")"
      configured=$((configured+pcount))
      [ "$pfirst" -eq 0 ] && pjson+=','
      pjson+="{\"id\":\"$(printf '%s' "$pool"|json_escape)\",\"labels\":\"$(printf '%s' "$labels"|json_escape)\",\"configured\":${pcount},\"image\":\"$(printf '%s' "$pimage"|json_escape)\"}"
      pfirst=0
    done < <(pool_records)
    pools="${pjson}]"
  fi
  local recommendations; recommendations="$(cmd_recommendations_json 2>/dev/null)"
  [ -n "$recommendations" ] || recommendations='{"version":1,"source":"live-heuristic","confidence":"low","queue":{"count":-1,"age":999999},"usage_age":999999,"history":{"keys":0,"samples":0,"last_completed":0,"retention_days":90},"summary":"Recommendation data is temporarily unavailable.","recommendations":[],"jobs":[]}'
  local graceful=false pending=false
  legacy_drain_enabled && graceful=true
  legacy_drain_pending && pending=true
  echo "{\"provider\":\"$CI_PROVIDER\",\"mode\":\"$RUNNER_MODE\",\"count\":$(echo "$names" | grep -c . ),\"configured\":${configured},\"token\":$(pool_tokens_ready 2>/dev/null && echo true || echo false),\"autoscale\":\"${as} [${AUTOSCALE_MIN}-${AUTOSCALE_MAX}, buffer ${AUTOSCALE_MIN_IDLE}]${growth}\",\"image_autoupdate\":\"$(echo "$iu" | json_escape)\",\"warning\":\"${warn}\",\"security\":\"${sec}\",\"stale\":${stalec},\"graceful_stop\":${graceful},\"graceful_stop_pending\":${pending},\"pools\":${pools},\"recommendations\":${recommendations},\"docker_store_budget\":${store_budget},\"runners\":${out}}"
}

# Aggregate-only status for the Main -> Dashboard nchan widget: {count,up,busy,idle}.
# Deliberately OMITS the per-runner repo/branch/pr/run_id/job detail that status-json
# carries: the nchan "/sub/<channel>" endpoint is served by Unraid's nginx WITHOUT the
# webGUI login (nchan_authorize_request is commented out in stock locations.conf), so a
# payload pushed there is readable by any client that can reach the box — we must not
# broadcast private repo/job metadata to the whole LAN. The widget only renders these
# counts anyway. One batched inspect + the shared usage cache; triggers the same
# background refresh as status-json so busy/idle stay fresh when only the tile is open.
cmd_dashboard_json() {
  local names up=0 busy=0 idle=0 c st ph usage uage nowu inspraw rthresh
  names="$(managed_names)"
  nowu=$(date +%s); uage=999
  [ -f "$RUNDIR/usage.cache" ] && uage=$(( nowu - $(stat -c %Y "$RUNDIR/usage.cache" 2>/dev/null || echo 0) ))
  rthresh=4; [ "$(printf '%s\n' "$names" | grep -c .)" -gt 20 ] && rthresh=9
  [ "$uage" -gt "$rthresh" ] && ( flock -n 9 || exit 0; "$0" usage-refresh ) 9>"$RUNDIR/usage.lock" >/dev/null 2>&1 &
  usage="$([ -f "$RUNDIR/usage.cache" ] && cat "$RUNDIR/usage.cache" 2>/dev/null)"
  # shellcheck disable=SC2086  # $names is intentionally word-split into one arg per runner
  [ -n "$names" ] && inspraw="$(docker inspect -f '{{.Name}}|{{.State.Status}}' $names 2>/dev/null)"
  for c in $names; do
    [ -n "$c" ] || continue
    st="$(grep -m1 -E "^/?${c}\|" <<< "$inspraw" | cut -d'|' -f2)"
    [ "$st" = running ] || continue
    up=$((up+1))
    ph="$(grep -m1 -- "^${c} " <<< "$usage" | awk '{print $4}')"
    case "$ph" in busy) busy=$((busy+1)) ;; idle) idle=$((idle+1)) ;; esac
  done
  printf '{"count":%s,"up":%s,"busy":%s,"idle":%s}\n' "$(printf '%s\n' "$names" | grep -c .)" "$up" "$busy" "$idle"
}

cmd_logs() {
  local index="${1:-1}" count="${2:-100}" name snapshot id rc
  case "$index:$count" in *[!0-9:]*) return 1 ;; esac
  [ "$index" -ge 1 ] 2>/dev/null && [ "$count" -ge 1 ] 2>/dev/null \
    && [ "$count" -le 2000 ] 2>/dev/null || return 1
  name="${NAME_PREFIX}-${index}"
  snapshot="$(managed_runner_snapshot "$name")" || return 1
  id="${snapshot%%|*}"
  docker logs --tail "$count" -f "$id" 2>&1 | redact_log_stream
  rc="${PIPESTATUS[0]}"
  return "$rc"
}

cmd_validate() {
  local PODMAN_POOL_STORAGE="${PODMAN_POOL_STORAGE:-false}"
  case "${1:-}" in
    '') ;;
    --pooled-podman) PODMAN_POOL_STORAGE=true ;;
    *) err "validate accepts only --pooled-podman"; return 1 ;;
  esac
  [ "$#" -le 1 ] || { err "validate received extra arguments"; return 1; }
  validate_runner_mode || { err "$POOL_CONFIG_ERROR"; return 1; }
  local rec pool failed=0
  if pool_mode_enabled; then
    while IFS= read -r rec; do
      pool="$(printf '%s' "$rec" | cut -d'|' -f2)"
      pool_activate "$pool" || { failed=1; continue; }
      log "validating provider contract for pool $pool with image $(effective_image)"
      provider_call validate || failed=1
    done < <(pool_records)
    return "$failed"
  fi
  pool_activate default
  provider_call validate
}

# Clear the plugin's caches under CACHE_ROOT. Two independent safeguards: (1) the
# root must pass crf_safe_cache_root — a dedicated subdir under a pool/disk, never a
# bare pool/disk/share root or system dir; and (2) even then we delete ONLY the
# subdirectories this plugin creates, never a wholesale "$root"/* glob — so a
# mis-pointed root can't take out unrelated data that shares the pool.
cmd_prune_cache() {
  # Guard + canonicalize the root, then delete ONLY the subdirectories THIS plugin
  # creates under it — the warm package caches, each runner's DinD data root +
  # workspace, the image mirror, the DinD logs, and the generated daemon config.
  # NEVER a bare "$root"/* glob: even if CACHE_ROOT is somehow mis-pointed at a
  # shared location, prune then cannot wipe unrelated data (appdata, VMs, other
  # shares) that happens to sit alongside our subdirs on the same pool.
  local root d m dirs removed=0
  crf_cache_mutation_idle || return 1
  root="$(crf_safe_cache_root)" || { err "refusing to prune-cache: CACHE_ROOT='$CACHE_ROOT' is unsafe (system dir, share/pool root, or unresolvable — point it at /mnt/<pool>/<subdir>)"; return 1; }
  # The managed-fleet check cannot exclude an unrelated container using a
  # retired pooled store. Reuse the full container/mount reference fence.
  if [ -e "$root/work" ] || [ -L "$root/work" ]; then
    [ ! -L "$root/work" ] && [ "$(realpath -e -- "$root/work")" = "$root/work" ] || return 1
    github_pooled_slot_unreferenced "$root/work" || return 1
  fi
  dirs="docker docker-evicted work dind-logs gitlab-cache gitlab-sockets registry-mirror $CACHE_PKG_DIRS"
  for m in $CACHE_MOUNTS; do dirs="$dirs ${m%%:*}"; done
  for d in $dirs; do
    case "$d" in ''|.|..|*/*) continue ;; esac   # simple child names only — never a path/traversal
    [ -e "$root/$d" ] && { rm -rf "${root:?}/${d:?}" && removed=$((removed+1)); }
  done
  rm -f "${root:?}/dind-daemon.json" 2>/dev/null
  log "cache pruned ($removed dir(s)) under $root"
}

# Core mounts the cache root into this controller so the engine can manage
# its children. That exact bind is not a storage consumer. Keep all other
# sources and destinations, including a bind that shadows a cache subfolder.
crf_controller_mount_references() {
  local id="$1" root="$2" record type source target extra found=false
  [[ "$id" =~ ^[0-9a-f]{64}$ && "$root" = /* && "$root" != / ]] || return 1
  [ "$(realpath -e -- "$root")" = "$root" ] || return 1
  record="$(timeout -k 2 10 docker inspect --format '{{.Id}}|{{index .Config.Labels "net.unraid.plugin.id"}}/{{index .Config.Labels "net.unraid.plugin.workload.id"}}{{range .Mounts}}{{printf "\n%s|%s|%s" .Type .Source .Destination}}{{end}}' "$id")" || return 1
  [ "${record%%$'\n'*}" = "$id|ci-runner-farm/controller" ] || return 1
  [ "$record" != "${record#*$'\n'}" ] || return 1
  while IFS='|' read -r type source target extra; do
    [[ -n "$type" && "$target" = /* && -z "$extra" ]] || return 1
    if [[ "$type" = bind && "$source" = "$root" && "$target" = "$root" ]]; then
      [ "$found" = false ] || return 1
      found=true
      continue
    fi
    [ -z "$source" ] || printf '%s\n' "$source"
    printf '%s\n' "$target"
  done <<< "${record#*$'\n'}"
  [ "$found" = true ]
}

# findmnt reports a bind-mounted namespace file's root as TYPE:[INODE].
CRF_NSFS_ROOT_RE='^[a-z_]+:\[[0-9]+\]$'

# The native controller shares the host PID namespace but has a private mount
# namespace. Keep host-only mounts and resolve bind aliases of the cache store
# using filesystem identity and the root within the filesystem.
crf_native_host_mount_references() {
  local root="$1" bind_mounts="${2:-}" table target device fsroot extra cache_target='' relative backing_target backing_path
  local i j cache_index='' anchor_count=0
  local -a devices=() targets=() fsroots=() nested=()
  table="$(findmnt -N 1 -rn -o TARGET,MAJ:MIN,FSROOT)" || return 1
  while IFS=' ' read -r target device fsroot extra; do
    [[ "$device" =~ ^[0-9]+:[0-9]+$ && -z "$extra" ]] || return 1
    printf -v target '%b' "$target"
    printf -v fsroot '%b' "$fsroot"
    # A namespace file (nsfs, such as net:[4026533624]) has no path root and
    # cannot alias the cache store. Keep its target as a mount.
    if [[ "$fsroot" =~ $CRF_NSFS_ROOT_RE && "$target" = /* && "$target" != *$'\n'* ]]; then
      printf 'mount|%s\n' "$target"
      continue
    fi
    [[ "$target" = /* && "$fsroot" = /* && "$target$fsroot" != *$'\n'* ]] || return 1
    printf 'mount|%s\n' "$target"
    i="${#targets[@]}"
    targets+=("$target")
    devices+=("$device")
    fsroots+=("$fsroot")
    case "$root" in
      "$target"|"${target%/}/"*)
        if [ "${#target}" -gt "${#cache_target}" ]; then
          cache_target="$target" cache_index="$i" anchor_count=1
        elif [ "$target" = "$cache_target" ]; then
          anchor_count=$((anchor_count+1))
        fi ;;
    esac
    case "$target" in
      "$root"/*) nested+=("$i") ;;
    esac
  done <<< "$table"
  [ "$anchor_count" -eq 1 ] || return 1
  while IFS='|' read -r device fsroot; do
    [ -n "$device" ] || continue
    devices+=("$device")
    fsroots+=("$fsroot")
  done <<< "$bind_mounts"
  # A workspace parent can be a mount on a separate filesystem. Project
  # aliases into it too, using its own device and filesystem-relative root.
  for i in "$cache_index" "${nested[@]}"; do
    backing_target="${targets[i]}"
    backing_path="${fsroots[i]}"
    if [ "$i" = "$cache_index" ]; then
      relative="${root#"${cache_target%/}"}"
      backing_target="$root"
      backing_path="${backing_path%/}$relative"
    fi
    backing_path="${backing_path:-/}"
    for j in "${!devices[@]}"; do
      [ "$i" != "$j" ] && [ "${devices[i]}" = "${devices[j]}" ] || continue
      fsroot="${fsroots[j]}"
      case "$backing_path" in
        "$fsroot"|"${fsroot%/}/"*) printf 'consumer|%s\n' "$backing_target"; continue ;;
      esac
      case "$fsroot" in
        "${backing_path%/}/"*) printf 'consumer|%s%s\n' "$backing_target" "${fsroot#"${backing_path%/}"}" ;;
      esac
    done
  done
}

# Docker can report a bind source as a symlink that the controller cannot
# resolve. The active bind's filesystem root identifies its actual source.
crf_native_docker_bind_mounts() {
  local pids pid table device fsroot extra
  local format='{{if .Mounts}}{{.State.Pid}}{{else}}0{{end}}'
  [ "$#" -gt 0 ] || return 0
  pids="$(docker inspect --format "$format" "$@")" || return 1
  while IFS= read -r pid; do
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    [ "$pid" != 0 ] || continue
    # Read the whole table because a mount destination can itself have a
    # symlinked parent inside the container.
    table="$(findmnt -N "$pid" -rn -o MAJ:MIN,FSROOT)" || return 1
    while IFS=' ' read -r device fsroot extra; do
      [[ "$device" =~ ^[0-9]+:[0-9]+$ && -z "$extra" ]] || return 1
      printf -v fsroot '%b' "$fsroot"
      # A job's nested Docker or Podman mounts network namespace files here.
      [[ "$fsroot" =~ $CRF_NSFS_ROOT_RE ]] && continue
      [[ "$fsroot" = /* && "$fsroot" != *$'\n'* ]] || return 1
      printf '%s|%s\n' "$device" "$fsroot"
    done <<< "$table"
  done <<< "$pids"
  [ "$(docker inspect --format "$format" "$@")" = "$pids" ]
}

# Inventory slot Docker stores without changing them. This is only a snapshot:
# fleet.lock cannot exclude external Docker clients or host mount writers.
crf_docker_storage_references() {
  local ids id refs mounts daemon canonical bind_mounts excluded="${1:-}"
  local controller="${CRF_CONTROLLER_CONTAINER_ID:-}" controller_refs=""
  local -a containers=()
  ids="$(docker ps -aq --no-trunc)" || return 1
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    printf '%s' "$id" | grep -qE '^[0-9a-f]{64}$' || return 1
    if [ -n "${CRF_BOUND_CACHE_ROOT:-}" ] && [ "$id" = "$controller" ]; then
      controller_refs="$(crf_controller_mount_references "$id" "$CRF_BOUND_CACHE_ROOT")" || return 1
      continue
    fi
    [ "$id" != "$excluded" ] || continue
    containers+=("$id")
  done <<< "$ids"
  refs=""
  if [ "${#containers[@]}" -gt 0 ]; then
    refs="$(docker inspect --format '{{range .Mounts}}{{printf "%s\n" .Source}}{{end}}' "${containers[@]}")" || return 1
  fi
  daemon="$(docker info --format '{{.DockerRootDir}}')" || return 1
  case "$daemon" in /*) ;; *) return 1 ;; esac
  mounts="$(findmnt -rn -o TARGET)" || return 1
  [ -n "$mounts" ] || return 1
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    case "$id" in /*) ;; *) return 1 ;; esac
    canonical="$(realpath -m -- "$id")" || return 1
    printf 'consumer|%s\n' "$canonical"
  done <<< "$refs
$controller_refs
$daemon"
  # Preserve the literal controller destinations as well. A destination is
  # inside the workload and can shadow a cache child at that path.
  while IFS= read -r id; do
    [ -z "$id" ] || printf 'consumer|%s\n' "$id"
  done <<< "$controller_refs"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    case "$id" in /*) ;; *) return 1 ;; esac
    # --raw encodes whitespace and unsafe bytes as \xNN.
    id="$(printf '%b' "$id")" || return 1
    printf 'mount|%s\n' "$id"
  done <<< "$mounts"
  if [ -n "${CRF_BOUND_CACHE_ROOT:-}" ]; then
    bind_mounts="$(crf_native_docker_bind_mounts "${containers[@]}")" || return 1
    crf_native_host_mount_references "$CRF_BOUND_CACHE_ROOT" "$bind_mounts" || return 1
  fi
}

# The fleet lock excludes replacement starts. Only completed immutable owners
# may release their persistent DinD stores through the normal lifecycle hooks.
cmd_prune_completed_docker() {
  local mode="${1:---dry-run}" names c snapshot id provider role index gen state root store bind refs kind ref
  case "$mode" in --dry-run|--apply|--pressure) ;; *) return 1 ;; esac
  if [ "$mode" != --dry-run ] && legacy_drain_pending; then
    err "Graceful Stop is pending. Retry Stop before pruning completed runners."
    return 1
  fi
  names="$(managed_names)" || return 1
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    if [ "$mode" = --pressure ]; then
      crf_docker_storage_pressure || return 0
    fi
    snapshot="$(managed_runner_snapshot "$c")" || return 1
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    [ "$provider" = github ] || continue
    controller_slot_needs_retirement "$c" "$id" "$provider" "$index" && continue
    state="$(docker inspect --format '{{.State.Status}}|{{.State.Running}}|{{.State.Restarting}}|{{.State.Pid}}|{{.HostConfig.RestartPolicy.Name}}' "$id")" || return 1
    case "$state" in exited\|false\|false\|0\|no|dead\|false\|false\|0\|no) ;; *) continue ;; esac
    # A runner of a removed pool has no pool settings to resolve its store
    # with. Retirement removes it together with its store.
    runner_pool_retired "$c" && continue
    pool_activate "$(runner_pool "$c")" || return 1
    root="$(crf_safe_cache_root)" || return 1
    store="$root/docker/$c"
    [ -d "$store" ] && [ ! -L "$store" ] && [ "$(realpath -m -- "$store")" = "$store" ] \
      || { err "completed Docker store has an unsafe path; preserving $c"; return 1; }
    bind="$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/var/lib/docker"}}{{println .Source}}{{end}}{{end}}' "$id")" || return 1
    [ "$bind" = "$store" ] || { err "completed Docker store differs from the owned bind; preserving $c"; return 1; }
    refs="$(crf_docker_storage_references "$id")" || return 1
    while IFS='|' read -r kind ref; do
      [ -n "$ref" ] || continue
      case "$kind" in
        consumer) crf_mount_destinations_overlap "$store" "$ref" && { err "completed Docker store has another consumer; preserving $c"; return 1; } ;;
        mount) case "$ref" in "$store"|"$store"/*) err "completed Docker store contains a mount; preserving $c"; return 1 ;; esac ;;
        *) return 1 ;;
      esac
    done <<< "$refs"
    # External restarts must not turn an earlier completed sample into deletion.
    [ "$(docker inspect --format '{{.State.Status}}|{{.State.Running}}|{{.State.Restarting}}|{{.State.Pid}}|{{.HostConfig.RestartPolicy.Name}}' "$id")" = "$state" ] || return 1
    if [ "$mode" = --dry-run ]; then
      log "completed Docker store eligible for lifecycle cleanup: $c"
      continue
    fi
    # Pressure cleanup checks free space after each removal, so this delete
    # must free the space now, not later in the background.
    CRF_PURGE_INPLACE=1 remove_runner "$c" true "$id" github || return 1
    docker inspect "$id" >/dev/null 2>&1 && return 1
    docker inspect "$c" >/dev/null 2>&1 && return 1
    [ ! -e "$store" ] && [ ! -L "$store" ] || return 1
    log "completed Docker store removed through lifecycle: $c"
  done <<< "$names"
}

# df reports usable dataset capacity, including quotas and ZFS reservations.
# An unknown reading never authorizes cleanup or blocks the existing recovery.
crf_docker_storage_pressure() {
  local threshold="${DOCKER_CACHE_MIN_FREE_PERCENT:-15}" root usage total available filesystem
  case "$threshold" in ''|*[!0-9]*|0[0-9]*) err "invalid Docker cache free-space threshold; skipping cleanup"; return 2 ;; esac
  [ "$threshold" -le 100 ] || { err "invalid Docker cache free-space threshold; skipping cleanup"; return 2; }
  [ "$threshold" -gt 0 ] || return 1
  root="$(crf_safe_cache_root)" || { err "unknown Docker cache root; skipping cleanup"; return 2; }
  filesystem="$(df -Pk -- "$root" 2>/dev/null)" \
    || { err "Docker cache free space unavailable; skipping cleanup"; return 2; }
  usage="$(printf '%s\n' "$filesystem" | awk 'NR==2 && $2 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {print $2 "|" $4}')"
  printf '%s' "$usage" | grep -qE '^[1-9][0-9]*\|[0-9]+$' \
    || { err "Docker cache free space malformed; skipping cleanup"; return 2; }
  IFS='|' read -r total available <<< "$usage"
  [ "$available" -le "$total" ] || { err "Docker cache free space inconsistent; skipping cleanup"; return 2; }
  [ "$((available * 100 / total))" -lt "$threshold" ]
}

# Every slot name the saved layout can create, one per line. A pool's slots
# run from 1 to the larger of its fixed count and its maximum.
crf_configured_slot_names() {
  local rec records pool fixed max n i
  if pool_mode_enabled; then
    pool_config_validate "$RUNNER_MODE" "$RUNNER_POOLS" "$GH_SCOPE" "$CI_PROVIDER" >/dev/null 2>&1 || return 1
    # A loop over a failed command would exit 0 with no names; read it first.
    records="$(pool_records)" && [ -n "$records" ] || return 1
    while IFS= read -r rec; do
      [ -n "$rec" ] || continue
      pool="$(cut -d'|' -f2 <<< "$rec")"; fixed="$(cut -d'|' -f5 <<< "$rec")"; max="$(cut -d'|' -f7 <<< "$rec")"
      [[ "$pool" =~ ^[a-z][a-z0-9-]{0,23}$ && "$fixed" =~ ^[0-9]{1,3}$ && "$max" =~ ^[0-9]{1,3}$ ]] || return 1
      n=$((10#$fixed > 10#$max ? 10#$fixed : 10#$max))
      for ((i = 1; i <= n; i++)); do printf 'ci-runner-%s-%s\n' "$pool" "$i"; done
    done <<< "$records"
  else
    n="${RUNNER_COUNT:-0}"
    [[ "$n" =~ ^[0-9]{1,3}$ ]] || return 1
    if [ "${AUTOSCALE:-false}" = true ]; then
      [[ "${AUTOSCALE_MAX:-0}" =~ ^[0-9]{1,3}$ ]] || return 1
      [ "$AUTOSCALE_MAX" -le "$n" ] || n="$AUTOSCALE_MAX"
    fi
    for ((i = 1; i <= n; i++)); do printf 'ci-runner-%s\n' "$i"; done
  fi
}

# Storage of a slot the layout can no longer create (its pool was removed or
# its index is above the pool maximum) is never reused, and nothing else
# deletes it once its container is gone. With the opt-in, the lifecycle tick
# (which holds the fleet lock, like every slot creation) moves such folders into
# the existing trash folders, two slots per pass, every ten minutes at most.
# Any doubt (a container with the name, an unknown container state, a reference
# or mount, a recently changed top-level folder, a symlink or separate mount)
# keeps the folder. The age check is a cheap guard, not proof of inactivity:
# the container-name and reference checks are what protect a store in use.
crf_retired_slot_cleanup() {
  [ "${RETIRED_STORE_CLEANUP:-false}" = true ] && [ "$CI_PROVIDER" = github ] || return 0
  local stamp="$RUNDIR/retired-cleanup.last" now root configured refs name sub dir kind ref inspect_err
  local moved=0 keep dest names did moves="" source target staging
  now="$(date +%s)"
  if [ -f "$stamp" ]; then
    [ $((now - $(stat -c %Y -- "$stamp" 2>/dev/null || echo 0))) -ge 600 ] || return 0
  fi
  : > "$stamp" 2>/dev/null || return 0
  root="$(crf_safe_cache_root)" || return 0
  configured="$(crf_configured_slot_names)" && [ -n "$configured" ] \
    || { err "retired slot cleanup: unreadable pool layout; keeping all slot storage"; return 0; }
  refs="$(crf_docker_storage_references)" || { err "retired slot cleanup: unknown storage references; keeping all slot storage"; return 0; }
  names="$(for sub in docker work dind-logs; do
      [ -d "$root/$sub" ] && [ ! -L "$root/$sub" ] || continue
      find "$root/$sub" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null
    done | grep -E '^ci-runner-([0-9]+|[a-z][a-z0-9-]{0,23}-[0-9]+)$' | sort -u)"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    grep -Fxq -- "$name" <<< "$configured" && continue
    # Only a positive "No such container" proves that no container owns it.
    if inspect_err="$(docker container inspect "$name" 2>&1 >/dev/null)"; then continue; fi
    case "$inspect_err" in *"No such container"*|*"No such object"*) ;; *) continue ;; esac
    keep=false
    for sub in docker work dind-logs; do
      dir="$root/$sub/$name"
      [ -e "$dir" ] || [ -L "$dir" ] || continue
      [ ! -L "$dir" ] && [ -d "$dir" ] && [ "$(realpath -e -- "$dir" 2>/dev/null)" = "$dir" ] || { keep=true; break; }
      [ "$(stat -c %d -- "$dir")" = "$(stat -c %d -- "$root/$sub")" ] || { keep=true; break; }
      [ $((now - $(stat -c %Y -- "$dir"))) -ge 3600 ] || { keep=true; break; }
      while IFS='|' read -r kind ref; do
        [ -n "$ref" ] || continue
        case "$kind" in
          consumer) crf_mount_destinations_overlap "$dir" "$ref" && { keep=true; break; } ;;
          mount) case "$ref" in "$dir"|"$dir"/*) keep=true; break ;; esac ;;
          *) keep=true; break ;;
        esac
      done <<< "$refs"
      [ "$keep" = false ] || break
    done
    [ "$keep" = false ] || continue
    # Stage first: no reaper reads the staging folder, so nothing is deleted
    # before the second reference check below.
    staging="$root/.retired-staging"
    mkdir -p -- "$staging" && [ ! -L "$staging" ] && [ "$(realpath -e -- "$staging")" = "$staging" ] \
      || { err "retired slot cleanup: no safe staging folder; keeping all slot storage"; return 0; }
    did=false
    for sub in docker work dind-logs; do
      dir="$root/$sub/$name"
      [ -d "$dir" ] || continue
      [ "$(stat -c %d -- "$staging")" = "$(stat -c %d -- "$dir")" ] \
        || { err "retired slot cleanup: $sub/$name is on another filesystem; keeping it"; continue; }
      target="$staging/$sub.$name.$now.$$"
      mv -T -- "$dir" "$target" || { err "retired slot cleanup: could not move $sub/$name aside"; continue; }
      did=true
      moves+="$sub|$name|$dir|$target"$'\n'
    done
    [ "$did" = true ] || continue
    log "retired slot storage moved aside: $name (its pool was removed or it is above the pool maximum)"
    moved=$((moved + 1))
    [ "$moved" -lt 2 ] || break
  done <<< "$names"
  [ "$moved" -eq 0 ] && return 0
  # A container started outside the fleet lock after the first inventory could
  # have bound a folder before it moved. Look again while the folders are only
  # staged; a folder in use goes back. Without an inventory, restore them all.
  if ! refs="$(crf_docker_storage_references)"; then
    err "retired slot cleanup: storage references unknown after the move; restoring moved folders"
    refs="unknown|/"
  fi
  while IFS='|' read -r sub name source target; do
    [ -n "$source" ] || continue
    keep=false
    while IFS='|' read -r kind ref; do
      [ -n "$ref" ] || continue
      case "$kind" in
        consumer) { crf_mount_destinations_overlap "$source" "$ref" || crf_mount_destinations_overlap "$target" "$ref"; } && { keep=true; break; } ;;
        mount) case "$ref" in "$source"|"$source"/*|"$target"|"$target"/*) keep=true; break ;; esac ;;
        *) keep=true; break ;;
      esac
    done <<< "$refs"
    if [ "$keep" = true ]; then
      if [ ! -e "$source" ] && mv -T -- "$target" "$source"; then
        err "retired slot cleanup: $sub/$name came into use; restored it"
      else
        # It stays staged, where no reaper reads, for an operator to resolve.
        err "retired slot cleanup: $sub/$name came into use and could not be restored; kept at $target"
      fi
      continue
    fi
    case "$sub" in
      docker) dest="$root/docker-evicted" ;;
      work) dest="$root/work/.trash" ;;
      dind-logs) rm -rf --one-file-system -- "$target" || true; continue ;;  # small; delete now
    esac
    mkdir -p -- "$dest" && [ ! -L "$dest" ] && [ "$(realpath -e -- "$dest")" = "$dest" ] \
      && [ "$(stat -c %d -- "$dest")" = "$(stat -c %d -- "$target")" ] \
      && mv -T -- "$target" "$dest/$name.$now.$$" \
      || err "retired slot cleanup: could not queue $sub/$name for deletion; kept at $target"
  done <<< "$moves"
  # Larger trees go to the background reapers, never under the fleet lock.
  [ ! -d "$root/docker-evicted" ] || layer_integrity_reap_evicted "$root/docker-evicted"
  github_work_trash_sweep_async || true
}

# Repository part of an image reference: no digest, no tag. A registry port
# (host:5000/name) is not a tag because a tag never contains a slash.
crf_image_repository() {
  local repo="${1%@*}"
  [[ "${repo##*/}" != *:* ]] || repo="${repo%:*}"
  printf '%s\n' "$repo"
}

# Every runner-image pin moves the fleet to a new image, and the old one stays
# in the host Docker store. With the opt-in, the lifecycle tick (under the fleet
# lock, like every pull) removes unused images of the configured runner image
# repositories, at most hourly. The configured image of every pool and the
# newest previous image (for a rollback) always stay. Removal goes reference by
# reference and is never forced, so Docker keeps any image a container uses.
# Any doubt, such as a configured image that is not local yet, skips the pass.
crf_runner_image_prune() {
  # GitLab's configured image is a job image (often a public one) whose other
  # tags jobs use; only GitHub runner images are fleet-owned.
  [ "${RUNNER_IMAGE_PRUNE:-false}" = true ] && [ "$CI_PROVIDER" = github ] || return 0
  local stamp="$RUNDIR/runner-image-prune.last" now records rec pool ref configured="" repos="" keep="" used ids
  local candidates order id created refs r repo match ok removed=0 format kept_repos="" mine left
  format='{{.Id}}|{{.Created}}|{{join .RepoTags " "}} {{join .RepoDigests " "}}'
  now="$(date +%s)"
  if [ -f "$stamp" ]; then
    [ $((now - $(stat -c %Y -- "$stamp" 2>/dev/null || echo 0))) -ge 3600 ] || return 0
  fi
  : > "$stamp" 2>/dev/null || return 0
  if pool_mode_enabled; then
    records="$(pool_records)" && [ -n "$records" ] || return 0
    while IFS= read -r rec; do
      pool="$(cut -d'|' -f2 <<< "$rec")"
      ref="$(pool_activate "$pool" >/dev/null 2>&1 && effective_image)" && [ -n "$ref" ] || return 0
      configured+="$ref"$'\n'
    done <<< "$records"
  else
    ref="$(effective_image)" && [ -n "$ref" ] || return 0
    configured="$ref"$'\n'
  fi
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    rec="$(docker image inspect --format "$format" "$ref" 2>/dev/null)" \
      || { log "runner image prune: configured image $ref is not local yet; skipping"; return 0; }
    keep+="${rec%%|*}"$'\n'
    repos+="$(crf_image_repository "$ref")"$'\n'
  done <<< "$configured"
  used="$(docker ps -aq --no-trunc)" || return 0
  if [ -n "$used" ]; then
    # shellcheck disable=SC2086  # container IDs, one argument each
    used="$(docker inspect --format '{{.Image}}' $used)" || return 0
  fi
  ids="$(docker image ls -q --no-trunc | sort -u)" || return 0
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086
  candidates="$(docker image inspect --format "$format" $ids)" || return 0
  order="$(while IFS='|' read -r id created refs; do
      [ -n "$id" ] || continue
      grep -Fxq -- "$id" <<< "$keep" && continue
      grep -Fxq -- "$id" <<< "$used" && continue
      match=""
      for r in $refs; do
        repo="$(crf_image_repository "$r")"
        grep -Fxq -- "$repo" <<< "$repos" && { match="$repo"; break; }
      done
      [ -n "$match" ] && printf '%s|%s|%s|%s\n' "$created" "$id" "$match" "$refs"
    done <<< "$candidates" | LC_ALL=C sort -r)"
  while IFS='|' read -r created id repo refs; do
    [ -n "$id" ] || continue
    # The newest unused previous image of each repository stays for a rollback.
    if ! grep -Fxq -- "$repo" <<< "$kept_repos"; then kept_repos+="$repo"$'\n'; continue; fi
    # A large image takes a while to delete; keep the fleet lock short.
    [ "$removed" -lt 3 ] || break
    ok=true left=false
    for r in $refs; do
      mine="$(crf_image_repository "$r")"
      if grep -Fxq -- "$mine" <<< "$repos"; then
        docker image rm "$r" >/dev/null 2>&1 || { ok=false; break; }
      else
        left=true   # a reference outside the runner repositories keeps the image
      fi
    done
    if [ "$ok" = true ] && [ "$left" = false ] && docker image inspect "$id" >/dev/null 2>&1; then
      docker image rm "$id" >/dev/null 2>&1 || ok=false
    fi
    [ "$ok" = false ] || [ "$left" = true ] || removed=$((removed + 1))
  done <<< "$order"
  [ "$removed" -eq 0 ] || log "removed $removed superseded runner image(s); kept the configured images and the newest previous one"
}

crf_storage_pressure_cleanup() {
  [ "$CI_PROVIDER" = github ] && [ "$DIND" = true ] && [ "$SHARE_DOCKER_SOCK" != true ] || return 0
  [ -d "$CACHE_ROOT/docker" ] || return 0
  if crf_docker_storage_pressure; then
    log "Docker cache storage pressure; checking completed owners"
    cmd_prune_completed_docker --pressure \
      || err "completed Docker cleanup incomplete; preserving runner state for normal recovery"
  fi
  return 0
}

cmd_prune_retired_docker() {
  local mode="${1:---dry-run}" root store canonical refs ref kind protected name
  [ "$mode" = --dry-run ] \
    || { err "prune-retired-docker is read-only; external Docker writers cannot be excluded"; return 1; }
  root="$(crf_safe_cache_root)" || { err "refusing retired Docker cleanup under unsafe CACHE_ROOT"; return 1; }
  # References are line-delimited; control bytes and raw backslashes would
  # make the host mount table ambiguous. Normal spaces remain supported.
  case "$root" in *$'\n'*|*$'\r'*|*$'\t'*|*'\'*) return 1 ;; esac
  store="$root/docker"
  [ -d "$store" ] || return 0
  canonical="$(realpath -m -- "$store")" || return 1
  [ "$canonical" = "$store" ] && [ ! -L "$store" ] \
    || { err "refusing retired Docker cleanup through a symlink"; return 1; }
  refs="$(crf_docker_storage_references)" \
    || { err "cannot establish Docker storage references; snapshot unavailable"; return 1; }
  for canonical in "$store"/*; do
    [ -e "$canonical" ] || continue
    name="${canonical##*/}"
    printf '%s' "$name" | grep -qE '^ci-runner-([1-9][0-9]*|[a-z][a-z0-9-]{0,23}-[1-9][0-9]*)$' || continue
    [ -d "$canonical" ] && [ ! -L "$canonical" ] || continue
    [ "$(realpath -m -- "$canonical")" = "$canonical" ] || return 1
    protected=false
    while IFS='|' read -r kind ref; do
      [ -n "$ref" ] || continue
      case "$kind" in
        consumer)
          crf_mount_destinations_overlap "$canonical" "$ref" && { protected=true; break; } ;;
        mount)
          # Host / and pool mounts are expected ancestors, not consumers.
          case "$ref" in "$canonical"|"$canonical"/*) protected=true; break ;; esac ;;
        *) return 1 ;;
      esac
    done <<< "$refs"
    [ "$protected" = false ] || continue
    log "Docker store unreferenced in this snapshot: $name"
  done
  log "Docker storage snapshot complete; no files changed"
}

# --- Runner-image build orchestration. The engine owns the flock/launch/liveness
#     state machine (previously inlined in exec.php); exec.php now just runs the verb. ---

# Start a build serialized by an flock, reporting success only once the lock is held.
# Open fd 9 on the lock, take it non-blocking, branch on the exit code: 0 = won ->
# truncate the log HERE (before returning, so a poll can't read a prior build's
# __BUILD_RC__) then run the build in a nohup'd child that INHERITS fd 9 (holding the
# lock for the whole build, released only when that child exits — even on SIGKILL);
# 1 = held; anything else (flock missing / unwritable flash) -> launch error.
cmd_build_async() {
  # Log + lock on tmpfs (RUNDIR), NOT flash: a docker build streams thousands of
  # lines and appending each to /boot would hammer the USB stick. The log is only
  # needed for the current session's build, so losing it on reboot is fine.
  local log="$RUNDIR/build.log" lock="$RUNDIR/build.lock" inner
  mkdir -p "$RUNDIR" 2>/dev/null
  exec 9> "$lock" || { echo '{"ok":false,"error":"could not open the build lock (runtime dir not writable?)"}'; return 0; }
  flock -n 9; local rc=$?
  if [ "$rc" -eq 0 ]; then
    : > "$log"
    inner="'$0' build-image >> '$log' 2>&1; echo \"__BUILD_RC__=\$?\" >> '$log'"
    nohup sh -c "$inner" </dev/null >/dev/null 2>&1 &
    echo '{"ok":true,"action":"build-image"}'
  elif [ "$rc" -eq 1 ]; then
    echo '{"ok":false,"error":"a build is already running"}'
  else
    echo '{"ok":false,"error":"could not start the build (is flock available and the config dir writable?)"}'
  fi
}

# {ok,running,rc,log} for the current/last build. running = the build-image process is
# live (the [r] bracket-glob keeps this pgrep from matching its own cmdline); rc parses
# from the __BUILD_RC__ sentinel only once the build is no longer running.
cmd_build_status() {
  local log="$RUNDIR/build.log" txt running rc n disp
  txt="$([ -f "$log" ] && tail -n 120 "$log" | redact_log_stream)"
  if pgrep -f '[r]unner-farm.sh build-image' >/dev/null 2>&1; then running=true; else running=false; fi
  rc=null
  if [ "$running" = false ]; then
    n="$(printf '%s' "$txt" | grep -oE '__BUILD_RC__=[0-9]+' | tail -1 | grep -oE '[0-9]+')"
    [ -n "$n" ] && rc="$n"
  fi
  disp="$(printf '%s' "$txt" | grep -v '__BUILD_RC__=')"
  printf '{"ok":true,"running":%s,"rc":%s,"log":%s}\n' "$running" "$rc" "$(printf '%s' "$disp" | json_string)"
}

# {ok,log} — live farm activity for the Fleet log idle state: daemon logs on
# tmpfs, or boot.log before a daemon ran, minus Docker's noisy swap-limit warning.
cmd_farm_log() {
  local as="$RUNDIR/autoscale.log" lc="$RUNDIR/lifecycle.log" bt="$CFGDIR/boot.log" txt
  local drain="$RUNDIR/graceful-stop.log"
  if [ -f "$drain" ] && { legacy_drain_pending || { [ "$drain" -nt "$as" ] && [ "$drain" -nt "$lc" ]; }; }; then
    txt="$(tail -n 60 "$drain" | redact_log_stream)"
  elif [ -f "$as" ] || [ -f "$lc" ]; then
    txt="$(
      {
        [ -f "$as" ] && tail -n 150 "$as"
        [ -f "$lc" ] && tail -n 150 "$lc"
      } | grep -v 'swap limit capabilities' | tail -n 60 | redact_log_stream
    )"
  else
    txt="$(tail -n 60 "$bt" 2>/dev/null | grep -v 'swap limit capabilities' | redact_log_stream)"
  fi
  printf '{"ok":true,"log":%s}\n' "$(printf '%s' "$txt" | json_string)"
}

cmd_build_image() {
  # Build the runner image from the editable Dockerfile. Uses a CLEAN temp
  # context (only the Dockerfile) so the token/config never enter the build.
  local df="$CFGDIR/Dockerfile.$CI_PROVIDER" tag
  # Upgrade compatibility: an existing unsuffixed Dockerfile remains the GitHub
  # editor source until build-plg.sh migrates it to Dockerfile.github.
  [ "$CI_PROVIDER" = github ] && [ ! -f "$df" ] && [ -f "$CFGDIR/Dockerfile" ] && df="$CFGDIR/Dockerfile"
  [ -f "$df" ] || df="/usr/local/emhttp/plugins/$PLUGIN/default.$CI_PROVIDER.Dockerfile"
  [ -f "$df" ] || { err "no Dockerfile found"; return 1; }
  tag="$(builtin_image)"
  local ctx; ctx="$(mktemp -d)"
  cp "$df" "$ctx/Dockerfile"
  log "building $CI_PROVIDER image '$tag' from $df"
  docker build -t "$tag" "$ctx"; local rc=$?
  rm -rf "$ctx"
  if [ $rc -eq 0 ]; then
    log "build complete: $tag — set Image source to Built-in and restart/reconcile the $CI_PROVIDER fleet to use it"
  else
    err "build failed (rc=$rc)"
  fi
  return $rc
}

# Called from the plugin install step (which ALSO re-runs on every boot via
# rc.local reinstalling all .plg) AND from the Unraid `docker_started` event hook
# (which fires on an array stop->start or Docker service restart without a
# reboot). It may fire before the array/dockerd are up, so wait for both, then
# bring the fleet up idempotently. The caller detaches it so it never blocks
# install/boot/the event sequence. No-op until a token is configured (a fresh
# install waits for the user); cmd_start restarts exited runners, skips running
# ones, and (re)starts the autoscale daemon, so the fleet self-heals after a
# reboot OR a Docker restart.
cmd_boot_autostart() {
  ( umask 077; printf '%s\n' "$$" > "$BOOT_AUTOSTART_PID" ) \
    || { err "boot-autostart: could not publish worker PID"; return 1; }
  trap 'rm -f "$BOOT_AUTOSTART_PID" 2>/dev/null || true' EXIT
  trap 'rm -f "$BOOT_AUTOSTART_PID" 2>/dev/null || true; exit 0' HUP INT TERM
  # A PAT is ready as soon as its file exists, but an App token needs GitHub to
  # be reachable, which can lag boot. Retry the mint for the same window the
  # Docker wait below allows instead of skipping the fleet for the whole boot.
  if [ "$GITHUB_APP_MODE" = true ]; then
    local deadline=$(( $(date +%s) + 600 ))
    while github_app_refresh; ! provider_token_ready && [ "$(date +%s)" -lt "$deadline" ]; do
      sleep 8
    done
  fi
  provider_token_ready || { log "boot-autostart: no valid $(provider_token_name) configured yet — skipping"; return 0; }
  local i
  for i in $(seq 1 150); do
    docker info >/dev/null 2>&1 && check_cache_root >/dev/null 2>&1 && break
    sleep 4
  done
  docker info >/dev/null 2>&1 || { err "boot-autostart: dockerd not ready after wait — giving up"; return 1; }
  check_cache_root >/dev/null 2>&1 || { err "boot-autostart: cache pool not ready after wait — giving up"; return 1; }
  log "boot-autostart: docker + cache pool ready — bringing fleet up"
  # Serialize the actual fleet bring-up behind the same lock every other mutation
  # uses: on a Docker-service restart (no reboot) the autoscale/image daemons may
  # still be alive and ticking, so an unlocked cmd_start here would race them into
  # duplicate 'docker run's. The long readiness wait above stays OUTSIDE the lock.
  with_fleet_lock wait cmd_start
}

boot_autostart_stop() {
  stop_worker_group "boot-autostart" "$BOOT_AUTOSTART_PID" '[r]unner-farm.sh boot-autostart'
}

# Unraid invokes event/stopping_docker before it stops the Docker service. A
# GitLab manager's SIGQUIT drain is useful only while its per-slot DinD daemon
# is still alive: once that privileged sidecar disappears, the active job and
# helper containers disappear with it. Stop every running GitLab manager in
# parallel here so all of them stop accepting work immediately and can finish
# against their still-live sidecars. Leave managers, sidecars, config.toml, and
# system IDs in place; docker_started restarts the same identities afterward.
# GitHub containers are deliberately untouched, preserving their existing
# Docker-service event behavior.
cmd_docker_stopping_locked() {
  local c timeout pids="" pid failed=0 count=0 names snapshot id provider role index gen
  names="$(managed_names)" || return 1
  for c in $names; do
    [ -n "$c" ] || continue
    snapshot="$(managed_runner_snapshot "$c")" || return 1
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    timeout="$("${provider}_docker_stopping_timeout" "$id")"
    case "$timeout" in ''|*[!0-9]*) timeout=0 ;; esac
    [ "$timeout" -gt 0 ] || continue
    if ! docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null | grep -qx true; then
      docker inspect "$id" >/dev/null 2>&1 \
        || { err "docker shutdown: could not inspect owned manager $c"; return 1; }
      continue
    fi
    count=$((count+1))
    log "docker shutdown: gracefully quiescing $provider manager $c"
    provider_stop_owned_runner "$c" "$id" "$provider" &
    pids="$pids $!"
  done
  for pid in $pids; do wait "$pid" || failed=1; done
  if [ "$failed" -ne 0 ]; then
    err "docker shutdown: one or more GitLab managers could not be quiesced"
    return 1
  fi
  [ "$count" -eq 0 ] || log "docker shutdown: $count GitLab manager(s) quiesced; preserving their local identities for restart"
}

cmd_docker_stopping() {
  boot_autostart_stop || return 1
  recommendation_history_stop || return 1
  autoscale_stop || return 1
  imageupdate_stop || return 1
  lifecycle_stop || return 1
  reconcile_stop || return 1

  # Avoid changing the legacy GitHub-only event path beyond stopping its host
  # host daemons. During a provider transition, however, a stale GitLab manager
  # still needs the pre-stop drain even when CI_PROVIDER already says github.
  local c timeout lock_wait=0 names snapshot id provider role index gen
  names="$(managed_names)" || return 1
  for c in $names; do
    snapshot="$(managed_runner_snapshot "$c")" || return 1
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    timeout="$("${provider}_docker_stopping_timeout" "$id")"
    case "$timeout" in ''|*[!0-9]*) timeout=0 ;; esac
    [ "$timeout" -gt "$lock_wait" ] && lock_wait="$timeout"
  done

  # Always acquire the fleet lock, even when the first snapshot is GitHub-only.
  # A concurrent Start may be holding it and can spawn a GitLab manager/worker
  # after the pre-lock stop calls. Re-stop every creator under the lock, then
  # enumerate the authoritative post-lock fleet through immutable snapshots.
  lock_wait=$((lock_wait + 60))
  ( flock -w "$lock_wait" 8 || {
      err "docker shutdown: fleet mutation did not release its lock in time"
      exit 1
    }
    reload_locked_snapshot || exit 1
    boot_autostart_stop || exit 1
    recommendation_history_stop || exit 1
    autoscale_stop || exit 1
    imageupdate_stop || exit 1
    lifecycle_stop || exit 1
    reconcile_stop || exit 1
    cmd_docker_stopping_locked
  ) 8>"$RUNDIR/fleet.lock"
}

# Test harnesses may source the engine to exercise adapter functions with
# mocked Docker/curl endpoints. Production execution never sets this flag.
if [ "${CRF_SOURCE_ONLY:-0}" = 1 ]; then
  return 0 2>/dev/null || exit 0
fi

case "${1:-status}" in
  start)        with_fleet_lock wait cmd_start ;;
  boot-autostart)   cmd_boot_autostart ;;
  docker-stopping)  cmd_docker_stopping ;;
  stop)         with_fleet_lock stop cmd_stop ;;
  stop-drained) with_fleet_lock drain cmd_stop drained ;;
  fleet-ui)     with_fleet_lock wait cmd_fleet_ui "${2:-}" ;;
  legacy-drain-worker) legacy_drain_worker "${2:-}" "${3:-}" ;;
  legacy-drain-pass) legacy_drain_pass ;;
  restart)      with_fleet_lock stop cmd_restart ;;
  mirror-up)    with_fleet_lock wait cmd_mirror_up ;;
  scale)        with_fleet_lock wait cmd_scale "${2:?usage: scale <N>}" ;;
  status)       cmd_status ;;
  status-json)  cmd_status_json ;;
  recommendations-json) cmd_recommendations_json ;;
  dashboard-json) cmd_dashboard_json ;;
  image-info-json) cmd_image_info_json ;;
  queued-json)  cmd_queued_json ;;
  queued-refresh) cmd_queued_refresh ;;
  cache-usage-json) cmd_cache_usage_json ;;
  cache-usage-refresh) cmd_cache_usage_refresh ;;
  usage-refresh) cmd_usage_refresh ;;
  cache-clear-pkg) with_fleet_lock wait cmd_cache_clear_pkg ;;
  cache-recover-pnpm) with_fleet_lock wait cmd_recover_pnpm ;;
  stats-json)   cmd_stats_json ;;
  stats-refresh) cmd_stats_refresh ;;
  recycle)      with_fleet_lock wait cmd_recycle "${2:?usage: recycle <name>}" ;;
  force-forget-gitlab) with_fleet_lock wait cmd_force_forget_gitlab "${2:?usage: force-forget-gitlab <name>}" ;;
  reconcile-config) with_fleet_lock wait cmd_reconcile_config ;;
  reconcile-network) with_fleet_lock wait cmd_reconcile_network ;;
  reconcile-drain)  ( flock -w 5 7 || { echo "reconcile: a drain is already running (it re-reads the cfg each pass and will pick up this change) — skipping duplicate" >>"$RUNDIR/autoscale.log"; exit 0; }; cmd_reconcile_drain ) 7>"$RUNDIR/reconcile.lock" ;;
  logs-tail)    cmd_logs_tail "${2:?usage: logs-tail <name> [n]}" "${3:-150}" ;;
  logs)         cmd_logs "${2:-1}" "${3:-100}" ;;
  validate)         with_fleet_lock wait cmd_validate "${@:2}" ;;
  build-image)      cmd_build_image ;;
  build-async)      cmd_build_async ;;
  build-status)     cmd_build_status ;;
  farm-log)         cmd_farm_log ;;
  prune-cache)      with_fleet_lock wait cmd_prune_cache ;;
  prune-completed-docker) with_fleet_lock wait cmd_prune_completed_docker "${2:---dry-run}" ;;
  prune-retired-docker)
    # Reject destructive requests before opening fleet.lock or reloading state.
    [ "${2:---dry-run}" = --dry-run ] \
      || { err "prune-retired-docker is read-only; external Docker writers cannot be excluded"; exit 1; }
    with_fleet_lock wait cmd_prune_retired_docker --dry-run ;;
  autoscale-daemon) autoscale_daemon ;;
  history-daemon) recommendation_history_daemon ;;
  autoscale-tick)   autoscale_check wait ;;
  autoscale-start)  autoscale_start ;;
  autoscale-ensure) autoscale_running || with_fleet_lock wait autoscale_ensure ;;
  autoscale-stop)   autoscale_stop ;;
  autoscale-status) autoscale_status ;;
  lifecycle-daemon) lifecycle_daemon ;;
  lifecycle-tick)   with_fleet_lock wait lifecycle_tick ;;
  lifecycle-start)  lifecycle_start ;;
  lifecycle-stop)   lifecycle_stop ;;
  lifecycle-status) lifecycle_status ;;
  imageupdate-daemon) imageupdate_daemon ;;
  imageupdate-tick)   with_fleet_lock wait imageupdate_tick ;;
  imageupdate-start)  imageupdate_start ;;
  imageupdate-stop)   imageupdate_stop ;;
  imageupdate-status) imageupdate_status ;;
  credential-clear-github-token) with_fleet_lock wait cmd_credential_clear_github_token ;;
  credential-clear-gitlab-runner) with_fleet_lock wait cmd_credential_clear_gitlab_runner "${2:-0}" ;;
  credential-clear-registry-token) with_fleet_lock wait cmd_credential_clear_registry_token ;;
  *) echo "usage: $0 {start|boot-autostart|docker-stopping|stop|restart|scale N|recycle NAME|force-forget-gitlab NAME|reconcile-network|status|status-json|recommendations-json|logs i|validate|build-image|prune-cache|prune-completed-docker [--dry-run|--apply]|prune-retired-docker [--dry-run]|cache-recover-pnpm|autoscale-tick|autoscale-start|autoscale-stop|autoscale-status|lifecycle-tick|lifecycle-start|lifecycle-stop|lifecycle-status|history-daemon|imageupdate-tick|imageupdate-start|imageupdate-stop|imageupdate-status}"; exit 1 ;;
esac
