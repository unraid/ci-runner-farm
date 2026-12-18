#!/bin/bash
# GitHub Actions provider adapter for CI Runner Farm.
# Sourced by runner-farm.sh after configuration and common helpers are loaded.

github_token_ready() { [ -n "$ACCESS_TOKEN" ]; }
github_token_name()  { if [ "$GITHUB_APP_MODE" = true ]; then echo "GitHub App installation token"; else echo "GitHub token"; fi; }
github_builtin_image() { echo "$BUILTIN_IMAGE"; }
github_validate_settings() {
  github_validate_docker_cache_policy && crf_validate_user_share_mounts && github_validate_runner_dns
}
# Docker's embedded DNS tries each upstream once, so a runner that inherits one
# host resolver fails a lookup whenever one UDP exchange is lost. RUNNER_DNS
# gives runners up to three explicit upstreams instead. Reject an address Docker
# cannot use from the container, or one strict isolation's egress rules drop,
# rather than starting runners whose resolver can never answer.
github_validate_runner_dns() {
  local -a servers
  local addr seen=' '
  read -r -a servers <<< "${RUNNER_DNS:-}"
  [ "${#servers[@]}" -le 3 ] || { err "RUNNER_DNS accepts at most three resolvers"; return 1; }
  for addr in "${servers[@]}"; do
    [[ "$addr" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] \
      && (( BASH_REMATCH[1] <= 255 && BASH_REMATCH[2] <= 255 && BASH_REMATCH[3] <= 255 && BASH_REMATCH[4] <= 255 )) \
      || { err "RUNNER_DNS entries must be IPv4 addresses"; return 1; }
    case "$seen" in *" $addr "*) err "RUNNER_DNS lists $addr more than once"; return 1 ;; esac
    seen="$seen$addr "
    # Unspecified, loopback (the container's own namespace), multicast and reserved.
    if (( BASH_REMATCH[1] == 0 || BASH_REMATCH[1] == 127 || BASH_REMATCH[1] >= 224 )); then
      err "RUNNER_DNS cannot use $addr"; return 1
    fi
    # The same RFC1918 and CGNAT ranges firewall_allow_current_policy drops.
    if [ "$NETWORK_ISOLATION" = strict ] && (( BASH_REMATCH[1] == 10 \
        || (BASH_REMATCH[1] == 172 && BASH_REMATCH[2] >= 16 && BASH_REMATCH[2] <= 31) \
        || (BASH_REMATCH[1] == 192 && BASH_REMATCH[2] == 168) \
        || (BASH_REMATCH[1] == 100 && BASH_REMATCH[2] >= 64 && BASH_REMATCH[2] <= 127) )); then
      err "strict isolation blocks runners from RUNNER_DNS resolver $addr"; return 1
    fi
  done
}
github_validate_docker_cache_policy() {
  [ "$DIND" = true ] && [ "$EPHEMERAL" = false ] || return 0
  [[ "${DOCKER_CACHE_MIN_FREE_PERCENT:-15}" =~ ^(0|[1-9][0-9]?|100)$ ]] \
    || { err "invalid Docker cache free-space threshold"; return 1; }
  [ -n "${DOCKER_CACHE_BUILDERS:-}" ] || return 0
  local -a pressure_builders
  [ "${#DOCKER_CACHE_BUILDERS}" -le 1024 ] && [[ "$DOCKER_CACHE_BUILDERS" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}(,[A-Za-z0-9][A-Za-z0-9_.-]{0,63})*$ ]] \
    || { err "invalid Docker cache builder allowlist"; return 1; }
  IFS=, read -r -a pressure_builders <<< "$DOCKER_CACHE_BUILDERS"
  [ "${#pressure_builders[@]}" -le 32 ] \
    || { err "too many Docker cache builder names"; return 1; }
}
# 0 disables the budget. Very small budgets would evict every warm image.
github_validate_docker_store_budget() {
  [[ "${DOCKER_STORE_BUDGET_GIB:-0}" =~ ^(0|[1-9][0-9]{0,5})$ ]] \
    || { err "DOCKER_STORE_BUDGET_GIB must be 0 or a whole number of GiB"; return 1; }
  [ "${DOCKER_STORE_BUDGET_GIB:-0}" -eq 0 ] || [ "${DOCKER_STORE_BUDGET_GIB}" -ge 4 ] \
    || { err "DOCKER_STORE_BUDGET_GIB must be at least 4 when enabled"; return 1; }
}
github_strict_endpoint() { return 0; }
github_imageupdate_pull() { return 1; }
github_remote_image_host_pull_required() { return 0; }
# A digest names one immutable image, so a pull of a digest that is already
# local can change nothing. Skip the login and the registry round trip then.
# A tag can move, so a tag is still pulled each time.
github_prepare_remote_image() {
  image_digest_present "$1" && return 0
  crf_storage_start_admit || return 1
  registry_login && host_docker_pull "$1"
}
github_remote_image_update_allowed() { return 0; }
github_stop_cleanup() { return 0; }
github_docker_stopping_timeout() { echo 0; }
github_docker_stopping() { return 0; }

# Print the numeric group of a group-writable /dev/kvm. With
# CRF_HOST_VIEW=docker the engine cannot see /dev/kvm, so it asks Docker
# instead (github_kvm_gid_docker), probing with image $1 (default: the
# effective runner image) and printing the reason for a failure on stderr.
github_kvm_gid() {
  local mode
  if crf_host_view_docker; then github_kvm_gid_docker "${1:-}"; return; fi
  [ -c /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ] || return 1
  mode="$(stat -c '%a' /dev/kvm)" || return 1
  [[ "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
  (( (8#$mode & 0060) == 0060 )) || return 1
  stat -c '%g' /dev/kvm
}

# Seconds a /dev/kvm probe container may take, and how long a failed probe's
# result is reused before the next call probes again.
CRF_KVM_PROBE_TIMEOUT="${CRF_KVM_PROBE_TIMEOUT:-120}"
CRF_KVM_PROBE_RETRY="${CRF_KVM_PROBE_RETRY:-60}"
# How long a successful probe is trusted before the next call probes again, so
# a device that disappears or changes group is noticed by a long-lived daemon.
CRF_KVM_PROBE_TTL="${CRF_KVM_PROBE_TTL:-600}"

# The probe cache of this engine process. Command substitutions share $$, so
# every runner a start creates reuses one probe. The process start time, when
# /proc has it, keeps a later process that reuses the PID from reading it.
github_kvm_probe_cache() {
  local stat start="" fields=()
  if IFS= read -r stat < "/proc/$$/stat" 2>/dev/null; then
    read -r -a fields <<< "${stat##*) }"
    start="${fields[19]:-}"
  fi
  printf '%s/kvm-probe.%s.%s\n' "$RUNDIR" "$$" "$start"
}

# Record one probe result ("ok <gid>" or "fail <reason>") for image $2 in cache
# $1, and drop the caches of engine processes that have exited.
github_kvm_probe_record() {
  local cache="$1" image="$2" result="$3" file pid
  if [ -d /proc/self ]; then
    for file in "$RUNDIR"/kvm-probe.*; do
      [ -f "$file" ] && [ "$file" != "$cache" ] || continue
      pid="${file#"$RUNDIR"/kvm-probe.}"; pid="${pid%%.*}"
      [[ "$pid" =~ ^[0-9]{1,10}$ ]] && [ ! -d "/proc/$pid" ] && rm -f -- "$file"
    done
  fi
  printf '%s %s %s\n' "$(date +%s)" "$image" "$result" >> "$cache" 2>/dev/null || true
}

# The controller's view of /dev/kvm. Docker creates a passed-through device
# node with the host device's mode, owner and group, so a short-lived container
# given --device /dev/kvm reports exactly what a runner would get, and the
# Unraid 7 group-writable rule applies unchanged. The probe uses the runner
# image (already local: it is the image about to be started, and runner
# images ship stat for their KVM health check), never pulls, has no network,
# and does not carry MANAGED_LABEL, so the engine never treats it as a runner.
# A success is kept for the life of the engine process, so one start probes
# once however many runners it creates; a failure is reused for
# CRF_KVM_PROBE_RETRY seconds, so a long-lived daemon recovers from a transient
# one. A missing image is reported without probing or caching.
github_kvm_gid_docker() {
  local image="${1:-}" cache line at cached_image status value now out rc mode gid name reason kind errfile
  # The controller names its own small image (CRF_KVM_PROBE_IMAGE). A runner
  # image can be tens of GB and take most of a minute to create a container
  # from, so it is only the fallback.
  [ -z "${CRF_KVM_PROBE_IMAGE:-}" ] || image="$CRF_KVM_PROBE_IMAGE"
  if [ -z "$image" ]; then
    image="$(effective_image 2>/dev/null)" || { echo "no image to probe /dev/kvm with" >&2; return 1; }
  fi
  image_ref_is_safe "$image" || { echo "the probe image reference is not safe to probe with" >&2; return 1; }
  cache="$(github_kvm_probe_cache)"
  now="$(date +%s)"
  if [ -f "$cache" ]; then
    line="$(awk -v image="$image" '$2 == image { last = $0 } END { if (last != "") print last }' "$cache" 2>/dev/null)"
    read -r at cached_image status value <<< "$line"
    if [ "$cached_image" = "$image" ] && [[ "$at" =~ ^[0-9]{1,12}$ ]]; then
      case "$status" in
        ok)
          if [ $((now - at)) -lt "$CRF_KVM_PROBE_TTL" ] && [[ "$value" =~ ^[0-9]{1,10}$ ]]; then
            printf '%s\n' "$value"; return 0
          fi ;;
        fail|absent)
          if [ $((now - at)) -lt "$CRF_KVM_PROBE_RETRY" ]; then
            printf '%s\n' "$value" >&2
            [ "$status" = absent ] && return 2
            return 1
          fi ;;
      esac
    fi
  fi
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    printf 'the image %s is not present locally to probe /dev/kvm with\n' "$image" >&2
    return 1
  fi
  errfile="$(mktemp "$RUNDIR/kvm-probe-stderr.XXXXXX" 2>/dev/null)" \
    || { echo "could not create a temporary file for the /dev/kvm probe" >&2; return 1; }
  name="ci-runner-farm-kvm-probe-$$-${RANDOM}"
  out="$(timeout -k 5 "$CRF_KVM_PROBE_TIMEOUT" docker run --rm --pull=never --network=none \
    --name "$name" --device /dev/kvm --label "net.unraid.ci-runner-farm.role=kvm-probe" \
    --entrypoint stat "$image" -c '%a %g' /dev/kvm 2>"$errfile")"
  rc=$?
  # "absent": the host has no usable /dev/kvm, a fact like Unraid 7's failed
  # host check. "fail": the probe itself did not work, which says nothing
  # about the device.
  reason="" kind=fail
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    # timeout sent TERM (124) or, after -k, KILL (137). A docker CLI killed
    # between create and start can leave the container behind.
    timeout -k 5 "$CRF_KVM_PROBE_TIMEOUT" docker rm -f "$name" >/dev/null 2>&1 || true
    reason="the /dev/kvm probe container did not finish within ${CRF_KVM_PROBE_TIMEOUT}s"
  elif [ "$rc" -ne 0 ]; then
    out="$(tr -cd '[:print:]\n' < "$errfile" | grep -m1 . | cut -c1-200)"
    reason="the /dev/kvm probe container failed: ${out:-exit status $rc}"
    # Docker refuses --device for a node that does not exist on the host.
    case "$out" in *'"/dev/kvm"'*'no such file or directory'*) kind=absent ;; esac
  elif ! [[ "$out" =~ ^([0-7]{3,4})\ ([0-9]{1,10})$ ]]; then
    reason="the /dev/kvm probe printed an unexpected result"
  else
    mode="${BASH_REMATCH[1]}"; gid="${BASH_REMATCH[2]}"
    if (( (8#$mode & 0060) != 0060 )); then
      reason="/dev/kvm has mode $mode, which is not group read-write"; kind=absent
    fi
  fi
  rm -f -- "$errfile"
  if [ -n "$reason" ]; then
    github_kvm_probe_record "$cache" "$image" "$kind $reason"
    printf '%s\n' "$reason" >&2
    if [ "$kind" = absent ]; then
      rm -f -- "$RUNDIR/kvm-gid.last"
      return 2
    fi
    return 1
  fi
  github_kvm_probe_record "$cache" "$image" "ok $gid"
  # The last group a probe saw, for the config fingerprint when a later probe
  # fails transiently (github_kvm_last_gid).
  local last_tmp
  if last_tmp="$(mktemp "$RUNDIR/kvm-gid.last.XXXXXX" 2>/dev/null)"; then
    if printf '%s\n' "$gid" > "$last_tmp" 2>/dev/null; then
      mv -f -- "$last_tmp" "$RUNDIR/kvm-gid.last" 2>/dev/null || rm -f -- "$last_tmp"
    else
      rm -f -- "$last_tmp"
    fi
  fi
  printf '%s\n' "$gid"
}

# The group the last successful /dev/kvm probe saw, from any engine process
# since the runtime directory was created. A kvm runner exists only after a
# probe succeeded, so this keeps a transient probe failure from changing the
# config fingerprint and recycling healthy kvm runners.
github_kvm_last_gid() {
  local gid=""
  [ -f "$RUNDIR/kvm-gid.last" ] && IFS= read -r gid < "$RUNDIR/kvm-gid.last" 2>/dev/null
  [[ "$gid" =~ ^[0-9]{1,10}$ ]] && printf '%s\n' "$gid"
}

# CPU pinning applies to a slot only when it is enabled and the slot has a
# whole-number CPU limit to size its cpuset from.
# Pool labels are exact: a pool that omits self-hosted must not also receive
# GitHub's defaults, or a generic runs-on: self-hosted job can land on it.
github_pool_labels_exact() {
  pool_mode_enabled || return 1
  case ",$RUNNER_LABELS," in *,self-hosted,*) return 1 ;; esac
}

github_cpu_pinning_applies() {
  [ "${CPU_PINNING:-false}" = true ] && [[ "$RUNNER_CPUS" =~ ^[1-9][0-9]{0,3}$ ]]
}

github_confgen() {
  crf_podman_pool_settings_valid || return 1
  # Include the DinD runtime contract in the fingerprint. Changing Docker's
  # cgroup namespace for existing slots must drain and recreate them; otherwise
  # an old container can remain online with the broken hierarchy.
  local runtime_salt='' kvm_gid cache_spec
  [ "$DIND" = true ] && runtime_salt='github-dind-cgroupns-v1'
  # The job-completed hook runs on persistent slots, and on ephemeral slots
  # with a store budget. Its settings reach the container, so they are part of
  # the fingerprint wherever it runs; farms without it keep their fingerprint.
  github_validate_docker_store_budget || return 1
  if [ "$DIND" = true ] && { [ "$EPHEMERAL" = false ] || [ "${DOCKER_STORE_BUDGET_GIB:-0}" -gt 0 ]; }; then
    runtime_salt="${runtime_salt}-job-cache-cleanup-v3"
    [ "${DOCKER_STORE_BUDGET_GIB:-0}" -eq 0 ] || runtime_salt="${runtime_salt}-store-budget-v1-${DOCKER_STORE_BUDGET_GIB}"
    # Opting in must replace existing slots; the default keeps the fingerprint.
    # Job pruning is persistent-only; ephemeral slots always get CRF_JOB_PRUNE=0.
    [ "$EPHEMERAL" != false ] || [ "${DOCKER_JOB_PRUNE:-false}" != true ] || runtime_salt="${runtime_salt}-job-prune-v1"
    # Existing slots must pick up a changed threshold. The default keeps the
    # prior fingerprint so an upgrade does not recycle every persistent slot.
    if [ -n "${DOCKER_CACHE_BUILDERS:-}" ]; then
      runtime_salt="${runtime_salt}-cache-pressure-v1-${DOCKER_CACHE_MIN_FREE_PERCENT:-15}-${DOCKER_CACHE_BUILDERS}"
    elif [ "${DOCKER_CACHE_MIN_FREE_PERCENT:-15}" != 15 ]; then
      runtime_salt="${runtime_salt}-cache-pressure-threshold-v1-${DOCKER_CACHE_MIN_FREE_PERCENT}"
    fi
  fi
  [ "${PODMAN_POOL_STORAGE:-false}" != true ] || runtime_salt="${runtime_salt}-pooled-podman-v1"
  # The explicit store contract must replace existing slots through the normal
  # drain lifecycle. Farms without a pnpm-store mount keep their fingerprint.
  for cache_spec in $CACHE_MOUNTS; do
    case "$cache_spec" in
      pnpm-store:*) runtime_salt="${runtime_salt}-pnpm-store-recovery-v1"; break ;;
    esac
  done
  # Exporting the shared blob cache location also drains existing slots;
  # farms without a blob-cache mount keep their fingerprint.
  for cache_spec in $CACHE_MOUNTS; do
    case "$cache_spec" in
      blob-cache:*) runtime_salt="${runtime_salt}-blob-cache-v1"; break ;;
    esac
  done
  # Disabling Playwright's browser GC on the shared cache drains existing slots;
  # farms without an ms-playwright mount keep their fingerprint.
  crf_cache_mounts_share_playwright && runtime_salt="${runtime_salt}-ms-playwright-nogc-v1"
  # Enabling CPU pinning recreates slots that can be pinned through the normal
  # drain. The chosen cpuset is placement, not configuration, so it stays out;
  # farms without pinning keep their fingerprint.
  github_cpu_pinning_applies && runtime_salt="${runtime_salt}-cpu-pinning-v1"
  # Resolvers are baked into each container, in order. Setting or changing the
  # list drains slots onto it; farms that inherit host DNS keep their fingerprint.
  local -a runner_dns
  read -r -a runner_dns <<< "${RUNNER_DNS:-}"
  [ "${#runner_dns[@]}" -eq 0 ] || runtime_salt="${runtime_salt}-runner-dns-v1-$(IFS=,; printf '%s' "${runner_dns[*]}")"
  github_pool_labels_exact && runtime_salt="${runtime_salt}-exact-labels-v1"
  case ",$RUNNER_LABELS," in
    *,kvm,*)
      local kvm_rc=0
      if [ -n "${GITHUB_BUILD_KVM_GID:-}" ] && crf_host_view_docker; then
        # github_build_args already read the group for this runner; label it
        # with the same one it passes, even if the probe cache expires between
        # the two reads.
        kvm_gid="$GITHUB_BUILD_KVM_GID"
      else
        kvm_gid="$(github_kvm_gid 2>/dev/null)" || kvm_rc=$?
      fi
      [ "$kvm_rc" -eq 0 ] || kvm_gid=""
      # Only a probe that did not work (exit 1) falls back to the last group a
      # probe saw. A host with no usable /dev/kvm (exit 2) reads "missing", as
      # Unraid 7's host check does.
      if [ "$kvm_rc" -eq 1 ] && crf_host_view_docker; then
        kvm_gid="$(github_kvm_last_gid || true)"
      fi
      runtime_salt="${runtime_salt}-kvm-routing-role-v1-${kvm_gid:-missing}"
      ;;
  esac
  printf '%s\0' "$runtime_salt" "$GH_SCOPE" "$GH_OWNER" "$GH_REPOS" "$RUNNER_GROUP" "$RUNNER_LABELS" \
    "$EPHEMERAL" "$RUNNER_CPUS" "$RUNNER_MEMORY" "$WORK_TMPFS_SIZE" "$CACHE_MOUNTS" \
    "$USER_SHARE_MOUNTS" \
    "$DIND" "$SHARE_DOCKER_SOCK" "$RUN_AS_ROOT" "$IMAGE_SOURCE" "$IMAGE" \
    "$REGISTRY_SERVER" "$REGISTRY_USERNAME" "$SHARED_IMAGE_CACHE" "$MIRROR_PORT" \
    "$NETWORK_ISOLATION" "$RUNNER_NETWORK" "$CACHE_ROOT" \
    | sha256sum | cut -c1-12
}

# Ordinary provider status samples the runner process and recent job output.
github_runner_state() {
  local c="$1" p
  p="$(docker exec "$c" sh -c 'pgrep -x Runner.Worker >/dev/null 2>&1 && echo busy || { pgrep -x Runner.Listener >/dev/null 2>&1 && echo idle; }' 2>/dev/null)"
  case "$p" in busy) echo busy; return;; idle) echo idle; return;; esac
  case "$(docker logs --tail 15 "$c" 2>&1 | grep -iE 'Running job|Listening for Jobs|Job .* completed|error' | tail -1)" in
    *"Running job"*)                      echo busy ;;
    *"Listening for Jobs"*|*"completed"*) echo idle ;;
    *[Ee]rror*)                           echo error ;;
    *)                                    echo starting ;;
  esac
}

# GitHub's runner cancellation signal stops the step process, but a process can
# have already created detached containers in the runner's private DinD daemon.
# Run cleanup only after the runner reports idle. The inner check repeats that
# guard before it mutates Docker, then verifies that no containers remain. It
# removes containers, not images or volumes, so the layer cache stays intact.
github_job_scope_clean() {
  local c="$1"
  timeout 120 docker exec "$c" sh -c '
    command -v pgrep >/dev/null 2>&1 && pgrep -x Runner.Worker >/dev/null 2>&1 && exit 20
    command -v docker >/dev/null 2>&1 || exit 0
    ids="$(docker ps --all --quiet 2>/dev/null)" || exit 21
    [ -z "$ids" ] && exit 0
    docker rm --force $ids >/dev/null 2>&1 || exit 22
    command -v pgrep >/dev/null 2>&1 && pgrep -x Runner.Worker >/dev/null 2>&1 && exit 20
    [ -z "$(docker ps --all --quiet 2>/dev/null)" ]
  ' >/dev/null 2>&1
}

# Check the outer runner cgroup after cleanup. This catches a detached process
# that did not come from a Docker container. Unknown cgroup data is not a
# failure because older custom images can omit the pids files.
github_runner_pid_pressure() {
  local c="$1" current limit
  current="$(timeout 10 docker exec "$c" sh -c 'cat /sys/fs/cgroup/pids.current' 2>/dev/null)" || return 2
  limit="$(docker inspect -f '{{.HostConfig.PidsLimit}}' "$c" 2>/dev/null)" || return 2
  case "$current" in ''|*[!0-9]*) return 2 ;; esac
  case "$limit" in ''|*[!0-9]*|0) return 2 ;; esac
  [ "$((current * 100))" -ge "$((limit * LIFECYCLE_PID_PRESSURE_PERCENT))" ]
}

github_container_state() {
  docker inspect -f '{{.State.Status}}|{{.State.Running}}|{{.State.Paused}}|{{.State.Restarting}}|{{.State.Pid}}' "$1" 2>/dev/null
}

# Only a positively exited Docker owner may be recycled by the legacy watchdog.
# A missing Worker or an old completion log cannot close GitHub job admission.
# Job-boundary hooks own cleanup while a runner is live. Shared pools use their
# fenced withdrawal protocol instead of this legacy watchdog.
github_runner_exited() {
  local state
  state="$(github_container_state "$1")" || return 1
  [ "$state" = 'exited|false|false|false|0' ]
}

# Each call is one confirmation for every exited slot, so one tick calls this
# once and receives all confirmed slots together. A slot that cannot be inspected
# fails the scan but does not hold back the other slots.
github_lifecycle_candidates() {
  local names c snapshot id provider role index gen marker marked_id count failed=0
  names="$(managed_names)" || return 1
  for c in $names; do
    [ -n "$c" ] || continue
    snapshot="$(managed_runner_snapshot "$c")" || { failed=1; continue; }
    IFS='|' read -r id provider role index gen <<< "$snapshot"
    [ "$provider" = github ] && [ "$role" = runner ] || continue
    marker="$RUNDIR/github-lifecycle.$c"
    if ! github_runner_exited "$id"; then
      rm -f "$marker" 2>/dev/null || true
      continue
    fi
    marked_id=""; count=0
    [ -f "$marker" ] && read -r marked_id count < "$marker"
    [ "$marked_id" = "$id" ] || count=0
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    count=$((count + 1))
    printf '%s %s\n' "$id" "$count" > "$marker"
    if [ "$count" -ge "$LIFECYCLE_CONFIRMATIONS" ]; then
      printf '%s\n' "$c"
    fi
  done
  return "$failed"
}

# Docker can report a healthy listener after its GitHub control-plane session
# becomes stale. Keep a short host-side inventory cache so autoscale can detect
# that mismatch without placing the long-lived PAT in the runner container.
GITHUB_LIVENESS_CACHE="${RUNDIR}/github-runners.cache"
GITHUB_LIVENESS_TTL=300 # seconds between GitHub liveness refreshes
GITHUB_OFFLINE_CONFIRMATIONS=2

# Each runner object arrives as id, name, os, status, busy, then its labels
# (which carry their own id/name). Emit "name|status|id|busy|base" at "busy",
# so the last id and name seen are the runner's own. $1 is the API base path
# that owns the registration.
github_parse_runner_statuses() {
  tr ',' '\n' | awk -v base="${1:-}" '
    /"id"[[:space:]]*:/ { if (match($0, /[0-9]+/)) runner_id = substr($0, RSTART, RLENGTH) }
    /"name"[[:space:]]*:/ {
      s=$0
      sub(/^[^:]*:[[:space:]]*"/, "", s)
      sub(/".*/, "", s)
      runner_name=s
    }
    /"status"[[:space:]]*:/ {
      s=$0
      sub(/^[^:]*:[[:space:]]*"/, "", s)
      sub(/".*/, "", s)
      runner_status=s
    }
    /"busy"[[:space:]]*:/ {
      b = ($0 ~ /true/) ? "true" : (($0 ~ /false/) ? "false" : "")
      if (runner_name != "" && runner_status != "") print runner_name "|" runner_status "|" runner_id "|" b "|" base
      runner_name=""; runner_status=""
    }'
}

# Print the body of every page of the GitHub list at path $1, whose query sets
# per_page (GitHub serves at most 100 per page). $2 is the list's key
# ("runners", "jobs"); every page must carry it. The first page's total_count
# sets the page count (one page without it). Fails when any page fails, so no
# caller acts on a list that stops partway. A list longer than
# GITHUB_LIST_PAGE_LIMIT pages is cut there with a logged warning: the rows
# past the cut are unknown, which callers treat as "do nothing". Page 1 keeps
# its plain path and its ETag entry.
GITHUB_LIST_PAGE_LIMIT=20
gh_api_pages() {
  local path="$1" key="$2" per_page total body page=1 pages=1 url
  case "$path" in *'?'*) ;; *) err "gh_api_pages: $path has no query"; return 1 ;; esac
  per_page="$(grep -oE '[?&]per_page=[0-9]+' <<< "$path" | grep -oE '[0-9]+$')" || per_page=30
  [ "$per_page" -ge 1 ] || per_page=30
  [ "$per_page" -le 100 ] || per_page=100
  while [ "$page" -le "$pages" ]; do
    url="$path"
    [ "$page" = 1 ] || url="${path}&page=${page}"
    body="$(gh_api GET "$url")" || return 1
    case "$body" in *"\"$key\""*) ;; *) return 1 ;; esac
    printf '%s\n' "$body"
    if [ "$page" = 1 ]; then
      total="$(grep -m1 -oE '"total_count"[[:space:]]*:[[:space:]]*[0-9]+' <<< "$body" | grep -oE '[0-9]+$')" || total=0
      pages=$(( (total + per_page - 1) / per_page ))
      [ "$pages" -ge 1 ] || pages=1
      if [ "$pages" -gt "$GITHUB_LIST_PAGE_LIMIT" ]; then
        log "warning: ${path%%\?*} lists $total items; reading only the first $GITHUB_LIST_PAGE_LIMIT pages" >&2
        pages="$GITHUB_LIST_PAGE_LIMIT"
      fi
    fi
    page=$((page + 1))
  done
}

# Print the parsed registrations (see github_parse_runner_statuses) of API base
# $1 from every page of its runner list, once per id. GitHub returns at most
# 100 runners per page, sorted by name, so reading only the first page hides
# the registrations of hosts whose names sort last: they are never
# deregistered or reaped. A runner can move between pages while they are read;
# its later (newer) reading is kept.
github_list_runners() {
  local base="$1" bodies
  bodies="$(gh_api_pages "${base}/actions/runners?per_page=100" runners)" || return 1
  github_parse_runner_statuses "$base" <<< "$bodies" | awk -F'|' '
    !($3 in row) { order[++n] = $3 }
    { row[$3] = $0 }
    END { for (i = 1; i <= n; i++) print row[order[i]] }'
}

# Each start registers under its own name, <host>-<slot>-r<6 hex>. Reusing one
# fixed name per slot let a quickly recreated ephemeral runner collide with the
# previous runner's still-open session; GitHub then deleted the registration
# under the new container. The name is stamped on the container as a label so
# liveness and deregistration match the exact registration.
GITHUB_RUNNER_NAME_LABEL="net.unraid.ci-runner-farm.runner-name"

github_runner_instance_name() {
  local suffix
  suffix="$(od -An -N3 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
  printf '%s' "$suffix" | grep -qE '^[0-9a-f]{6}$' \
    || suffix="$(printf '%06x' $(( ((RANDOM << 15) | RANDOM) & 16777215 )))"
  printf '%s-%s-r%s' "$(host)" "$1" "$suffix"
}

# Is $2 a registration name of slot $1 on this host (per-start or legacy fixed)?
github_registration_of_slot() {
  local base="$(host)-$1"
  case "$2" in
    "$base") return 0 ;;
    "$base"-r[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) return 0 ;;
  esac
  return 1
}

# The registration name of an existing slot container: its label, or the
# legacy fixed name for containers created before per-start names.
github_runner_registration_name() {
  local c="$1" n
  n="$(docker inspect -f "{{ index .Config.Labels \"$GITHUB_RUNNER_NAME_LABEL\" }}" "$c" 2>/dev/null)" || n=""
  if [ "$n" != "$(host)-$c" ] && github_registration_of_slot "$c" "$n"; then
    printf '%s' "$n"
  else
    printf '%s-%s' "$(host)" "$c"
  fi
}

github_runner_liveness_refresh() {
  local now expected_key cached_at cached_key age tmp valid=0 repo
  now="$(date +%s)"
  expected_key="$(printf '%s\0' "$GH_SCOPE" "$GH_OWNER" "$GH_REPOS" | sha256sum | cut -c1-12)"
  if [ -f "$GITHUB_LIVENESS_CACHE" ]; then
    read -r cached_at cached_key < "$GITHUB_LIVENESS_CACHE"
    case "$cached_at" in ''|*[!0-9]*) ;; *)
      age=$((now - cached_at))
      [ "$age" -ge 0 ] && [ "$age" -le "$GITHUB_LIVENESS_TTL" ] \
        && [ "$cached_key" = "$expected_key" ] && return 0
      ;;
    esac
  fi
  tmp="$(mktemp "$RUNDIR/github-liveness.XXXXXX" 2>/dev/null)" || return 1
  if [ "$GH_SCOPE" = org ]; then
    github_list_runners "/orgs/${GH_OWNER}" >> "$tmp" || { rm -f "$tmp"; return 1; }
    valid=1
  else
    for repo in $GH_REPOS; do
      [ -n "$repo" ] || continue
      github_list_runners "/repos/${repo}" >> "$tmp" || { rm -f "$tmp"; return 1; }
      valid=1
    done
  fi
  [ "$valid" = 1 ] || { rm -f "$tmp"; return 1; }
  {
    printf '%s %s\n' "$now" "$expected_key"
    cat "$tmp"
  } > "${tmp}.cache" || { rm -f "$tmp" "${tmp}.cache"; return 1; }
  mv "${tmp}.cache" "$GITHUB_LIVENESS_CACHE" || { rm -f "$tmp" "${tmp}.cache"; return 1; }
  rm -f "$tmp"
}

github_runner_liveness_status() {
  local c="$1" wanted
  wanted="$(github_runner_registration_name "$c")"
  awk -F'|' -v want="$wanted" 'NR > 1 && $1 == want { print $2; exit }' "$GITHUB_LIVENESS_CACHE" 2>/dev/null
}

# Delete GitHub registrations of this host's farm slots that are offline, not
# busy, and owned by no current container: leftovers from runners that exited
# without deregistering. A registration must be seen offline in two separate
# inventory refreshes (at least GITHUB_LIVENESS_TTL apart) before it is deleted,
# and each pass deletes at most GITHUB_STALE_REGISTRATION_BATCH. GitHub itself
# refuses to delete an online or busy runner. Runs in every fleet layout.
GITHUB_STALE_REGISTRATION_BATCH=10
github_reap_stale_registrations() {
  [ "$CI_PROVIDER" = github ] && [ -n "$ACCESS_TOKEN" ] || return 0
  gh_rate_allows_background || return 0
  local names c owned="" cache_at name status id busy base marker count marked_at last now eligible="" failed=0 prefix
  names="$(managed_names)" || return 1
  for c in $names; do
    [ -n "$c" ] || continue
    owned="$owned$(github_runner_registration_name "$c")"$'\n'
  done
  GH_API_BACKGROUND=1 github_runner_liveness_refresh || return 1
  cache_at="$(github_runner_liveness_cache_timestamp)"
  case "$cache_at" in ''|*[!0-9]*) return 1 ;; esac
  prefix="$(host)-ci-runner-"
  local seen=""
  while IFS='|' read -r name status id busy base; do
    case "$name" in "$prefix"*) ;; *) continue ;; esac
    case "$id" in ''|*[!0-9]*) continue ;; esac
    [ "$status" = offline ] && [ "$busy" = false ] || continue
    case "$base" in /orgs/*|/repos/*) ;; *) continue ;; esac
    grep -qxF -- "$name" <<< "$owned" && continue
    seen="$seen$id"$'\n'
    # Marker: offline readings, inventory generation of the last reading, and
    # the time of the last delete attempt (0 = never).
    marker="$RUNDIR/github-stale-registration.$id"
    count=0; marked_at=""; last=0
    [ -f "$marker" ] && read -r count marked_at last < "$marker"
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if [ "$marked_at" != "$cache_at" ]; then
      count=$((count + 1))
      printf '%s %s %s\n' "$count" "$cache_at" "$last" > "$marker"
    fi
    [ "$count" -ge "$GITHUB_OFFLINE_CONFIRMATIONS" ] || continue
    eligible="$eligible$last|$id|$name|$base"$'\n'
  done < <(tail -n +2 "$GITHUB_LIVENESS_CACHE" 2>/dev/null)
  # Attempt the least recently attempted confirmed registrations first, at
  # most one batch per pass: failing requests cannot hold the fleet lock for
  # the whole inventory, and persistent failures cannot starve the rest.
  now="$(date +%s)"
  while IFS='|' read -r last id name base; do
    [ -n "$id" ] || continue
    marker="$RUNDIR/github-stale-registration.$id"
    if gh_api DELETE "${base}/actions/runners/${id}" >/dev/null 2>&1; then
      log "github: deleted stale offline registration $name (id $id)"
      rm -f "$marker"
    else
      log "github: could not delete stale offline registration $name (id $id); will retry"
      read -r count marked_at _ 2>/dev/null < "$marker" || { count="$GITHUB_OFFLINE_CONFIRMATIONS"; marked_at="$cache_at"; }
      printf '%s %s %s\n' "$count" "$marked_at" "$now" > "$marker"
      failed=1
    fi
  done < <(printf '%s' "$eligible" | sort -t'|' -k1,1n -s | head -n "$GITHUB_STALE_REGISTRATION_BATCH")
  # Forget registrations that came back online, were deleted, or became owned.
  for marker in "$RUNDIR"/github-stale-registration.*; do
    [ -e "$marker" ] || break
    grep -qxF -- "${marker##*.}" <<< "$seen" || rm -f "$marker"
  done
  return "$failed"
}

github_runner_liveness_cache_timestamp() {
  awk 'NR == 1 { print $1; exit }' "$GITHUB_LIVENESS_CACHE" 2>/dev/null
}

github_offline_runner_confirmed() {
  local c="$1" status marker count=0 marker_at="" cache_at
  status="$(github_runner_liveness_status "$c")"
  marker="$RUNDIR/github-offline.${c}"
  case "$status" in
    online)
      rm -f "$marker"
      return 1
      ;;
    offline)
      if runner_busy "$c"; then
        rm -f "$marker"
        return 1
      fi
      cache_at="$(github_runner_liveness_cache_timestamp)"
      [ -n "$cache_at" ] || return 1
      [ -f "$marker" ] && read -r count marker_at < "$marker"
      case "$count" in ''|*[!0-9]*) count=0 ;; esac
      if [ "$marker_at" != "$cache_at" ]; then
        count=$((count + 1))
        printf '%s %s\n' "$count" "$cache_at" > "$marker"
      fi
      if [ "$count" -ge "$GITHUB_OFFLINE_CONFIRMATIONS" ]; then
        return 0
      fi
      log "autoscale: GitHub reports $c offline (confirmation $count/$GITHUB_OFFLINE_CONFIRMATIONS); retaining it"
      ;;
    *)
      rm -f "$marker"
      ;;
  esac
  return 1
}

github_scale_down_eligible() { ! runner_busy "$1"; }
github_autoscale_counts() {
  cur="$(current_count)" || return 1
  busy="$(busy_count)" || return 1
  idle=$((cur - busy))
}

github_multi_repo_autoscale() {
  [ "$CI_PROVIDER" = github ] && [ "$GH_SCOPE" = repo ] && ! pool_mode_enabled \
    && [[ "$GH_REPOS" =~ [^[:space:]]+[[:space:]]+[^[:space:]] ]]
}

# Emit run IDs or compatible queued job IDs. Parse each page separately and
# reject truncated inventories instead of treating a missing page as zero.
github_demand_ids() {
  local path="$1" key="$2" page=1 url result total seen=0
  local labels="self-hosted,linux,$RUNNER_LABELS"
  case "$(uname -m)" in x86_64) labels+=,x64 ;; aarch64|arm64) labels+=,arm64 ;; esac
  while [ "$page" -le "$GITHUB_LIST_PAGE_LIMIT" ] && [ "$SECONDS" -lt "$demand_deadline" ]; do
    url="$path"
    [ "$page" = 1 ] || url+="&page=$page"
    result="$(gh_api GET "$url" | php -r '
      $data = json_decode(stream_get_contents(STDIN));
      $key = $argv[1];
      $rows = $data->$key ?? null;
      $total = $data->total_count ?? null;
      if (!is_int($total) || $total < 0 || !is_array($rows)) exit(1);
      echo $total, " ", count($rows), "\n";
      $labels = array_map("trim", explode(",", strtolower($argv[2])));
      foreach ($rows as $row) {
        if (!is_int($row->id ?? null) || $row->id < 1) exit(1);
        if ($key === "jobs") {
          if (!is_string($row->status ?? null)) exit(1);
          if ($row->status !== "queued") continue;
          if (!is_array($row->labels ?? null)) exit(1);
          if (!$row->labels || array_diff(array_map("strtolower", $row->labels), $labels)) continue;
        }
        echo $row->id, "\n";
      }
    ' -- "$key" "$labels")" || return 1
    local size
    read -r total size <<< "$result"
    if [[ "$result" == *$'\n'* ]]; then printf '%s\n' "${result#*$'\n'}"; fi
    seen=$((seen + size))
    [ "$seen" -ne "$total" ] || return 0
    [ "$size" = 100 ] && [ "$seen" -lt "$total" ] || return 1
    page=$((page + 1))
  done
  return 1
}

# One observation per evaluation, outside fleet.lock. A workflow can move
# between lists while we poll, and a running matrix can still have queued jobs.
github_collect_demand() {
  local GH_API_BACKGROUND=1 repo status runs run jobs job
  local -A visited=() counted=()
  [ -n "$ACCESS_TOKEN" ] && gh_rate_allows_background || return 1
  for repo in $GH_REPOS; do
    [[ "$repo" =~ ^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$ ]] || return 1
    [ -z "${repo_demand[$repo]:-}" ] || return 1
    repo_demand[$repo]=0
    for status in queued in_progress; do
      runs="$(github_demand_ids "/repos/$repo/actions/runs?status=$status&per_page=100" workflow_runs)" || return 1
      for run in $runs; do
        [ -z "${visited[$repo/$run]:-}" ] || continue
        visited[$repo/$run]=1
        jobs="$(github_demand_ids "/repos/$repo/actions/runs/$run/jobs?per_page=100" jobs)" || return 1
        for job in $jobs; do
          [ -z "${counted[$repo/$job]:-}" ] || continue
          counted[$repo/$job]=1
          repo_demand[$repo]=$((repo_demand[$repo] + 1))
        done
      done
    done
  done
}

# Reserve matching idle and starting slots before selecting any donors.
github_plan_assignments() {
  local names slot snapshot id provider repo state base
  local -A idle_repos=()
  local previous="" first=""
  [ "${demand_ready:-false}" = true ] && [ "$demand_repos" = "$GH_REPOS" ] &&
    [ "$demand_labels" = "$RUNNER_LABELS" ] && [ "$SECONDS" -lt "$demand_deadline" ] || return 1
  names="$(managed_names)" || return 1
  for slot in $names; do
    snapshot="$(managed_runner_snapshot "$slot")" || return 1
    IFS='|' read -r id provider _ <<< "$snapshot"
    [ "$provider" = github ] || return 1
    base="$(github_drain_runner_base "$id")" || return 1
    repo="${base#/repos/}"
    [ -n "${repo_demand[$repo]:-}" ] || return 1
    state="$(github_runner_state "$id")"
    if [ "$state" = starting ] && [ "${repo_demand[$repo]}" -gt 0 ]; then
      repo_demand[$repo]=$((repo_demand[$repo] - 1))
    elif [ "$state" = idle ]; then
      idle_repos[$slot]="$repo"
    fi
  done
  [ "$SECONDS" -lt "$demand_deadline" ] || return 1
  # Only idle slots can move. Account for starting capacity first, then
  # rotate through surplus slots so one rejected withdrawal cannot starve others.
  if [ -f "$RUNDIR/github-last-donor" ]; then read -r previous < "$RUNDIR/github-last-donor"; fi
  for slot in $(printf '%s\n' "$names" | sort); do
    repo="${idle_repos[$slot]:-}"
    [ -n "$repo" ] || continue
    if [ "${repo_demand[$repo]}" -gt 0 ]; then
      repo_demand[$repo]=$((repo_demand[$repo] - 1))
      repo_idle[$slot]=reserved
      continue
    fi
    repo_idle[$slot]=surplus
    [ -n "$first" ] || first="$slot"
    if [ -z "$repo_donor" ] && [[ "$slot" > "$previous" ]]; then repo_donor="$slot"; fi
  done
  [ -n "$repo_donor" ] || repo_donor="$first"
  for repo in $GH_REPOS; do
    while [ "${repo_demand[$repo]}" -gt 0 ] && [ "${#repo_targets[@]}" -lt "$AUTOSCALE_MAX" ]; do
      repo_targets+=("$repo")
      repo_demand[$repo]=$((repo_demand[$repo] - 1))
    done
  done
}

github_reassign_idle() {
  local slot="$1" github_target_repo="$2" withdraw_repo=true
  printf '%s\n' "$slot" > "$RUNDIR/github-last-donor" || return 1
  log "autoscale: reassigning idle $slot to $github_target_repo"
  cmd_recycle "$slot" >/dev/null
}

github_repo_for_index() {
  local idx="$1"
  if [ -n "${github_target_repo:-}" ]; then echo "$github_target_repo"; return; fi
  # shellcheck disable=SC2206  # GH_REPOS is deliberately space-separated.
  local arr=($GH_REPOS); local n=${#arr[@]}
  [ "$n" -eq 0 ] && { echo ""; return; }
  echo "${arr[$(( (idx-1) % n ))]}"
}

# GitHub REST budget. The farm PAT's hourly limit is shared by every host that
# holds it and by anything else the account runs, so two rules keep background
# polling from starving runner registration:
# - GETs are conditional. Each response is kept with its ETag under
#   $RUNDIR/gh-etag, and GitHub does not count a 304 against the limit, so an
#   unchanged run list or job list costs nothing to re-read.
# - Every response records the core x-ratelimit headers in $RUNDIR/gh-ratelimit.
#   Background readers (poison scan, Fleet queue and run counts) set
#   GH_API_BACKGROUND=1, which makes every one of their requests skip GitHub
#   (exit 3) while fewer than GH_API_RESERVE requests remain before the reset.
GH_API_RESERVE="${CRF_GH_API_RESERVE:-500}"
GH_ETAG_MAX_BYTES=262144

gh_header_value() {
  awk -v name="$2" 'tolower($1) == name ":" { sub(/^[^:]*:[[:space:]]*/, ""); value = $0 } END { print value }' "$1" 2>/dev/null \
    | tr -d '\r'
}

gh_rate_record() {
  local headers="$1" remaining reset resource tmpf
  resource="$(gh_header_value "$headers" x-ratelimit-resource)"
  [ -z "$resource" ] || [ "$resource" = core ] || return 0
  remaining="$(gh_header_value "$headers" x-ratelimit-remaining)"
  reset="$(gh_header_value "$headers" x-ratelimit-reset)"
  case "$remaining" in ''|*[!0-9]*) return 0 ;; esac
  case "$reset" in ''|*[!0-9]*) return 0 ;; esac
  # Parallel requests finish out of order. Keep the lowest count seen for a
  # reset window, and never let a response from an older window replace a
  # newer one, so a late reply cannot restore a higher remaining count.
  (
    command -v flock >/dev/null 2>&1 && flock -w 2 9
    local old_remaining old_reset
    if [ -f "$RUNDIR/gh-ratelimit" ] && read -r old_remaining old_reset < "$RUNDIR/gh-ratelimit"; then
      case "$old_remaining$old_reset" in *[!0-9]*) ;; *)
        [ "$old_reset" -gt "$reset" ] && exit 0
        [ "$old_reset" -eq "$reset" ] && [ "$old_remaining" -le "$remaining" ] && exit 0 ;;
      esac
    fi
    tmpf="$(mktemp "$RUNDIR/gh-ratelimit.XXXXXX" 2>/dev/null)" || exit 0
    if ! { printf '%s %s\n' "$remaining" "$reset" > "$tmpf" && mv -f "$tmpf" "$RUNDIR/gh-ratelimit"; }; then
      rm -f "$tmpf"
    fi
  ) 9>"$RUNDIR/gh-ratelimit.lock"
}

gh_rate_allows_background() {
  local remaining reset
  [ -f "$RUNDIR/gh-ratelimit" ] || return 0
  read -r remaining reset < "$RUNDIR/gh-ratelimit" 2>/dev/null || return 0
  case "$remaining" in ''|*[!0-9]*) return 0 ;; esac
  case "$reset" in ''|*[!0-9]*) return 0 ;; esac
  [ "$(date +%s)" -ge "$reset" ] && return 0
  [ "$remaining" -ge "$GH_API_RESERVE" ]
}

# Cache entry: line 1 the request path (guards against key collisions), line 2
# the ETag, then the body.
gh_etag_file() {
  printf '%s/gh-etag/%s\n' "$RUNDIR" "$(printf '%s' "$1" | cksum | awk '{ print $1 "-" $2 }')"
}

gh_etag_store() {
  local cache="$1" path="$2" headers="$3" body="$4" etag tmpf
  etag="$(gh_header_value "$headers" etag)"
  if [ -z "$etag" ] || [ "$(wc -c < "$body")" -gt "$GH_ETAG_MAX_BYTES" ]; then
    rm -f "$cache"; return 0
  fi
  mkdir -p "${cache%/*}" 2>/dev/null || return 0
  tmpf="$(mktemp "$cache.XXXXXX" 2>/dev/null)" || return 0
  if ! { { printf '%s\n%s\n' "$path" "$etag"; cat "$body"; } > "$tmpf" && mv -f "$tmpf" "$cache"; }; then
    rm -f "$tmpf"
  fi
}

gh_etag_prune() {
  find "$RUNDIR/gh-etag" -type f -mmin +1440 -delete 2>/dev/null || true
}

# Long-lived PATs remain host-side; curl reads credentials from stdin so they do
# not appear in /proc/<pid>/cmdline.
gh_api() {
  github_app_refresh
  [ -n "$ACCESS_TOKEN" ] || return 1
  if [ "${GH_API_BACKGROUND:-0}" = 1 ] && ! gh_rate_allows_background; then return 3; fi
  local method="$1" path="$2" work cache="" etag="" code rc=0
  local conditional=()
  work="$(mktemp -d "${TMPDIR:-/tmp}/crf-gh.XXXXXX" 2>/dev/null)" || return 1
  # GH_API_NO_CACHE=1 marks a one-off GET (for example a lookup by a unique
  # runner name) whose ETag entry would never be read again.
  if [ "$method" = GET ] && [ "${GH_API_NO_CACHE:-0}" != 1 ]; then
    cache="$(gh_etag_file "$path")"
    # Snapshot the entry so a concurrent refresh cannot pair this ETag with
    # another body.
    if cp "$cache" "$work/cached" 2>/dev/null && [ "$(head -1 "$work/cached")" = "$path" ]; then
      etag="$(sed -n 2p "$work/cached")"
      [ -z "$etag" ] || conditional=(-H "If-None-Match: $etag")
    fi
  fi
  code="$(printf 'header = "Authorization: Bearer %s"\n' "$ACCESS_TOKEN" \
    | curl -sSL -m "${GH_API_TIMEOUT:-10}" -X "$method" --config - \
      -H "Accept: application/vnd.github+json" "${conditional[@]}" \
      -D "$work/headers" -o "$work/body" -w '%{http_code}' \
      "https://api.github.com$path" 2>/dev/null)" || code=000
  gh_rate_record "$work/headers"
  case "$code" in
    304)
      if [ -n "$etag" ]; then tail -n +3 "$work/cached"; touch "$cache" 2>/dev/null || true; else rc=1; fi ;;
    2??)
      cat "$work/body" 2>/dev/null
      [ -z "$cache" ] || [ "$code" != 200 ] || gh_etag_store "$cache" "$path" "$work/headers" "$work/body" ;;
    *) rc=1 ;;
  esac
  rm -rf "$work"
  return "$rc"
}

github_registration_token() {
  local target="$1" path
  case "$target" in
    org:*)  path="/orgs/${target#org:}/actions/runners/registration-token" ;;
    repo:*) path="/repos/${target#repo:}/actions/runners/registration-token" ;;
    *) echo ""; return 1 ;;
  esac
  gh_api POST "$path" \
    | grep -o '"token"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 \
    | sed 's/.*"\([^"]*\)"$/\1/'
}

# A successful, complete name-filtered inventory distinguishes absence from a
# permission error. Do not treat a failed request as an unregistered runner.
github_drain_registration() {
  local base="$1" name="$2"
  GH_API_NO_CACHE=1 gh_api GET "${base}/actions/runners?per_page=100&name=$(urlencode "$name")" |
    php -r '
      $data = json_decode(stream_get_contents(STDIN));
      $rows = $data->runners ?? null;
      if (!is_array($rows) || ($data->total_count ?? null) !== count($rows)) exit(1);
      foreach ($rows as $row) {
        if (!is_string($row->name ?? null) || $row->name === ""
            || !is_int($row->id ?? null) || $row->id <= 0 || !is_bool($row->busy ?? null)
            || !in_array($row->status ?? null, ["online", "offline"], true)) exit(1);
      }
      $matches = array_values(array_filter($rows, fn($row) => $row->name === $argv[1]));
      if (count($matches) === 0) { echo "absent"; exit(0); }
      if (count($matches) !== 1) exit(1);
      $row = $matches[0];
      printf("%d %s", $row->id, $row->busy ? "busy" : "idle");
    ' -- "$name"
}

github_drain_group_access_closed() {
  local group="$1"
  GH_API_NO_CACHE=1 gh_api GET "$group" | php -r '
    $group = json_decode(stream_get_contents(STDIN), true);
    exit(($group["id"] ?? null) === (int) $argv[1]
      && ($group["default"] ?? null) === false && ($group["inherited"] ?? null) === false
      && ($group["visibility"] ?? null) === "selected"
      && ($group["allows_public_repositories"] ?? null) === false ? 0 : 1);
  ' -- "${group##*/}" || return 1
  GH_API_NO_CACHE=1 gh_api GET "$group/repositories?per_page=1" | php -r '
    $access = json_decode(stream_get_contents(STDIN));
    exit(($access->total_count ?? null) === 0 && ($access->repositories ?? null) === [] ? 0 : 1);
  '
}

github_validate_drain_route() {
  if [ "$GH_SCOPE" != org ] || [[ ! "${RUNNER_DRAIN_GROUP_ID:-}" =~ ^[1-9][0-9]{0,14}$ ]]; then
    err "Graceful drain requires organization runners and a RUNNER_DRAIN_GROUP_ID."
    return 1
  fi
  github_drain_group_access_closed "/orgs/$GH_OWNER/actions/runner-groups/$RUNNER_DRAIN_GROUP_ID" \
    || { err "GitHub drain group must be a private organization group with no repository access"; return 1; }
}

# Return 0 for a verified member, 1 for a verified non-member, 2 for unknown.
github_drain_group_member() {
  local group="$1" runner_id="$2" name="$3" page response result count found
  for ((page=1; page<=GITHUB_LIST_PAGE_LIMIT; page++)); do
    response="$(GH_API_NO_CACHE=1 gh_api GET "$group/runners?per_page=100&page=$page")" || return 2
    result="$(printf '%s\n' "$response" | php -r '
      $data = json_decode(stream_get_contents(STDIN));
      $rows = $data->runners ?? null;
      $total = $data->total_count ?? null;
      if (!is_array($rows) || !is_int($total) || $total < 0) exit(1);
      $found = false;
      foreach ($rows as $row) {
        if (($row->id ?? null) !== (int) $argv[1]) continue;
        if (($row->name ?? null) !== $argv[2]) exit(1);
        $found = true;
      }
      printf("%d %s", $total, $found ? "found" : "missing");
    ' -- "$runner_id" "$name")" || return 2
    read -r count found <<< "$result"
    [ "$found" != found ] || return 0
    [ "$count" -gt "$((page * 100))" ] || return 1
  done
  return 2
}

# Only read routing identity from the immutable container. Token values must
# stay out of logs and argument lists.
github_drain_runner_base() {
  local id="$1" entry scope="" owner="" repo="" environment
  environment="$(timeout 10 docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$id")" || return 1
  while IFS= read -r entry; do
    case "$entry" in
      RUNNER_SCOPE=*) scope="${entry#*=}" ;;
      ORG_NAME=*) owner="${entry#*=}" ;;
      REPO_URL=https://github.com/*) repo="${entry#REPO_URL=https://github.com/}" ;;
    esac
  done <<< "$environment"
  case "$scope" in
    org)
      [[ "$owner" =~ ^[a-zA-Z0-9-]+$ ]] && [ "$owner" = "$GH_OWNER" ] && [ "$GH_SCOPE" = org ] || return 1
      printf '/orgs/%s\n' "$owner"
      ;;
    repo)
      [[ "$repo" =~ ^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$ ]] && [ "$GH_SCOPE" = repo ] || return 1
      printf '/repos/%s\n' "$repo"
      ;;
    *) return 1 ;;
  esac
}

github_drain_records_dir() {
  local root dir
  root="$(crf_safe_cache_root)" || return 1
  dir="$root/.controller/drain"
  [ "$(realpath -m -- "$dir")" = "$dir" ] || return 1
  install -d -m 0700 -- "$dir" || return 1
  printf '%s\n' "$dir"
}

github_drain_record() {
  local path="$1" record="$2" tmp
  tmp="$(umask 077; mktemp "${path%/*}/.drain.XXXXXX")" || return 1
  if ! printf '%s\n' "$record" >"$tmp" || ! mv -f -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    return 1
  fi
  sync -f "${path%/*}"
}

github_purge_drained_storage() {
  local slot="$1" root path
  root="$(crf_safe_cache_root)" || return 1
  path="$root/docker/$slot"
  [ "$(realpath -m -- "$path")" = "$path" ] || return 1
  if [ -e "$path" ]; then github_pooled_slot_unreferenced "$path" "$root" || return 1; fi
  github_purge_runner_storage "$slot" "$root"
}

# If Docker removed a container before storage cleanup completed, finish
# that exact retired slot. A different container or registration keeps the
# record pending and prevents a false stopped result.
github_drain_recover() {
  local requested_intent="${1:-}" dir path id slot base name runner_id phase intent extra containers
  dir="$(github_drain_records_dir)" || return 1
  for path in "$dir"/*; do
    [ -e "$path" ] || continue
    id="${path##*/}"
    [[ "$id" =~ ^[0-9a-f]{64}$ && -f "$path" && ! -L "$path" ]] || return 1
    IFS='|' read -r slot base name runner_id phase intent extra < "$path" || return 1
    case "${intent:-}" in ''|scale-down) ;; *) return 1 ;; esac
    [ -z "${extra:-}" ] || return 1
    [ -z "$requested_intent" ] || [ "$requested_intent" = "$intent" ] || continue
    if [ -z "${containers+x}" ]; then
      containers="$(timeout 10 docker ps -a --no-trunc --format '{{.ID}}|{{.Names}}')" || return 1
    fi
    [[ "$slot" =~ ^ci-runner-([0-9]+|[a-z][a-z0-9-]{0,23}-[0-9]+)$ ]] || return 1
    if grep -q "^$id|" <<< "$containers"; then
      grep -Fxq "$id|$slot" <<< "$containers" || return 1
      continue
    fi
    case "$base" in
      "/orgs/$GH_OWNER") [ "$GH_SCOPE" = org ] || return 1 ;;
      /repos/*) [[ "$base" =~ ^/repos/[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$ && "$GH_SCOPE" = repo ]] || return 1 ;;
      *) return 1 ;;
    esac
    [[ "$name" =~ ^[a-zA-Z0-9._-]+$ ]] || return 1
    case "$phase" in retiring|retiring-keep-storage) ;; *) return 1 ;; esac
    ! grep -q "|$slot$" <<< "$containers" || return 1
    [ "$(github_drain_registration "$base" "$name")" = absent ] || return 1
    if [ "$phase" = retiring ]; then github_purge_drained_storage "$slot" || return 1; fi
    rm -- "$path" || return 1
  done
}

github_verify_legacy_drain_cache() {
  local id="$1" slot="$2" root label mounts destination source spec expected verified=false
  root="$(crf_safe_cache_root)" || return 1
  label="$(timeout 10 docker inspect --format '{{index .Config.Labels "net.unraid.ci-runner-farm.cache-root"}}' "$id")" || return 1
  case "$label" in
    "$root") return 0 ;;
    ''|'<no value>') ;;
    *) return 1 ;;
  esac
  # Older host-package runners carry no cache label. Require an exact farm
  # bind under the current root, and reject contradictory slot mounts.
  mounts="$(timeout 10 docker inspect --format '{{range .Mounts}}{{if eq .Type "bind"}}{{printf "%s|%s\n" .Destination .Source}}{{end}}{{end}}' "$id")" || return 1
  while IFS='|' read -r destination source; do
    [ -n "$source" ] || continue
    source="$(realpath -m -- "$source")" || return 1
    case "$destination|$source" in
      "/var/lib/docker|$root/docker/$slot"|"/_work|$root/work/$slot"|"/_work|$root/work/$slot/workspace") verified=true ;;
      '/var/lib/docker|'*|'/_work|'*) return 1 ;;
      "/var/lib/containers/storage|$root/work/$slot/podman-root"|"/home/runner/.local/share/containers/storage|$root/work/$slot/podman-runner") verified=true ;;
      '/var/lib/containers/storage|'*|'/home/runner/.local/share/containers/storage|'*) return 1 ;;
      *)
        for spec in $CACHE_MOUNTS; do
          [ "${spec#*:}" = "$destination" ] || continue
          expected="$(crf_safe_mount_subdir "${spec%%:*}")" || continue
          if [ "$source" = "$expected" ]; then verified=true; fi
        done ;;
    esac
  done <<< "$mounts"
  [ "$verified" = false ] || return 0
  # A pre-upgrade runner with a temporary workspace and no slot binds can
  # retire its registration and container. Preserve any unproven host storage.
  local tmpfs
  tmpfs="$(timeout 10 docker inspect --format '{{index .HostConfig.Tmpfs "/_work"}}' "$id")" || return 1
  case "$tmpfs" in ''|'<no value>') return 1 ;; *) return 2 ;; esac
}

# Run under the fleet lock. For a fleet stop, replacement workers must
# already be stopped. Live scale-down callers fence replacement of the
# slot being retired before they enter this path.
github_drain_runner() {
  local slot="$1" requested_intent="${2:-}" expected_id="${3:-}"
  local snapshot id provider parent base name state registration runner_id busy group membership retired_id
  local record_dir record_path recorded_slot recorded_base recorded_name phase intent extra
  local cache_proof=0 retirement=retiring
  local state_format='{{.State.Status}}|{{.State.Running}}|{{.State.Paused}}|{{.State.Restarting}}|{{.State.Pid}}'
  snapshot="$(managed_runner_snapshot "$slot")" || return 1
  IFS='|' read -r id provider _ <<< "$snapshot"
  [ "$provider" = github ] || { err "Graceful GitHub Stop cannot drain $provider runner $slot"; return 1; }
  if [ -n "$requested_intent" ]; then
    [ "$requested_intent" = scale-down ] && [ "$id" = "$expected_id" ] || return 1
    controller_cache_binding_matches && controller_verify_cache_owner "$id" "$slot" || return 1
    retirement=retiring-keep-storage
  fi
  if legacy_drain_pending; then
    github_verify_legacy_drain_cache "$id" "$slot" || cache_proof=$?
    case "$cache_proof" in
      0) ;;
      2) retirement=retiring-keep-storage ;;
      *) err "cannot verify the cache folder for $slot; preserving the runner"; return 1 ;;
    esac
  else
    parent="$(timeout 10 docker inspect --format '{{index .Config.Labels "net.unraid.plugin.workload.parent"}}' "$id")" || return 1
    [ -n "$parent" ] && [ "net.unraid.plugin.workload.parent=$parent" = "${CRF_CONTAINER_PARENT_LABEL:-}" ] \
      || { err "cannot verify controller ownership for $slot"; return 1; }
  fi
  base="$(github_drain_runner_base "$id")" || { err "cannot verify registration scope for $slot"; return 1; }
  name="$(timeout 10 docker inspect --format "{{index .Config.Labels \"$GITHUB_RUNNER_NAME_LABEL\"}}" "$id")" || return 1
  if legacy_drain_pending && { [ -z "$name" ] || [ "$name" = '<no value>' ]; }; then
    local environment
    environment="$(timeout 10 docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$id")" || return 1
    name="$(printf '%s\n' "$environment" | sed -n 's/^RUNNER_NAME=//p')"
  fi
  case "$name" in
    *-"$slot"|*-"$slot"-r[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *) err "cannot verify runner identity for $slot"; return 1 ;;
  esac
  [[ "$name" =~ ^[a-zA-Z0-9._-]+$ ]] || return 1
  state="$(timeout 10 docker inspect --format "$state_format" "$id")" || return 1
  registration="$(github_drain_registration "$base" "$name")" \
    || { err "cannot verify GitHub registration for $slot"; return 1; }
  record_dir="$(github_drain_records_dir)" || return 1
  record_path="$record_dir/$id"
  [ ! -L "$record_path" ] || return 1
  if [ -f "$record_path" ]; then
    IFS='|' read -r recorded_slot recorded_base recorded_name runner_id phase intent extra < "$record_path" || return 1
    [ "$recorded_slot|$recorded_base|$recorded_name" = "$slot|$base|$name" ] || return 1
    [ -z "${extra:-}" ] || return 1
    case "${intent:-}" in ''|scale-down) ;; *) return 1 ;; esac
    [ -z "$requested_intent" ] || [ "$requested_intent" = "$intent" ] || return 1
    if [ "$intent" = scale-down ]; then retirement=retiring-keep-storage; fi
    [[ "$runner_id" = absent || "$runner_id" =~ ^[1-9][0-9]*$ ]] || return 1
    case "$phase" in
      draining) ;;
      retiring|retiring-keep-storage)
        case "$state" in
          'created|false|false|false|0'|'exited|false|false|false|0') ;;
          'dead|false|false|false|0') [ "$intent" = scale-down ] || return 1 ;;
          *) return 1 ;;
        esac
        if [ "$phase" = retiring-keep-storage ]; then retirement="$phase"; fi
        ;;
      *) return 1 ;;
    esac
    [ "$registration" = absent ] || [ "${registration%% *}" = "$runner_id" ] \
      || { err "GitHub registration changed for $slot"; return 1; }
  else
    runner_id="${registration%% *}"
    if [[ "$state" == running* && "$runner_id" == absent ]]; then return 75; fi
    intent="$requested_intent"
    github_drain_record "$record_path" "$slot|$base|$name|$runner_id|draining${intent:+|$intent}" || return 1
  fi
  if [ "$state" = 'created|false|false|false|0' ]; then
    [ "$registration" = absent ] || return 1
  elif [ "$state" != 'exited|false|false|false|0' ] \
    && { [ "$intent" != scale-down ] || [ "$state" != 'dead|false|false|false|0' ]; }; then
    [[ "$state" =~ ^running\|true\|false\|false\|[1-9][0-9]*$ ]] || return 75
    [ "$registration" != absent ] || return 75
    if [[ "$base" != /orgs/* || ! "${RUNNER_DRAIN_GROUP_ID:-}" =~ ^[1-9][0-9]{0,14}$ ]]; then
      log "waiting for $slot to exit; withdrawing a live runner requires an organization drain group"
      return 75
    fi
    group="$base/actions/runner-groups/$RUNNER_DRAIN_GROUP_ID"
    github_drain_group_access_closed "$group" \
      || { err "GitHub drain group must be a private organization group with no repository access"; return 1; }
    membership=0
    github_drain_group_member "$group" "$runner_id" "$name" || membership=$?
    case "$membership" in
      0) ;;
      1)
        if ! GH_API_NO_CACHE=1 gh_api PUT "$group/runners/$runner_id" >/dev/null; then
          # An ephemeral runner can finish and deregister during the move.
          [ "$(github_drain_registration "$base" "$name")" = absent ] && return 75
          return 1
        fi
        log "withdrew $slot from GitHub job routing; waiting for active work to finish"
        return 75
        ;;
      *) return 1 ;;
    esac
    [ "$(github_drain_registration "$base" "$name")" = "$runner_id idle" ] || return 75
    github_listener_idle "$id" || return 75
    provider_stop_owned_runner "$slot" "$id" github || return 1
    [ "$(timeout 10 docker inspect --format "$state_format" "$id")" = 'exited|false|false|false|0' ] || return 1
  fi

  registration="$(github_drain_registration "$base" "$name")" || return 1
  if [ "$registration" != absent ]; then
    read -r retired_id busy <<< "$registration"
    [ "$retired_id" = "$runner_id" ] || { err "GitHub registration changed for $slot"; return 1; }
    [ "$busy" = idle ] || return 75
    GH_API_NO_CACHE=1 gh_api DELETE "$base/actions/runners/$runner_id" >/dev/null || return 1
    [ "$(github_drain_registration "$base" "$name")" = absent ] || return 1
  fi
  github_drain_record "$record_path" "$slot|$base|$name|$runner_id|$retirement${intent:+|$intent}" || return 1
  timeout 30 docker rm "$id" >/dev/null || return 1
  if [ "$retirement" = retiring ]; then github_purge_drained_storage "$slot" || return 1; fi
  rm -- "$record_path"
}

# Prove that the long-lived PAT can mint a token for the replacement target
# without retaining that short-lived token in Docker argv. A recycle can spend
# many hours draining an old GitLab manager, so the real registration token is
# minted only after removal; this probe keeps the pre-removal failure guard.
github_replacement_preflight() {
  local idx="$1" target repo probe
  if [ "$GH_SCOPE" = org ]; then
    target="org:$GH_OWNER"
  else
    repo="$(github_repo_for_index "$idx")"
    [ -n "$repo" ] || { err "no GitHub repository configured for slot $idx"; return 1; }
    target="repo:$repo"
  fi
  probe="$(github_registration_token "$target")"
  [ -n "$probe" ] \
    || { err "could not verify GitHub runner-registration permission for ${target#*:}"; return 1; }
}

# Delete the slot's registration $2 (default: the legacy fixed name), plus any
# other offline, idle registrations of the same slot left by earlier starts.
# The own registration is looked up by exact name (GitHub's name filter), one
# request however many runners the scope has. Earlier starts come from the
# paged liveness inventory, so a removal never reads the whole runner list;
# github_reap_stale_registrations deletes any that inventory has not seen yet.
github_deregister_runner_api() {
  local c="$1" rname="${2:-}" idx repo base="${3:-}" runners own listed id name
  [ -n "$ACCESS_TOKEN" ] && [ -n "$c" ] || return 0
  [ -n "$rname" ] || rname="$(host)-${c}"
  if [ "$GH_SCOPE" = "org" ]; then
    base="/orgs/${GH_OWNER}"
  elif [ -z "$base" ]; then
    idx="${c##*-}"; repo="$(github_repo_for_index "$idx")"
    [ -n "$repo" ] || return 0
    base="/repos/${repo}"
  fi
  # The slot's own registration is matched by exact name alone and always
  # attempted (GitHub refuses an online or busy runner).
  if runners="$(GH_API_NO_CACHE=1 gh_api_pages "${base}/actions/runners?per_page=100&name=$(urlencode "$rname")" runners)"; then
    own="$(github_parse_runner_statuses "$base" <<< "$runners" | awk -F'|' -v want="$rname" '$1 == want && !found { print $3; found = 1 }')"
  else
    own=""
    log "warning: could not look up $rname on GitHub; the stale-registration pass deletes it once it is offline"
  fi
  # Earlier starts of the same slot are deleted only when offline and idle.
  listed="$(while IFS='|' read -r name status id busy owner; do
      [ -n "$name" ] && [ "$name" != "$rname" ] && [ "$owner" = "$base" ] || continue
      [ "$status" = offline ] && [ "$busy" = false ] || continue
      if github_registration_of_slot "$c" "$name"; then printf '%s|%s\n' "$id" "$name"; fi
    done < <(tail -n +2 "$GITHUB_LIVENESS_CACHE" 2>/dev/null))"
  [ -z "$own" ] || listed="$own|$rname"$'\n'"$listed"
  while IFS='|' read -r id name; do
    case "$id" in ''|*[!0-9]*) continue ;; esac
    if gh_api DELETE "${base}/actions/runners/${id}" >/dev/null 2>&1; then
      log "deregistered $name from GitHub (id $id)"
    else
      log "warning: could not deregister $name (id $id) from GitHub — a stale offline runner may linger"
    fi
  done <<< "$listed"
}

# With GH_API_BACKGROUND=1, stop launching batches once the reserve is reached
# and return 3 so the caller keeps its previous snapshot instead of publishing
# a partial count.
github_fetch_all() {
  local suffix="$1" outdir="$2" maxpar="${3:-8}" timeout="${4:-10}"
  local n=0 r blocked=0
  for r in $GH_REPOS; do
    [ -n "$r" ] || continue
    if [ "${GH_API_BACKGROUND:-0}" = 1 ] && [ $((n % maxpar)) -eq 0 ] && ! gh_rate_allows_background; then
      blocked=1; break
    fi
    n=$((n+1))
    GH_API_TIMEOUT="$timeout" gh_api GET "/repos/${r}${suffix}" > "$outdir/$n" 2>/dev/null &
    [ $((n % maxpar)) -eq 0 ] && wait
  done
  wait
  [ "${GH_API_BACKGROUND:-0}" = 1 ] && ! gh_rate_allows_background && blocked=1
  [ "$blocked" = 0 ] || return 3
}

github_public_repo_problem() {
  [ "$GH_SCOPE" = "repo" ] || { echo ""; return; }
  { [ "$DIND" = "true" ] || [ "$SHARE_DOCKER_SOCK" = "true" ]; } || { echo ""; return; }
  [ -n "$ACCESS_TOKEN" ] || { echo ""; return; }
  local cached; cached="$(security_cache_get)" && { printf '%s' "$cached"; return; }
  local pub="" repo vis tmpd n=0
  tmpd="$(mktemp -d 2>/dev/null)"
  [ -n "$tmpd" ] || { echo ""; return; }
  github_fetch_all "" "$tmpd" 8 5
  for repo in $GH_REPOS; do
    [ -n "$repo" ] || continue
    n=$((n+1))
    vis="$(grep -o '"visibility"[[:space:]]*:[[:space:]]*"[^"]*"' "$tmpd/$n" 2>/dev/null | head -1 | sed 's/.*"\([^"]*\)"$/\1/')"
    [ "$vis" = "public" ] && pub="$pub ${repo}"
  done
  rm -rf "$tmpd"
  local msg=""
  [ -n "$pub" ] && msg="PUBLIC repo(s) targeted while runners are privileged (DinD / host docker.sock):${pub}. Fork-PR code on a public repo would run as root on this server. Use trusted/private repos only, or an org runner-group restricted to private repos. See the Security section of the plugin README."
  security_cache_put "$msg"
  printf '%s' "$msg"
}

# ── Build-poison detection ───────────────────────────────────────────────────
# A crashed nested dockerd can leave a slot's persistent buildkit store with
# dangling lease references or missing snapshot parents; every later build on
# that slot then fails with either
#   ERROR: failed to solve: lease "...": not found
# or
#   failed to stat parent: stat /var/lib/buildkit/runc-overlayfs/snapshots/snapshots/<n>/fs: no such file or directory
# while the runner stays healthy and keeps accepting jobs. Nothing host-side
# ever sees that error: the nested daemon does not log solve failures and job
# step output exists only in the uploaded GitHub job log. So detection reads
# what the jobs themselves saw — recent failed workflow runs, their jobs that
# ran on THIS host's slots, and each such job's log — looking for the lease
# signatures. Rate-bounded and cached: an idle fleet revalidates one runs
# listing per repo per POISON_SCAN_INTERVAL (a free 304 while nothing new has
# failed), job lists revalidate the same way, log downloads happen at most once
# per failed job ever (the seen cache), and the whole scan pauses while the
# credential is below GH_API_RESERVE.
GITHUB_POISON_SIGNATURE='failed to solve: lease "[^"]*": not found|failed to stat parent: stat /var/lib/buildkit/runc-overlayfs/snapshots/snapshots/[0-9]+/fs: no such file or directory'

# IDs of recent failed workflow runs for one repo, newest first. The pretty
# GitHub JSON puts every field on its own line; a run object's own "id" is the
# only anchored "id" key that is later followed by "head_branch", which nested
# objects (repository, check suite) never carry.
github_recent_failed_runs() {
  local repo="$1" cutoff="$2" url body
  url="/repos/${repo}/actions/runs?status=failure&per_page=5"
  [ -n "$cutoff" ] && url="${url}&created=%3E${cutoff}"
  body="$(gh_api GET "$url")" || return 1
  printf '%s\n' "$body" | awk '
    /^[[:space:]]*"id":/ { if (match($0, /[0-9]+/)) last = substr($0, RSTART, RLENGTH) }
    /^[[:space:]]*"head_branch":/ { if (last != "") { print last; last = "" } }'
}

# "jobid|slot" for each failed job of one run (latest attempt) that executed on
# one of this host's managed slots. Per job object the fields arrive as: "id",
# then the job-level "conclusion" (before the steps array, whose steps carry
# their own "conclusion" but never an anchored "id"), then "runner_name".
github_failed_local_jobs() {
  local repo="$1" run_id="$2" body
  body="$(gh_api_pages "/repos/${repo}/actions/runs/${run_id}/jobs?per_page=50" jobs)" || return 1
  printf '%s\n' "$body" | awk -v host="$(host)-" -v prefix="${NAME_PREFIX}-" '
    /^[[:space:]]*"id":/ { if (match($0, /[0-9]+/)) { jid = substr($0, RSTART, RLENGTH); conc = "" } }
    /^[[:space:]]*"conclusion":/ {
      if (conc == "") { s = $0; sub(/^[^:]*:[[:space:]]*"?/, "", s); sub(/"?,?[[:space:]]*$/, "", s); conc = s }
    }
    /^[[:space:]]*"runner_name":/ {
      s = $0; sub(/^[^:]*:[[:space:]]*"/, "", s); sub(/".*/, "", s)
      if (jid != "" && conc == "failure" && index(s, host) == 1) {
        slot = substr(s, length(host) + 1)
        sub(/-r[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]$/, "", slot)
        if (slot ~ ("^" prefix "[0-9]+$")) print jid "|" slot
      }
      jid = ""; conc = ""
    }'
}

# Does one failed job's log carry a supported build-poison signature? The logs
# endpoint redirects to short-lived blob storage; the PAT enters curl through
# config stdin (never argv), like gh_api. Size/time caps keep a runaway log
# from stalling the tick — a poisoned build dies in its first minute, so the
# logs that matter are small. grep without -q reads to EOF, so pipefail cannot
# turn an early-match SIGPIPE into a false negative.
github_job_log_poisoned() {
  local repo="$1" job_id="$2" status headers
  github_app_refresh
  [ -n "$ACCESS_TOKEN" ] || return 2
  # A job-log request spends the core limit too: honour the reserve (an
  # uncertain result, so the job is retried later) and record the headers.
  if [ "${GH_API_BACKGROUND:-0}" = 1 ] && ! gh_rate_allows_background; then return 2; fi
  headers="$(mktemp "${TMPDIR:-/tmp}/crf-gh-log.XXXXXX" 2>/dev/null)" || return 2
  # Capture every pipe status, including transport failure. Only a complete
  # download can become a durable seen job; uncertain downloads retry later.
  local outcomes=()
  {
    printf 'header = "Authorization: Bearer %s"\n' "$ACCESS_TOKEN" \
      | curl -fsSL -m 30 --max-filesize 8000000 --config - \
        -H "Accept: application/vnd.github+json" -D "$headers" \
        "https://api.github.com/repos/${repo}/actions/jobs/${job_id}/logs" 2>/dev/null \
      | grep -E "$GITHUB_POISON_SIGNATURE" >/dev/null 2>&1
    outcomes=("${PIPESTATUS[@]}")
  } || true
  gh_rate_record "$headers"
  rm -f "$headers"
  [ "${outcomes[0]}" -eq 0 ] && [ "${outcomes[1]}" -eq 0 ] || return 2
  status="${outcomes[2]}"
  [ "$status" -le 1 ] || return 2
  return "$status"
}

github_build_poison_scan() {
  [ "$DIND" = "true" ] || return 0     # no nested daemon, no buildkit store to poison
  [ -n "$ACCESS_TOKEN" ] || return 0
  local stampf="$RUNDIR/poison-scan.stamp" seenf="$RUNDIR/poison-scan.seen"
  # Dynamic scope: every gh_api and job-log request below checks the reserve.
  local GH_API_BACKGROUND=1
  local now last=0 cutoff repo run_id line jid slot snapshot id provider role index gen log_status
  now="$(date +%s)"
  [ -f "$stampf" ] && read -r last < "$stampf"
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -lt "$POISON_SCAN_INTERVAL" ] && return 0
  gh_rate_allows_background || return 0
  echo "$now" > "$stampf"
  gh_etag_prune
  # GNU date on Unraid; an environment without epoch -d support just drops the
  # created filter and lets the seen cache bound the rework instead. The cutoff
  # is rounded down to the hour so each repo's run-list URL stays the same for
  # an hour and revalidates with a free 304. The lookback is therefore 30-90
  # minutes; the seen cache keeps the longer window from repeating work.
  cutoff="$(date -u -d "@$(( (now - POISON_SCAN_LOOKBACK) / 3600 * 3600 ))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
  [ -f "$seenf" ] || : > "$seenf"
  for repo in $GH_REPOS; do
    [ -n "$repo" ] || continue
    for run_id in $(github_recent_failed_runs "$repo" "$cutoff"); do
      for line in $(github_failed_local_jobs "$repo" "$run_id"); do
        jid="${line%%|*}"; slot="${line##*|}"
        grep -qx "$jid" "$seenf" 2>/dev/null && continue
        log_status=0
        github_job_log_poisoned "$repo" "$jid" || log_status=$?
        [ "$log_status" -le 1 ] || continue
        if [ "$log_status" -eq 1 ]; then echo "$jid" >> "$seenf"; continue; fi
        # Flag the slot with its current immutable container ID so the healer
        # can discard the flag if the slot is replaced before repair runs.
        snapshot="$(managed_runner_snapshot "$slot" 2>/dev/null)" || continue
        IFS='|' read -r id provider role index gen <<< "$snapshot"
        log "selfheal: job $jid on $slot failed with corrupt buildkit metadata -> flagging for repair"
        echo "$id" > "$RUNDIR/poison-pending.$slot" || continue
        echo "$jid" >> "$seenf"
      done
    done
  done
  tail -500 "$seenf" > "$seenf.tmp" 2>/dev/null && mv "$seenf.tmp" "$seenf"
  return 0
}

github_registry_credentials() {
  if [ -z "$pass" ]; then
    case "$REGISTRY_SERVER" in
      ghcr.io|*.ghcr.io) pass="$ACCESS_TOKEN"; [ -z "$user" ] && user="$GH_OWNER" ;;
    esac
  fi
}

# Reuse the native Docker reference inventory before retiring pooled stores.
# This is an observation fence, not authority to clean an externally owned store.
# Ignore the controller's own cache-root bind. Continue accounting for other
# mounts on that controller, other containers, and the host mount table.
github_drain_controller_exclusion() {
  local directory="$1" root="$2" id="${CRF_CONTROLLER_CONTAINER_ID:-}" owner labels mounts source dest canonical target
  [ -n "$id" ] || return 0
  [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1
  owner="${CRF_CONTAINER_PARENT_LABEL#*=}"
  labels="$(timeout -k 2 10 docker inspect -f '{{.Id}}|{{index .Config.Labels "net.unraid.plugin.id"}}/{{index .Config.Labels "net.unraid.plugin.workload.id"}}' "$id")" || return 1
  [ "$labels" = "$id|$owner" ] || return 1
  mounts="$(timeout -k 2 10 docker inspect -f '{{range .Mounts}}{{printf "%s|%s\n" .Source .Destination}}{{end}}' "$id")" || return 1
  while IFS='|' read -r source dest; do
    [ -n "$source" ] || continue
    canonical="$(realpath -m -- "$source")" || return 1
    [[ "$dest" = /* ]] || return 1
    target="$(realpath -m -- "$dest")" || return 1
    if crf_mount_destinations_overlap "$directory" "$canonical" ||
      crf_mount_destinations_overlap "$directory" "$target"; then
      [ "$source" = "$root" ] && [ "$dest" = "$root" ] || return 1
    fi
  done <<< "$mounts"
  printf '%s\n' "$id"
}

github_pooled_slot_unreferenced() {
  local directory="$1" drain_root="${2:-}" references kind path excluded=""
  if [ -n "$drain_root" ]; then
    excluded="$(github_drain_controller_exclusion "$directory" "$drain_root")" \
      || { err "Cannot verify the controller's cache mount; preserving it"; return 1; }
  fi
  references="$(crf_docker_storage_references "$excluded")" \
    || { err "Cannot verify pooled slot storage references; preserving it"; return 1; }
  while IFS='|' read -r kind path; do
    [ -n "$path" ] || continue
    case "$kind" in
      consumer)
        if crf_mount_destinations_overlap "$directory" "$path"; then
          err "A container still references pooled slot storage; preserving it"; return 1
        fi ;;
      mount)
        case "$path" in "$directory"|"$directory"/*)
          err "Pooled slot storage still contains a mount; preserving it"; return 1 ;;
        esac ;;
      *) return 1 ;;
    esac
  done <<< "$references"
}

# Delete workspaces that earlier resets moved aside. Use the same verified
# controller cache bind exclusion as retirement, including on later sweeps.
# Removal never follows symlinks or crosses into another filesystem.
github_work_trash_sweep() {
  local root trash pass entry
  root="$(crf_safe_cache_root)" || return 1
  trash="$root/work/.trash"
  [ -d "$trash" ] && [ ! -L "$trash" ] || return 0
  for pass in 1 2 3; do
    [ -n "$(find "$trash" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ] || return 0
    while IFS= read -r -d '' entry; do
      if [ -e "$entry/podman-root" ] || [ -e "$entry/podman-runner" ]; then
        github_pooled_slot_unreferenced "$entry" "$root" || continue
      fi
      rm -rf --one-file-system -- "$entry" 2>/dev/null || true
    done < <(find "$trash" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
  done
}

# A large workspace can take a while to delete, so do it outside fleet.lock.
# The worker closes every inherited descriptor that may hold a lock or the
# caller's output pipe, and one worker at a time deletes the trash.
github_work_trash_sweep_async() {
  (
    exec 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- </dev/null >/dev/null 2>&1
    if command -v flock >/dev/null 2>&1; then
      exec 9>"$RUNDIR/work-trash.lock" && flock -n 9 || exit 0
    fi
    github_work_trash_sweep
  ) &
}

# An ephemeral runner is a new runner for each job, so its bind workspace must
# not carry anything over from the slot's previous runner. Give every new
# container an empty directory. The old tree is renamed into work/.trash on the
# same filesystem and deleted in the background; if it cannot be renamed, it is
# removed in place. Removal never follows symlinks or crosses into another
# filesystem, and runs only under a validated CACHE_ROOT. Any doubt leaves the
# runner unstarted instead of reusing the tree.
github_fresh_work_dir() {
  local name="$1" root parent dir trash inspect_err
  case "$name" in
    ''|.*|*[!A-Za-z0-9._-]*) err "refusing a workspace reset for invalid runner name '$name'"; return 1 ;;
  esac
  root="$(crf_safe_cache_root)" \
    || { err "refusing a workspace reset under unsafe CACHE_ROOT '$CACHE_ROOT'"; return 1; }
  parent="$root/work"
  mkdir -p -- "$parent" || { err "could not create the workspace root $parent"; return 1; }
  # Also rejects a symlinked work root.
  [ "$(realpath -e -- "$parent" 2>/dev/null)" = "$parent" ] \
    || { err "refusing a workspace reset: $parent does not resolve to itself"; return 1; }
  # A same-named container may still be using the directory. Proceed only when
  # Docker positively reports that no such container exists.
  if inspect_err="$(docker container inspect "$name" 2>&1 >/dev/null)"; then
    err "refusing to reset the workspace of existing container $name"; return 1
  fi
  case "$inspect_err" in
    *"No such container"*|*"No such object"*) ;;
    *) err "refusing a workspace reset: could not confirm that no container named $name exists"; return 1 ;;
  esac
  dir="$parent/$name"
  if [ "${PODMAN_POOL_STORAGE:-false}" = true ] || [ -e "$dir/podman-root" ] || [ -e "$dir/podman-runner" ]; then
    [ ! -L "$dir" ] || { err "Refusing a symlinked pooled slot"; return 1; }
    if [ -e "$dir" ]; then github_pooled_slot_unreferenced "$dir" || return 1; fi
  fi
  trash="$parent/.trash"
  if [ -e "$dir" ] || [ -L "$dir" ]; then
    # A slot directory that is its own mount (a dataset, subvolume or tmpfs) is
    # neither emptied nor reused; removing that mount is the operator's call.
    if [ ! -L "$dir" ] && [ "$(stat -c %d -- "$dir" 2>/dev/null)" != "$(stat -c %d -- "$parent" 2>/dev/null)" ]; then
      err "refusing a workspace reset: $dir is a separate mount; remove it so $name can start"; return 1
    fi
    # Same-device check: a rename must never turn into a copy.
    if [ ! -L "$trash" ] && mkdir -p -- "$trash" 2>/dev/null \
      && [ "$(realpath -e -- "$trash" 2>/dev/null)" = "$trash" ] \
      && [ "$(stat -c %d -- "$dir" 2>/dev/null)" = "$(stat -c %d -- "$trash" 2>/dev/null)" ]; then
      mv -T -- "$dir" "$trash/$name.$(date +%s).$$.$RANDOM" 2>/dev/null || true
    fi
    if [ -e "$dir" ] || [ -L "$dir" ]; then
      log "could not move the previous workspace of $name aside; deleting it in place" >&2
      rm -rf --one-file-system -- "$dir" 2>/dev/null || true
    fi
  fi
  if [ -d "$trash" ] && [ ! -L "$trash" ] \
    && [ -n "$(find "$trash" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
    github_work_trash_sweep_async
  fi
  # Fails while anything, even a dangling symlink, is still at the slot path.
  mkdir -- "$dir" 2>/dev/null \
    || { err "could not replace the previous workspace of $name (a mount or immutable file inside it?); runner not started"; return 1; }
  printf '%s\n' "$dir"
}

github_build_args() {
  local idx="$1"
  local name="${2:-${NAME_PREFIX}-${idx}}" role="${CRF_CONTAINER_ROLE:-runner}" host_service_ip image kvm_gid=''
  crf_podman_pool_settings_valid || return 1
  crf_user_share_mount_config_problem || return 1
  github_validate_runner_dns || return 1
  local pnpm_store_dest='' blob_cache_dest='' cache_spec cache_dest
  for cache_spec in $CACHE_MOUNTS; do
    case "$cache_spec" in
      pnpm-store|pnpm-store:*)
        cache_dest="${cache_spec#*:}"
        [ -z "$pnpm_store_dest" ] \
          || { err "pnpm-store must have exactly one cache destination"; return 1; }
        printf '%s' "$cache_dest" | grep -qE '^/[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$' \
          || { err "pnpm-store requires an absolute writable cache destination"; return 1; }
        case "$cache_dest" in *//*|*/../*|*/./*|*/..|*/.|/_work)
          err "pnpm-store destination must be canonical and distinct from the workspace mount"; return 1 ;;
        esac
        pnpm_store_dest="$cache_dest"
        ;;
      blob-cache|blob-cache:*)
        cache_dest="${cache_spec#*:}"
        [ -z "$blob_cache_dest" ] \
          || { err "blob-cache must have exactly one cache destination"; return 1; }
        printf '%s' "$cache_dest" | grep -qE '^/[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$' \
          || { err "blob-cache requires an absolute writable cache destination"; return 1; }
        case "$cache_dest" in *//*|*/../*|*/./*|*/..|*/.|/_work|/_work/*)
          err "blob-cache destination must be canonical and outside the workspace mount"; return 1 ;;
        esac
        blob_cache_dest="$cache_dest"
        ;;
    esac
  done
  image="$(effective_image)" || return 1
  host_service_ip="$(runner_host_service_ipv4)" \
    || { err "could not resolve this farm host's local service address"; return 1; }
  case ",$RUNNER_LABELS," in
    *,kvm,*)
      if crf_host_view_docker; then
        # The Docker probe prints only the group on success and only its
        # reason (on stderr) on failure; keep that reason in the error.
        local kvm_out
        if ! kvm_out="$(github_kvm_gid "$image" 2>&1)" || ! [[ "$kvm_out" =~ ^[0-9]{1,10}$ ]]; then
          kvm_out="${kvm_out%%$'\n'*}"
          err "runner label kvm requires group-writable /dev/kvm${kvm_out:+ ($kvm_out)}"
          return 1
        fi
        kvm_gid="$kvm_out"
        # Seen by crf_confgen below (bash locals are dynamically scoped).
        local GITHUB_BUILD_KVM_GID="$kvm_gid"
      else
        kvm_gid="$(github_kvm_gid 2>/dev/null)" \
          || { err "runner label kvm requires group-writable /dev/kvm"; return 1; }
      fi
      ;;
  esac
  local registration_labels="$RUNNER_LABELS" runner_name
  runner_name="$(github_runner_instance_name "$name")"
  ARGS_TMPDIR=""
  ARGS=(
    -d --restart=no
    --name "$name" --hostname "$name"
    --pids-limit=4096
    --label "${MANAGED_LABEL%=*}=true"
    --label "net.unraid.ci-runner-farm.provider=github"
    --label "net.unraid.ci-runner-farm.role=${role}"
    --label "net.unraid.ci-runner-farm.index=${idx}"
    --label "net.unraid.ci-runner-farm.pool=${CRF_POOL_ID:-default}"
    --label "net.unraid.ci-runner-farm.confgen=$(crf_confgen)"
    --label "${GITHUB_RUNNER_NAME_LABEL}=${runner_name}"
    --add-host "host.docker.internal:host-gateway"
    --add-host "runner-farm.host:${host_service_ip}"
    -e RUNNER_NAME="$runner_name"
    -e LABELS="$registration_labels"
    -e DISABLE_AUTO_UPDATE="true"
    -e DISABLE_AUTOMATIC_DEREGISTRATION="true"
    -e RUN_AS_ROOT="$RUN_AS_ROOT"
    -e RUNNER_ALLOW_RUNASROOT="1"
    -e RUNNER_WORKDIR="/_work"
    -e npm_config_cache="/home/runner/.npm"
  )
  local cache_binding
  if [ -z "${CRF_BOUND_CACHE_ROOT:-}" ] && cache_binding="$(crf_safe_cache_root 2>/dev/null)"; then
    ARGS+=( --label "net.unraid.ci-runner-farm.cache-root=$cache_binding" )
  fi
  github_pool_labels_exact && ARGS+=( -e NO_DEFAULT_LABELS=true )
  [ -z "$kvm_gid" ] || ARGS+=( --device /dev/kvm --group-add "$kvm_gid" -e "KVM_GID=$kvm_gid" )
  [ "$EPHEMERAL" = "true" ] && ARGS+=( -e EPHEMERAL="true" )
  local m hostdir
  for m in $CACHE_MOUNTS; do
    [ -n "$m" ] || continue
    hostdir="$(crf_safe_mount_subdir "${m%%:*}")" || { err "skipping unsafe cache mount '${m%%:*}'"; continue; }
    ARGS+=( -v "$hostdir:${m#*:}" )
    if [ "${m%%:*}" = pnpm-store ]; then
      # pnpm otherwise chooses a store on the project's filesystem, which is
      # workspace RAM when WORK_TMPFS_SIZE is set. Configure the admitted bind
      # before any job or setup-node cache restore; support pnpm 11 and 10.
      ARGS+=( -e "PNPM_CONFIG_STORE_DIR=$pnpm_store_dest" -e "npm_config_store_dir=$pnpm_store_dest" -e "CI_PNPM_RECOVERY_DIR=$pnpm_store_dest" )
    elif [ "${m%%:*}" = blob-cache ]; then
      # Jobs find the shared content-addressed cache here. Readers verify every
      # object on their own copy, so the directory's content is untrusted.
      ARGS+=( -e "CI_BLOB_CACHE_DIR=$blob_cache_dest" )
    elif [ "${m%%:*}" = ms-playwright ]; then
      # See crf_cache_mounts_share_playwright: another slot's install must not
      # delete a browser build this slot is running.
      ARGS+=( -e PLAYWRIGHT_SKIP_BROWSER_GC=1 )
    fi
  done
  local share_spec share_source share_rest share_dest share_mode share_mount
  local -a share_specs=()
  read -r -a share_specs <<< "$USER_SHARE_MOUNTS"
  for share_spec in "${share_specs[@]}"; do
    share_source="${share_spec%%:*}"; share_rest="${share_spec#*:}"
    share_dest="${share_rest%:*}"; share_mode="${share_rest##*:}"
    share_source="$(crf_user_share_mount_source "$share_source")" || return 1
    share_mount="type=bind,src=${share_source},dst=${share_dest}"
    [ "$share_mode" = ro ] && share_mount+=",readonly"
    ARGS+=( --mount "$share_mount" )
  done
  [ -n "$RUNNER_CPUS" ]   && ARGS+=( --cpus="$RUNNER_CPUS" )
  crf_timing_mark args_base
  if [ "${CPU_PINNING:-false}" = true ]; then
    # Keep --cpus as the Docker CPU quota alongside the selected CPU set.
    # Placement failure is never fatal; the runner then starts unpinned.
    local cpuset
    if cpuset="$(crf_cpu_pinning_cpuset "$RUNNER_CPUS" "$name")" && [ -n "$cpuset" ]; then
      ARGS+=( --cpuset-cpus="$cpuset" --label "net.unraid.ci-runner-farm.cpuset=${cpuset}" )
    fi
    crf_timing_mark cpuset
  fi
  [ -n "$RUNNER_MEMORY" ] && ARGS+=( --memory="$RUNNER_MEMORY" )
  [ "$NETWORK_ISOLATION" != "off" ] && ARGS+=( --network "$RUNNER_NETWORK" )
  local -a runner_dns
  local dns
  read -r -a runner_dns <<< "${RUNNER_DNS:-}"
  for dns in "${runner_dns[@]}"; do ARGS+=( --dns "$dns" ); done
  if [ "$DIND" = "true" ]; then
    # The runner image bootstraps cgroup v2 before the base entrypoint starts
    # dockerd. Make the namespace boundary explicit so that bootstrap can never
    # write the host hierarchy, even if the engine default changes.
    ARGS+=( --privileged --cgroupns=private -e START_DOCKER_SERVICE=true )
    mkdir -p "$CACHE_ROOT/docker/$name" "$CACHE_ROOT/dind-logs/$name"
    ARGS+=( -v "$CACHE_ROOT/docker/$name:/var/lib/docker" )
    ARGS+=( -v "$CACHE_ROOT/dind-daemon.json:/etc/docker/daemon.json:ro" )
    ARGS+=( -v "$CACHE_ROOT/dind-logs/$name:/var/log/dind" )
    # A persistent DinD store outlives every job. Ephemeral slots reuse theirs
    # too, so a store budget also installs the job-completed hook for them.
    github_validate_docker_store_budget || return 1
    if [ "$EPHEMERAL" = false ] || [ "${DOCKER_STORE_BUDGET_GIB:-0}" -gt 0 ]; then
      # Docker resolves bind sources on the host. When the engine runs inside a
      # container (the farm controller), its own files are not host paths, so
      # the controller stages the hook on a host-visible path and names it here.
      local cleanup_script="${CRF_JOB_CLEANUP_SCRIPT:-$PROVIDER_DIR/../runner-job-cleanup.sh}" cleanup_destination=/opt/ci-runner-farm/job-completed.sh
      [ -r "$cleanup_script" ] && [ -x "$cleanup_script" ] \
        || { err "DinD job cleanup hook is missing or not executable"; return 1; }
      for cache_spec in $CACHE_MOUNTS; do
        if crf_mount_destinations_overlap "$cleanup_destination" "${cache_spec#*:}"; then
          err "cache mount overlaps the job cleanup hook"; return 1
        fi
      done
      local image_hook
      image_hook="$(docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$image")" \
        || { err "could not inspect the image job completion hook"; return 1; }
      image_hook="$(printf '%s\n' "$image_hook" | sed -n '/^ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/p')"
      if [ -n "$image_hook" ]; then
        image_hook="${image_hook#ACTIONS_RUNNER_HOOK_JOB_COMPLETED=}"
        case "$image_hook" in
          *$'\n'*|"$cleanup_destination") err "invalid or recursive image job completion hook"; return 1 ;;
          /*.sh|/*.ps1) ;;
          '') ;;
          *) err "image job completion hook must be an absolute .sh or .ps1 path"; return 1 ;;
        esac
      fi
      ARGS+=( -e "CRF_IMAGE_JOB_COMPLETED_HOOK=$image_hook" )
      github_validate_docker_cache_policy || return 1
      ARGS+=( -v "$cleanup_script:$cleanup_destination:ro"
        -e "ACTIONS_RUNNER_HOOK_JOB_COMPLETED=$cleanup_destination" -e CRF_JOB_CLEANUP_DIND=1
        -e "CRF_DOCKER_CACHE_MIN_FREE_PERCENT=${DOCKER_CACHE_MIN_FREE_PERCENT:-15}" )
      # The hook's image prune and workspace cleanup honor the threshold
      # without a builder allowlist, so 0 must reach it to disable them.
      if [ -n "${DOCKER_CACHE_BUILDERS:-}" ]; then
        ARGS+=( -e "CRF_DOCKER_CACHE_BUILDERS=$DOCKER_CACHE_BUILDERS" )
      fi
      # Workspace and pressure pruning are persistent-runner policy; an
      # ephemeral slot starts from a fresh workspace.
      if [ "$EPHEMERAL" = false ] && [ "${DOCKER_JOB_PRUNE:-false}" = true ]; then
        ARGS+=( -e CRF_JOB_PRUNE=1 )
      else
        ARGS+=( -e CRF_JOB_PRUNE=0 )
      fi
      if [ "${DOCKER_STORE_BUDGET_GIB:-0}" -gt 0 ]; then
        # The hook runs as the runner user; only its record folder is runner-owned.
        local budget_dir="$CACHE_ROOT/dind-logs/$name/store-budget"
        [ ! -L "$budget_dir" ] || { err "Docker store budget folder is a symlink"; return 1; }
        mkdir -p -- "$budget_dir" || return 1
        if [ "$RUN_AS_ROOT" != true ]; then chown -h "$RUNNER_UID:$RUNNER_GID" -- "$budget_dir" || return 1; fi
        ARGS+=( -e "CRF_DOCKER_STORE_BUDGET_BYTES=$(( DOCKER_STORE_BUDGET_GIB * 1024 * 1024 * 1024 ))" )
      fi
    fi
  elif [ "$SHARE_DOCKER_SOCK" = "true" ]; then
    ARGS+=( -v /var/run/docker.sock:/var/run/docker.sock )
  fi
  if [ -n "$WORK_TMPFS_SIZE" ]; then
    ARGS+=( --tmpfs "/_work:rw,exec,size=${WORK_TMPFS_SIZE}" )
  elif [ "$EPHEMERAL" = true ]; then
    local workdir
    workdir="$(github_fresh_work_dir "$name")" || return 1
    crf_timing_mark workspace
    if [ "${PODMAN_POOL_STORAGE:-false}" = true ]; then
      # The fresh slot, not /_work, owns both stores. Workflow checkout cleanup
      # cannot erase engine state while a nested container is still using it.
      local directory
      chmod 0700 -- "$workdir" || return 1
      mkdir -m 0755 -- "$workdir/workspace" || return 1
      mkdir -m 0700 -- "$workdir/podman-root" "$workdir/podman-runner" || return 1
      for directory in workspace podman-root podman-runner; do
        [ ! -L "$workdir/$directory" ] && [ "$(realpath -e -- "$workdir/$directory")" = "$workdir/$directory" ] || return 1
      done
      chown 0:0 "$workdir/podman-root" || return 1
      chown "$RUNNER_UID:$RUNNER_GID" "$workdir/podman-runner" "$workdir/workspace" || return 1
      ARGS+=( -v "$workdir/podman-root:/var/lib/containers/storage"
        -v "$workdir/podman-runner:/home/runner/.local/share/containers/storage" )
      workdir="$workdir/workspace"
    fi
    ARGS+=( -v "$workdir:/_work" )
  else
    mkdir -p "$CACHE_ROOT/work/$name"
    ARGS+=( -v "$CACHE_ROOT/work/$name:/_work" )
  fi
  local scope_target="" repo reg envdir envf
  if [ "$GH_SCOPE" = "org" ]; then
    ARGS+=( -e RUNNER_SCOPE="org" -e ORG_NAME="$GH_OWNER" )
    [ -n "$RUNNER_GROUP" ] && ARGS+=( -e RUNNER_GROUP="$RUNNER_GROUP" )
    scope_target="org:$GH_OWNER"
  else
    repo="$(github_repo_for_index "$idx")"
    ARGS+=( -e RUNNER_SCOPE="repo" -e REPO_URL="https://github.com/${repo}" )
    scope_target="repo:$repo"
  fi
  if [ -n "$ACCESS_TOKEN" ] && [ "${NO_REGISTER:-0}" != "1" ]; then
    crf_timing_mark args_mounts
    reg="$(github_registration_token "$scope_target")"
    crf_timing_mark token
    [ -z "$reg" ] && { err "could not mint a runner registration token for ${scope_target#*:} (check the PAT's scope/permissions)"; return 1; }
    # The image only accepts this token as RUNNER_TOKEN in its environment, so it
    # still lands in Config.Env — but a restricted --env-file keeps it out of
    # docker's argv, where /proc/<pid>/cmdline exposes it to every local user for
    # the lifetime of the run. The engine retires ARGS_TMPDIR once the run this
    # argv was built for has been dispatched.
    envdir="$(mktemp -d "$RUNDIR/github-runner-token.XXXXXX" 2>/dev/null)" \
      || { err "could not create a protected registration-token file for $name"; return 1; }
    envf="$envdir/runner.env"
    chmod 700 "$envdir" 2>/dev/null \
      || { rm -rf "$envdir"; err "could not protect the registration-token directory for $name"; return 1; }
    ( umask 077; printf 'RUNNER_TOKEN=%s\n' "$reg" > "$envf" ) \
      || { rm -rf "$envdir"; err "could not write the registration-token file for $name"; return 1; }
    chmod 600 "$envf" 2>/dev/null \
      || { rm -rf "$envdir"; err "could not protect the registration-token file for $name"; return 1; }
    ARGS+=( --env-file "$envf" )
    ARGS_TMPDIR="$envdir"
  fi
  ARGS+=( "$image" )
}

# Timed (phase-timing.sh): one "op=start" line per start.
github_start_one() {
  local _tm_start _tm_last _tm_parts rc
  crf_timing_begin
  github_start_one_steps "$@"
  rc=$?
  crf_timing_end start "$2" "$rc"
  return "$rc"
}

github_start_one_steps() {
  local idx="$1" name="$2" rc image
  crf_storage_start_admit "$name" || return 1
  crf_timing_mark admit
  image="$(effective_image)" || return 1
  # Prepare cold private images before minting runner credentials.
  if [ "$IMAGE_SOURCE" = remote ] && [ -n "$IMAGE" ] \
     && ! docker image inspect "$image" >/dev/null 2>&1; then
    github_prepare_remote_image "$image" >/dev/null \
      || { err "runner $name not started (remote image preparation failed)"; return 1; }
  fi
  crf_timing_mark image
  github_build_args "$idx" "$name" || { err "runner $name not started (see the error above)"; return 1; }
  crf_timing_mark args_rest
  log "starting $name (pool=${CRF_POOL_ID:-default} cpus=$RUNNER_CPUS mem=$RUNNER_MEMORY scope=$GH_SCOPE image=$(effective_image))"
  layer_integrity_precreate "$name"
  crf_timing_mark layer_scan
  run_owned_github_container "$idx" >/dev/null
  rc=$?
  crf_timing_mark run
  clear_args_tmpdir
  return "$rc"
}

github_listener_idle() {
  local id="$1"
  timeout 10 docker top "$id" -eo pid,comm | awk '
      NR==1 { if ($1 != "PID" || $2 != "COMMAND") bad=1; next }
      NF < 2 || $1 !~ /^[0-9]+$/ { bad=1; next }
      $2 == "Runner.Listener" { listeners++ }
      $2 == "Runner.Worker" { workers++ }
      END { exit(bad || listeners != 1 || workers != 0) }
    '
}

github_remove_runner() {
  local c="$1" purge="${2:-true}" failed=0
  local rname base="" id="${CRF_REMOVE_ID:-$c}" registration withdrawn=false
  local marker="$RUNDIR/github-withdraw.$id"
  if [ "$GH_SCOPE" = repo ]; then
    base="$(github_drain_runner_base "$id")" || base=""
  fi
  if [ "${withdraw_repo:-false}" != false ]; then
    # Bind routing changes to the immutable owner. Never guess a legacy name
    # after a failed inspect, or stop a listener still eligible for new jobs.
    [ -n "$base" ] && [ "$base" != "/repos/${github_target_repo:-}" ] || return 1
    rname="$(timeout 10 docker inspect -f "{{ index .Config.Labels \"$GITHUB_RUNNER_NAME_LABEL\" }}" "$id")" || return 1
    github_registration_of_slot "$c" "$rname" || return 1
    registration="$(github_drain_registration "$base" "$rname")" || return 1
    if [ "$registration" = absent ]; then
      grep -Fxq "$base|$rname" "$marker" 2>/dev/null || return 1
    elif [ "$withdraw_repo" = recover ]; then
      # The original registration still exists. Re-evaluate current demand
      # before trying another withdrawal.
      rm -f "$marker"
      return 1
    else
      # 75 means no mutation occurred and scale-down may try another slot.
      [[ "$registration" =~ ^[0-9]+[[:space:]]idle$ ]] && github_listener_idle "$id" || return 75
      if [ -n "${github_target_repo:-}" ]; then [ "$SECONDS" -lt "$demand_deadline" ] || return 1; fi
      # Record intent before DELETE. If its response or the confirming GET
      # is lost, the reaper retries only after confirming absence and no work.
      printf '%s|%s\n' "$base" "$rname" > "$marker" || return 1
      if ! GH_API_NO_CACHE=1 gh_api DELETE "$base/actions/runners/${registration%% *}" >/dev/null; then
        local current
        current="$(github_drain_registration "$base" "$rname")" || return 1
        [ "${current%% *}" = "${registration%% *}" ] || return 1
        rm -f "$marker"
        return 75
      fi
      [ "$(github_drain_registration "$base" "$rname")" = absent ] || return 1
    fi
    local state
    state="$(github_container_state "$id")" || return 1
    case "$state" in
      'dead|false|false|false|0')
        # A previous removal failed after withdrawal. There is nothing to stop.
        [ "$withdraw_repo" = recover ] || return 1
        provider_remove_container "$c" || return 1 ;;
      'exited|false|false|false|0') provider_remove_container "$c" || return 1 ;;
      *)
        [[ "$state" =~ ^running\|true\|false\|false\|[1-9][0-9]*$ ]] && github_listener_idle "$id" || return 1
        provider_stop_remove_container "$c" || return 1 ;;
    esac
    withdrawn=true
  else
    rname="$(github_runner_registration_name "$c")"
    provider_stop_remove_container "$c" || return 1
  fi
  rm -f "$marker"
  crf_timing_mark rm
  if [ "$withdrawn" = false ]; then
    github_deregister_runner_api "$c" "$rname" "$base" || failed=1
  fi
  crf_timing_mark deregister
  if [ "$purge" = true ]; then
    github_purge_runner_storage "$c" || failed=1
  fi
  return "$failed"
}

github_purge_runner_storage() {
  local c="$1" drain_root="${2:-}" root directory failed=0
  root="$(crf_safe_cache_root)" || { err "refusing GitHub runner cleanup under unsafe CACHE_ROOT '$CACHE_ROOT'"; return 1; }
  case "$c" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  directory="$root/work/$c"
  # Large slot trees are moved aside and deleted in the background, so a
  # removal does not hold fleet.lock for minutes. A tree that cannot be
  # moved safely is deleted in place, as before.
  # Retire pooled stores even if the setting was disabled after allocation.
  # Legacy workspaces keep their preexisting lifetime.
  if [ -e "$directory/podman-root" ] || [ -L "$directory/podman-root" ] \
    || [ -e "$directory/podman-runner" ] || [ -L "$directory/podman-runner" ]; then
    [ ! -L "$directory" ] && [ "$(realpath -e -- "$directory")" = "$directory" ] || return 1
    github_pooled_slot_unreferenced "$directory" "$drain_root" || return 1
    if [ "${CRF_PURGE_INPLACE:-0}" != 1 ] && crf_stage_aside "$directory" "$root/work/.trash" "$c"; then
      github_work_trash_sweep_async
    else
      rm -rf --one-file-system -- "$directory" || return 1
    fi
  fi
  # CRF_PURGE_INPLACE=1 asks for the space now (pressure cleanup).
  if [ "${CRF_PURGE_INPLACE:-0}" != 1 ] && crf_stage_aside "$root/docker/$c" "$root/docker-evicted" "$c"; then
    [ ! -d "$root/docker-evicted" ] || layer_integrity_reap_evicted "$root/docker-evicted"
  else
    rm -rf "$root/docker/$c" 2>/dev/null || failed=1
  fi
  return "$failed"
}

github_queued_refresh() {
  [ -z "$ACCESS_TOKEN" ] && [ "$GITHUB_APP_MODE" != true ] && [ -f "$TOKEN_FILE" ] && ACCESS_TOKEN="$(cat "$TOKEN_FILE" 2>/dev/null)"
  [ -n "$ACCESS_TOKEN" ] || { echo "github $(date +%s) -1" > "$RUNDIR/queued.cache"; return 0; }
  # Keep the last count (its age is visible) rather than spend the reserve.
  gh_rate_allows_background || return 0
  local total=0 got=0 r n body tmpd i=0
  tmpd="$(mktemp -d 2>/dev/null)"
  [ -n "$tmpd" ] || { echo "github $(date +%s) -1" > "$RUNDIR/queued.cache"; return 0; }
  GH_API_BACKGROUND=1 github_fetch_all "/actions/runs?status=queued&per_page=1" "$tmpd" \
    || { rm -rf "$tmpd"; return 0; }
  for r in $GH_REPOS; do
    [ -n "$r" ] || continue
    i=$((i+1)); body="$(cat "$tmpd/$i" 2>/dev/null)"
    case "$body" in *'"total_count"'*) got=1 ;; esac
    n="$(grep -m1 -oE '"total_count":[[:space:]]*[0-9]+' <<< "$body" | grep -oE '[0-9]+' | head -1)"
    total=$(( total + ${n:-0} ))
  done
  rm -rf "$tmpd"
  [ "$got" = "1" ] || total=-1
  echo "github $(date +%s) $total" > "$RUNDIR/queued.cache"
}

github_stats_refresh() {
  [ -z "$ACCESS_TOKEN" ] && [ "$GITHUB_APP_MODE" != true ] && [ -f "$TOKEN_FILE" ] && ACCESS_TOKEN="$(cat "$TOKEN_FILE" 2>/dev/null)"
  [ -n "$ACCESS_TOKEN" ] || { echo "github $(date +%s) 0 0 0 0 -1" > "$RUNDIR/stats.cache"; return 0; }
  gh_rate_allows_background || return 0
  local ok=0 fail=0 cancel=0 other=0 total got=0 r body c tmpd i=0
  tmpd="$(mktemp -d 2>/dev/null)"
  [ -n "$tmpd" ] || { echo "github $(date +%s) 0 0 0 0 -1" > "$RUNDIR/stats.cache"; return 0; }
  GH_API_BACKGROUND=1 github_fetch_all "/actions/runs?per_page=50" "$tmpd" \
    || { rm -rf "$tmpd"; return 0; }
  for r in $GH_REPOS; do
    [ -n "$r" ] || continue
    i=$((i+1)); body="$(cat "$tmpd/$i" 2>/dev/null)"
    case "$body" in *'"workflow_runs"'*) got=1 ;; esac
    while IFS= read -r c; do
      case "$c" in
        *'"success"'*) ok=$((ok+1)) ;;
        *'"failure"'*|*'"timed_out"'*|*'"startup_failure"'*) fail=$((fail+1)) ;;
        *'"cancelled"'*) cancel=$((cancel+1)) ;;
        *null*) : ;;
        ?*) other=$((other+1)) ;;
      esac
    done <<< "$(echo "$body" | grep -oE '"conclusion": ?(null|"[a-z_]+")')"
  done
  rm -rf "$tmpd"
  if [ "$got" = "1" ]; then total=$((ok+fail+cancel+other)); else total=-1; fi
  echo "github $(date +%s) $ok $fail $cancel $other $total" > "$RUNDIR/stats.cache"
}

github_usage_stat_target() { printf '%s\n' "$1"; }
github_status_resources() { return 0; }

# Populate cmd_usage_refresh's dynamically scoped provider-neutral output fields.
github_usage_context() {
  local c="$1" jline jenv jref
  jline="$(docker logs --timestamps --tail 60 "$c" 2>&1 | grep 'Running job: ' | tail -1 | tr -d '\r')"
  job="${jline##*Running job: }"
  jstarted="$(echo "$jline" | awk '{print $1}' | grep -oE '^[0-9T:.Z-]+' | head -1)"; jstarted="${jstarted:-_}"
  jenv="$(docker exec "$c" sh -c 'for p in /proc/[0-9]*/environ; do if tr "\0" "\n" < $p 2>/dev/null | grep -q "^GITHUB_REPOSITORY="; then tr "\0" "\n" < $p | grep -E "^GITHUB_(REPOSITORY|RUN_ID|REF_NAME)="; break; fi; done' 2>/dev/null)"
  if [ -n "$jenv" ]; then
    jrepo="$(echo "$jenv" | grep '^GITHUB_REPOSITORY=' | head -1 | cut -d= -f2)"
    jrun="$(echo "$jenv" | grep '^GITHUB_RUN_ID=' | head -1 | cut -d= -f2 | grep -oE '^[0-9]+' | head -1)"; jrun="${jrun:-_}"
    jref="$(echo "$jenv" | grep '^GITHUB_REF_NAME=' | head -1 | cut -d= -f2-)"
    if echo "$jref" | grep -qE '^[0-9]+/merge$'; then jpr="${jref%%/merge*}"; else jbranch="$jref"; fi
    project="$jrepo"; job_id="$jrun"
    [ "$jrun" != _ ] && job_url="https://github.com/$jrepo/actions/runs/$jrun"
    if [ "$jpr" != _ ]; then
      ref="PR #$jpr"; ref_url="https://github.com/$jrepo/pull/$jpr"
    else
      ref="$jbranch"; [ -n "$jbranch" ] && ref_url="https://github.com/$jrepo/tree/$(urlencode "$jbranch")"
    fi
  fi
}

github_cleanup_validation_storage() {
  local name="$1" workspace_bind="${2:-}" root directory suffix
  suffix="${name#"$NAME_PREFIX"-validate-}"
  [ "$suffix" != "$name" ] && printf '%s' "$suffix" | grep -qE '^[0-9a-f]{12}$' || return 1
  case "$name" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  directory="$CACHE_ROOT/work/$name"
  # Old validators did not allocate pooled stores. Keep their cleanup unchanged.
  [ -e "$directory/podman-root" ] || [ -L "$directory/podman-root" ] \
    || [ -e "$directory/podman-runner" ] || [ -L "$directory/podman-runner" ] || return 0
  root="$(crf_safe_cache_root)" || return 1
  directory="$root/work/$name"
  [ "$workspace_bind" = "$directory/workspace" ] || { err "Validation workspace bind is unknown; preserving pooled storage"; return 1; }
  [ ! -L "$directory" ] && [ "$(realpath -e -- "$directory")" = "$directory" ] || return 1
  github_pooled_slot_unreferenced "$directory" || return 1
  rm -rf --one-file-system -- "$directory"
}

# The existing owned validation container proves real engine placement. No
# registration, network pull, or host-wide engine cleanup is involved.
github_validate_pooled_podman() {
  local id="$1" user home expected probe_user rc
  if docker exec "$id" sh -ec '
    [ "$(id -u runner)" = 1001 ]
    [ "$(id -g runner)" = 121 ]
    [ "$(getent passwd runner | cut -d: -f6)" = /home/runner ]
  '; then :; else
    rc=$?
    printf 'pooled-podman result user=image step=identity exit=%s store=unobserved\n' "$rc"
    return 1
  fi
  # Docker creates the missing parents of nested cache mounts (for example
  # ~/.config) as root, and rootless Podman refuses a home it does not own.
  # A real runner image re-owns these parents in its start hook, which this
  # inert container skips. Apply the same non-recursive step. A mount point is
  # host data, never re-owned here; -h never follows a symlink.
  if docker exec --user 0:0 "$id" sh -ec '
    mkdir -p /home/runner/.config /home/runner/.cache /home/runner/.local/share
    for directory in /home/runner /home/runner/.config /home/runner/.cache /home/runner/.local /home/runner/.local/share; do
      mountpoint -q "$directory" || chown -h 1001:121 "$directory"
    done
  '; then :; else
    rc=$?
    printf 'pooled-podman result user=image step=home exit=%s store=unobserved\n' "$rc"
    return 1
  fi
  for user in 0:0 1001:121; do
    home=/root; expected=/var/lib/containers/storage; probe_user=root
    [ "$user" = 0:0 ] || { home=/home/runner; expected=/home/runner/.local/share/containers/storage; probe_user=runner; }
    if docker exec --user "$user" --env "HOME=$home" "$id" sh -ec '
      context= runtime= step=setup store=unobserved
      case "$1" in
        /var/lib/containers/storage) probe_user=root ;;
        /home/runner/.local/share/containers/storage) probe_user=runner ;;
        *) exit 1 ;;
      esac
      cleanup() {
        result=$?
        printf "pooled-podman result user=%s step=%s exit=%s store=%s\n" "$probe_user" "$step" "$result" "$store"
        [ -z "$context" ] || rm -rf -- "$context"
        [ -z "$runtime" ] || rm -rf -- "$runtime"
      }
      trap cleanup EXIT
      step=context; context="$(mktemp -d)"
      step=runtime; runtime="$(mktemp -d)"
      export XDG_RUNTIME_DIR="$runtime"
      step=info; actual="$(timeout 20 podman info --format "{{.Store.GraphRoot}}")"
      case "$actual" in
        /var/lib/containers/storage) store=root_store ;;
        /home/runner/.local/share/containers/storage) store=runner_store ;;
        /_work|/_work/*) store=workspace ;;
        *) store=other ;;
      esac
      step=graphroot_check; [ "$actual" = "$1" ]
      printf "pooled-podman graphroot=%s uid=%s\n" "$actual" "$(id -u)"
      step=df; df -Pk -- "$actual"
      step=recipe
      printf "FROM scratch\nCOPY payload /payload\n" > "$context/Containerfile"
      printf "native-storage-probe\n" > "$context/payload"
      # chroot supports only the outer network namespace. This fixed scratch/COPY
      # recipe has no RUN; never pull an image or use a remote context.
      step=build
      timeout 30 podman build --isolation=chroot --network=host --pull=never --tag localhost/farm-storage-probe "$context"
      step=inspect; timeout 10 podman image inspect localhost/farm-storage-probe --format "{{.Id}}"
      step=complete
    ' sh "$expected"; then :; else
      rc=$?
      printf 'pooled-podman result user=%s step=exec exit=%s store=unobserved\n' "$probe_user" "$rc"
      return 1
    fi
  done
}

github_validate() {
  runner_starts_allowed || return 1
  crf_storage_start_admit || return 1
  check_cache_root || return 1
  ensure_dirs || return 1
  registry_login || return 1
  local suffix name snapshot validation_id="" validation_work_bind="" root share_access_ok=1 share_user='0:0' share_spec share_rest share_dest share_mode
  local -a share_specs=()
  suffix="$(od -An -N6 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
  printf '%s' "$suffix" | grep -qE '^[0-9a-f]{12}$' \
    || { err "validate: could not create a random validation-container name"; return 1; }
  name="${NAME_PREFIX}-validate-${suffix}"
  # Dynamic scope lets github_build_args stamp a validation-specific ownership
  # role without changing the ordinary runner contract.
  local NO_REGISTER=1 CRF_CONTAINER_ROLE=validate
  github_build_args 99 "$name" || return 1
  local validation_sleep=30
  [ "${PODMAN_POOL_STORAGE:-false}" != true ] || validation_sleep=180
  local injected=() a eimg; eimg="$(effective_image)" || return 1
  for a in "${ARGS[@]}"; do
    [ "$a" = "$eimg" ] && injected+=( --entrypoint /bin/sh "$eimg" -c "sleep $validation_sleep" ) || injected+=( "$a" )
  done
  log "validate: launching inert container to verify mounts/limits..."
  local errf; errf="$(mktemp "$RUNDIR/crf-validate.XXXXXX" 2>/dev/null)" \
    || { err "validate: could not create a temp file for docker run output"; return 1; }
  if ! docker run "${injected[@]}" >/dev/null 2>"$errf"; then
    # docker run can leave a Created container on some failures. Remove it only
    # when the complete labels resolve to an immutable ID owned by this attempt.
    snapshot="$(owned_container_snapshot "$name" 99 github-validate 2>/dev/null || true)"
    validation_id="${snapshot%%|*}"
    [ -z "$validation_id" ] || docker rm -f "$validation_id" >/dev/null 2>&1 || true
    err "docker run failed:"; cat "$errf" >&2; rm -f "$errf"; return 1
  fi
  rm -f "$errf"
  snapshot="$(owned_container_snapshot "$name" 99 github-validate)" \
    || { err "validate: created container failed its ownership check; leaving it untouched"; return 1; }
  validation_id="${snapshot%%|*}"
  if [ "${PODMAN_POOL_STORAGE:-false}" = true ]; then
    validation_work_bind="$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/_work"}}{{println .Source}}{{end}}{{end}}' "$validation_id")" || share_access_ok=0
  fi
  echo "--- resource limits ---"
  docker inspect -f 'cpus={{.HostConfig.NanoCpus}} mem={{.HostConfig.Memory}} pids={{.HostConfig.PidsLimit}}' "$validation_id"
  echo "--- mounts ---"
  docker inspect -f '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{println}}{{end}}' "$validation_id"
  if [ -n "$USER_SHARE_MOUNTS" ]; then
    read -r -a share_specs <<< "$USER_SHARE_MOUNTS"
    [ "$RUN_AS_ROOT" = true ] || share_user="$RUNNER_UID:$RUNNER_GID"
    for share_spec in "${share_specs[@]}"; do
      share_rest="${share_spec#*:}"; share_dest="${share_rest%:*}"; share_mode="${share_rest##*:}"
      if ! docker exec --user "$share_user" "$validation_id" sh -c \
        'if [ "$2" = rw ]; then probe="$1/.ci-runner-farm-write-test-$$"; umask 077; : > "$probe" && rm -f "$probe"; else [ -r "$1" ] && [ -x "$1" ]; fi' \
        sh "$share_dest" "$share_mode"; then
        share_access_ok=0
        break
      fi
    done
  fi
  if [ "${PODMAN_POOL_STORAGE:-false}" = true ]; then
    if ! github_validate_pooled_podman "$validation_id"; then share_access_ok=0; fi
  fi
  echo "--- tmpfs ---"
  docker inspect -f '{{json .HostConfig.Tmpfs}}' "$validation_id"
  echo "--- docker.sock reachable inside container ---"
  docker exec "$validation_id" sh -c '[ -S /var/run/docker.sock ] && echo "yes: docker.sock present" || echo "no socket"' 2>/dev/null
  docker rm -f "$validation_id" >/dev/null 2>&1 \
    || { err "validate: could not remove owned validation container $name"; return 1; }
  root="$(crf_safe_cache_root)" || { err "validate: refusing cleanup under unsafe CACHE_ROOT"; return 1; }
  rm -rf "$root/docker/$name" 2>/dev/null || true
  github_cleanup_validation_storage "$name" "$validation_work_bind" || return 1
  if [ "$share_access_ok" -ne 1 ]; then
    err "validate: user-share or pooled Podman runtime verification failed"
    return 1
  fi
  log "validate: OK (container removed). Provisioning mechanics verified on this host."
}
