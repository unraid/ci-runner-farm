#!/usr/bin/env bash
# CPU pinning placement and runner argv contract. Fake sysfs trees describe the
# host topology and a stub Docker inventory supplies the cpusets of other managed
# containers, so placement order, overcommit sharing, mixed sizes, the explicit
# unpinned fallback, and the upgrade-safe fingerprint run without a real host.
# shellcheck disable=SC2034,SC2329  # engine globals and stubs are read by sourced functions
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export CRF_CFGDIR="$tmp/config"
export CRF_RUNDIR="$tmp/run"
export CRF_SOURCE_ONLY=1
mkdir -p "$CRF_CFGDIR" "$CRF_RUNDIR"
# shellcheck source=/dev/null
source src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-farm.sh

fail() { printf 'CPU PINNING FAIL: %s\n' "$*" >&2; exit 1; }

# ---- fake sysfs ------------------------------------------------------------
# add_cpu ROOT CPU SIBLINGS L3_LIST: one CPU with SMT siblings, an L1 cache
# that must be ignored, and an optional L3 cache.
add_cpu() {
  local dir="$1/devices/system/cpu/cpu$2"
  mkdir -p "$dir/topology" "$dir/cache/index0"
  printf '%s\n' "$3" > "$dir/topology/thread_siblings_list"
  printf '0\n' > "$dir/topology/physical_package_id"
  printf '1\n' > "$dir/cache/index0/level"
  printf '%s\n' "$3" > "$dir/cache/index0/shared_cpu_list"
  if [ -n "$4" ]; then
    mkdir -p "$dir/cache/index3"
    printf '3\n' > "$dir/cache/index3/level"
    printf '%s\n' "$4" > "$dir/cache/index3/shared_cpu_list"
  fi
}

# 16 cores / 32 threads: CPU N and N+16 are SMT siblings; two L3 domains.
smt_host="$tmp/sys-smt"
mkdir -p "$smt_host/devices/system/cpu"
printf '0-31\n' > "$smt_host/devices/system/cpu/online"
for cpu in $(seq 0 31); do
  core=$((cpu % 16))
  if [ "$core" -lt 8 ]; then l3='0-7,16-23'; else l3='8-15,24-31'; fi
  add_cpu "$smt_host" "$cpu" "$core,$((core + 16))" "$l3"
done

# 8 CPUs, no SMT, one L3 domain.
flat_host="$tmp/sys-flat"
mkdir -p "$flat_host/devices/system/cpu"
printf '0-7\n' > "$flat_host/devices/system/cpu/online"
for cpu in $(seq 0 7); do add_cpu "$flat_host" "$cpu" "$cpu" '0-7'; done

# Older kernel shape: no sibling lists and no L3, two packages. Core and
# package IDs identify threads; packages stand in for cache domains.
package_host="$tmp/sys-package"
mkdir -p "$package_host/devices/system/cpu"
printf '0-3\n' > "$package_host/devices/system/cpu/online"
for cpu in 0 1 2 3; do
  mkdir -p "$package_host/devices/system/cpu/cpu$cpu/topology"
  printf '%s\n' "$((cpu % 2))" > "$package_host/devices/system/cpu/cpu$cpu/topology/core_id"
  printf '%s\n' "$((cpu / 2))" > "$package_host/devices/system/cpu/cpu$cpu/topology/physical_package_id"
done

# ---- stub Docker inventory -------------------------------------------------
# One "name status cpuset" line per container ("-" = no cpuset). The stub
# honors the label and status filters, so placement must ask for live managed
# containers only.
CONTAINERS="$tmp/containers"
DOCKER_LOG="$tmp/docker.log"
DOCKER_PS_FAIL=0
: > "$CONTAINERS"; : > "$DOCKER_LOG"
# A container's ID is the SHA-256 of its name, so tests can address its cgroup.
id_of() { printf '%s' "$1" | sha256sum | cut -c1-64; }
docker() {
  printf '%s\n' "$*" >> "$DOCKER_LOG"
  case "$1" in
    ps)
      [ "$DOCKER_PS_FAIL" = 0 ] || return 1
      local arg previous="" label="" statuses=" " ids=false full=false name
      for arg in "$@"; do
        if [ "$previous" = --filter ]; then
          case "$arg" in label=*) label="${arg#label=}" ;; status=*) statuses+="${arg#status=} " ;; esac
        fi
        [ "$arg" != -q ] || ids=true
        [ "$arg" != --no-trunc ] || full=true
        previous="$arg"
      done
      [ "$label" = "$MANAGED_LABEL" ] || return 0
      awk -v statuses="$statuses" 'statuses == " " || index(statuses, " " $2 " ") { print $1 }' "$CONTAINERS" \
        | while IFS= read -r name; do
            if [ "$ids" = false ]; then printf '%s\n' "$name"
            elif [ "$full" = true ]; then id_of "$name"
            else id_of "$name" | cut -c1-12
            fi
          done
      ;;
    inspect)
      [ "$2" = --format ] && [ "$3" = '{{.Id}} {{.HostConfig.CpusetCpus}}' ] || return 1
      local cpuset
      cpuset="$(awk -v name="$4" '$1 == name { print ($3 == "-" ? "" : $3); found = 1 } END { exit !found }' "$CONTAINERS")" \
        || return 1
      printf '%s %s\n' "$(id_of "$4")" "$cpuset"
      ;;
    run) printf '%s\n' "${@:2}" > "$tmp/run.argv" ;;
    create)
      printf '%s\n' "${@:2}" > "$tmp/create.argv"
      printf '%064d\n' 0
      ;;
    *) return 1 ;;
  esac
}

# place N NAME: choose a cpuset and record NAME as a running holder of it.
place() {
  local cpuset
  cpuset="$(crf_cpu_pinning_cpuset "$1" "$2" 2>>"$tmp/warnings")" || return 1
  printf '%s running %s\n' "$2" "${cpuset:--}" >> "$CONTAINERS"
  printf '%s\n' "$cpuset"
}
expect_place() {
  local got
  got="$(place "$1" "$2")" || fail "$2 (N=$1) was not placed"
  [ "$got" = "$3" ] || fail "$2 (N=$1) placed on '$got', expected '$3'"
}
reset_host() {
  export CRF_SYSFS_ROOT="$1"; : > "$CONTAINERS"; : > "$tmp/warnings"
  rm -rf "$CRF_RUNDIR"/cpu-usage.sample* "$tmp/cgroup"
}
export CRF_CGROUP_ROOT="$tmp/cgroup"

# ---- fake clock ------------------------------------------------------------------
# Usage samples are stamped and aged by crf_cpu_usage_clock_ms. The clock stands
# still unless a test advances it, so every sample age and rate is exact however
# slowly the suite runs. On the wall clock, a slow run lets the sample that one
# placement leaves behind pass the minimum window before a later placement, and
# the fake counters, which do not move on their own, then measure every runner
# as idle.
NOW_MS=1700000000000
crf_cpu_usage_clock_ms() { printf '%s\n' "$NOW_MS"; }

# ---- fake cgroup usage -----------------------------------------------------------
# set_rates WINDOW NAME=MILLICORES...: record a usage sample WINDOW seconds old
# with every named container at zero, then advance each cgroup's usage_usec so
# the container used MILLICORES over the window. Containers not named have no
# cgroup and therefore no rate.
cpu_stat() { # NAME USEC [driver]
  local id dir
  id="$(id_of "$1")"; dir="$tmp/cgroup/docker/$id"
  [ "${3:-cgroupfs}" = cgroupfs ] || dir="$tmp/cgroup/system.slice/docker-$id.scope"
  mkdir -p "$dir"
  printf 'usage_usec %s\nuser_usec 0\nsystem_usec 0\n' "$2" > "$dir/cpu.stat"
}
set_rates() {
  local window="$1" pair name
  shift
  rm -rf "$CRF_RUNDIR"/cpu-usage.sample* "$tmp/cgroup"
  {
    printf '%s\n' "$(( NOW_MS - window * 1000 ))"
    for pair in "$@"; do printf '%s 0\n' "$(id_of "${pair%%=*}")"; done
  } > "$CRF_RUNDIR/cpu-usage.sample"
  for pair in "$@"; do cpu_stat "${pair%%=*}" "$(( ${pair#*=} * window * 1000 ))"; done
}
# advance_clock MS NAME=MILLICORES...: move the clock forward MS milliseconds and
# advance each named (cgroupfs) container's usage as if it kept using MILLICORES.
advance_clock() {
  local ms="$1" pair usage
  shift
  NOW_MS=$((NOW_MS + ms))
  for pair in "$@"; do
    usage="$(awk '$1 == "usage_usec" { print $2 }' "$tmp/cgroup/docker/$(id_of "${pair%%=*}")/cpu.stat")"
    cpu_stat "${pair%%=*}" "$(( usage + ${pair#*=} * ms ))"
  done
}

# ---- list helpers ------------------------------------------------------------
[ "$(crf_cpu_list_expand '0-3,8,10-11')" = '0 1 2 3 8 10 11' ] || fail "CPU list expansion changed"
[ "$(crf_cpu_list_compress '21 4 20 5 9')" = '4-5,9,20-21' ] || fail "CPU list compression changed"
for bad in '' '3-1' '1,,2' 'a' '0-3 ' '8192'; do
  if crf_cpu_list_expand "$bad" >/dev/null 2>&1; then fail "malformed CPU list '$bad' was accepted"; fi
done

# ---- 16C/32T, two L3 domains -------------------------------------------------
reset_host "$smt_host"
[ "$(crf_cpu_topology | sed -n '1p;17p')" = $'0 l3:0 0\n16 l3:0 0' ] || fail "SMT topology parse changed"
# The first four runners get distinct physical cores, alternating L3 domains.
expect_place 4 ci-runner-build-1 0-3
# A recreated runner never counts its own previous cpuset as load.
[ "$(crf_cpu_pinning_cpuset 4 ci-runner-build-1 2>/dev/null)" = 0-3 ] \
  || fail "recreated container counted its own previous cpuset"
expect_place 4 ci-runner-build-2 8-11
expect_place 4 ci-runner-build-3 4-7
expect_place 4 ci-runner-build-4 12-15
grep -q 'ps -a --filter label=net.unraid.ci-runner-farm.managed=true' "$DOCKER_LOG" \
  || fail "placement did not scope load to farm-managed containers"
# The next four use the sibling threads, again alternating domains.
expect_place 4 ci-runner-build-5 16-19
expect_place 4 ci-runner-build-6 24-27
expect_place 4 ci-runner-build-7 20-23
expect_place 4 ci-runner-build-8 28-31
# Overcommit shares the least-loaded block; ties go to the earliest preference.
expect_place 4 ci-runner-build-9 0-3
expect_place 4 ci-runner-build-10 8-11
expect_place 4 ci-runner-build-11 4-7
# A pool that grows to twice the block count fills every block exactly twice,
# and the next runner starts a third round on the first preferred block.
expect_place 4 ci-runner-build-12 12-15
expect_place 4 ci-runner-build-13 16-19
expect_place 4 ci-runner-build-14 24-27
expect_place 4 ci-runner-build-15 20-23
expect_place 4 ci-runner-build-16 28-31
[ "$(awk '{ print $3 }' "$CONTAINERS" | sort | uniq -c | awk '{ print $1 }' | sort -u)" = 2 ] \
  || fail "a grown pool did not share every cpuset block evenly"
expect_place 4 ci-runner-build-17 0-3
# An exited growth runner frees its block for the next runner placed.
awk '$1 == "ci-runner-build-14" { $2 = "exited" } { print }' "$CONTAINERS" > "$CONTAINERS.new"
mv "$CONTAINERS.new" "$CONTAINERS"
[ "$(crf_cpu_pinning_cpuset 4 ci-runner-build-18 2>/dev/null)" = 24-27 ] \
  || fail "an exited growth runner still held its cpuset block"
[ ! -s "$tmp/warnings" ] || fail "successful placement emitted warnings: $(cat "$tmp/warnings")"

# Stopped containers and unpinned containers hold no CPUs.
reset_host "$smt_host"
printf '%s\n' 'old-exited exited 0-3' 'unpinned running -' 'queued created 8-11' 'frozen paused 4-7' >> "$CONTAINERS"
expect_place 4 ci-runner-build-1 0-3
expect_place 4 ci-runner-build-2 12-15

# Mixed 2- and 4-CPU runners share one load map.
reset_host "$smt_host"
expect_place 4 ci-runner-build-1 0-3
expect_place 2 ci-runner-build-small-1 8-9
expect_place 4 ci-runner-build-2 4-7
expect_place 2 ci-runner-build-small-2 10-11
expect_place 4 ci-runner-build-3 12-15
expect_place 2 ci-runner-build-small-3 16-17

# ---- load-aware placement --------------------------------------------------------
# Eight runners, one per block, in preference order:
#   b1 0-3, b2 8-11, b3 4-7, b4 12-15, b5 16-19, b6 24-27, b7 20-23, b8 28-31.
# Blocks X and X+16 share physical cores (SMT siblings).
eight_runners() {
  reset_host "$smt_host"
  local i
  for i in 1 2 3 4 5 6 7 8; do place 4 "ci-runner-build-$i" >/dev/null || fail "setup placement $i failed"; done
}
eight_runners
# Without a usage sample every block holds one runner, so the count-based
# order repeats: the earliest preferred block.
expect_place 4 ci-runner-build-9 0-3
eight_runners
# Busy runners on 0-3 and 8-11 (and a sibling-weighted 24-27): the idle block
# that comes first in preference order wins instead of 0-3.
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3000 ci-runner-build-6=2000 \
  ci-runner-build-3=0 ci-runner-build-4=0 ci-runner-build-5=0 ci-runner-build-7=0 ci-runner-build-8=0
expect_place 4 ci-runner-build-9 4-7
# Idle listeners (below an eighth of a core) count as idle, not as load.
eight_runners
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3000 ci-runner-build-3=100 ci-runner-build-4=0 \
  ci-runner-build-5=0 ci-runner-build-6=0 ci-runner-build-7=0 ci-runner-build-8=0
expect_place 4 ci-runner-build-9 4-7
# Sibling CPUs count: 12-15 scores 0.6 + 0.5 x 1.2 = 1.2, its sibling block
# 28-31 scores 1.2 + 0.3 = 1.5, and the idle 20-23 scores 0.5 x 3.5 = 1.75.
# Ignoring siblings would pick the idle 20-23.
eight_runners
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-build-3=3500 ci-runner-build-4=600 \
  ci-runner-build-5=3500 ci-runner-build-6=3500 ci-runner-build-7=0 ci-runner-build-8=1200
expect_place 4 ci-runner-build-9 12-15
# ...but only half: 20-23 scores 0.5 x 2.0 = 1.0, ahead of 28-31 at
# 0.75 + 0.5 = 1.25 and 12-15 at 1.0 + 0.375. Full weight would pick 12-15.
eight_runners
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-build-3=2000 ci-runner-build-4=1000 \
  ci-runner-build-5=3500 ci-runner-build-6=3500 ci-runner-build-7=0 ci-runner-build-8=750
expect_place 4 ci-runner-build-9 20-23
# Equal usage falls back to the fewest overlapping cpusets: 16-19 holds two
# idle runners, 28-31 holds one; every other block is busy.
eight_runners
printf '%s\n' 'ci-runner-build-extra running 16-19' >> "$CONTAINERS"
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-build-3=3500 ci-runner-build-4=3500 \
  ci-runner-build-5=0 ci-runner-build-extra=0 ci-runner-build-6=3500 ci-runner-build-7=3500 ci-runner-build-8=0
expect_place 4 ci-runner-build-9 28-31
# A pinned container without a rate yet (created since the sample) counts as
# fully busy: 4-7 holds only a new runner, while 0-3 holds two measured idle
# runners. Treating the new runner as idle would pick 4-7; counting cpusets
# would pick 8-11.
eight_runners
printf '%s\n' 'ci-runner-build-extra running 0-3' >> "$CONTAINERS"
set_rates 100 ci-runner-build-1=0 ci-runner-build-extra=0 ci-runner-build-2=3500 ci-runner-build-4=3500 \
  ci-runner-build-5=3500 ci-runner-build-6=3500 ci-runner-build-7=3500 ci-runner-build-8=3500
expect_place 4 ci-runner-build-9 0-3
# A burst of starts does not pile onto the idle blocks: each new runner counts
# as busy until it is sampled.
eight_runners
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-build-3=3500 ci-runner-build-4=0 \
  ci-runner-build-5=3500 ci-runner-build-6=3500 ci-runner-build-7=3500 ci-runner-build-8=0
burst=""
for i in 9 10 11 12 13 14; do burst+="$(place 4 "ci-runner-build-$i") " || fail "burst placement $i failed"; done
[ "$burst" = "12-15 28-31 0-3 8-11 4-7 12-15 " ] || fail "a burst of starts was placed as: $burst"
# On a slow host the same burst outlives the minimum window, so later starts
# measure from the sample that an earlier start left behind. Runners that keep
# their usage score the same over that window, and the new runners, which that
# sample predates, still count as busy: the placement does not change.
eight_runners
burst_rates=(ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-build-3=3500 ci-runner-build-4=0
  ci-runner-build-5=3500 ci-runner-build-6=3500 ci-runner-build-7=3500 ci-runner-build-8=0)
set_rates 100 "${burst_rates[@]}"
burst=""
for i in 9 10 11 12 13 14; do
  burst+="$(place 4 "ci-runner-build-$i") " || fail "slow burst placement $i failed"
  advance_clock 3000 "${burst_rates[@]}"
done
[ "$burst" = "12-15 28-31 0-3 8-11 4-7 12-15 " ] || fail "a slow burst of starts was placed as: $burst"
# Rates for unpinned containers, or only for the runner being replaced, do not
# switch to measured scoring: placement stays exactly count-based (4-7). Scoring
# the unmeasured pinned runners as busy would prefer 12-15, whose sibling
# block is free.
reset_host "$smt_host"
printf '%s\n' 'pinned-a running 0-3' 'pinned-b running 8-11' 'pinned-c running 20-23' \
  'unpinned running -' 'ci-runner-build-9 running 12-15' >> "$CONTAINERS"
set_rates 100 unpinned=2000 ci-runner-build-9=3000
expect_place 4 ci-runner-build-9 4-7
# Usage on a 1-CPU runner counts fully against the block that holds its CPU,
# and a 1-CPU runner itself lands on the least-used CPU, outside busy blocks.
eight_runners
printf '%s\n' 'ci-runner-tiny-1 running 4' >> "$CONTAINERS"
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-tiny-1=1000 \
  ci-runner-build-3=0 ci-runner-build-4=0 ci-runner-build-5=0 ci-runner-build-6=0 ci-runner-build-7=0 ci-runner-build-8=0
expect_place 4 ci-runner-build-9 12-15
eight_runners
set_rates 100 ci-runner-build-1=4000 ci-runner-build-2=4000 ci-runner-build-3=4000 \
  ci-runner-build-4=0 ci-runner-build-5=0 ci-runner-build-6=0 ci-runner-build-7=0 ci-runner-build-8=0
expect_place 1 ci-runner-tiny-2 12
# A container's usage is spread over its own cpuset: a 4-CPU runner using 0.8
# cores puts 0.2 on each CPU, less than a 1-CPU runner using 0.5.
reset_host "$flat_host"
printf '%s\n' 'big running 0-3' 'one-4 running 4' 'one-5 running 5' 'one-6 running 6' 'one-7 running 7' >> "$CONTAINERS"
set_rates 100 big=800 one-4=500 one-5=500 one-6=500 one-7=500
expect_place 1 ci-runner-small-1 0
# The cgroup of a systemd-driver container is read too: its idle runner makes
# 4-7 the best block; unread, it would count as busy and 0-3 would win.
eight_runners
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-build-3=0 ci-runner-build-4=3500 \
  ci-runner-build-5=3500 ci-runner-build-6=3500 ci-runner-build-7=3500 ci-runner-build-8=3500
rm -rf "$tmp/cgroup/docker/$(id_of ci-runner-build-3)"
cpu_stat ci-runner-build-3 0 systemd
expect_place 4 ci-runner-build-9 4-7

# The growth gate reads the chosen block's raw usage and whether it was measured.
eight_runners
[ "$(crf_cpu_pinning_choose 4 ci-runner-build-9 2>/dev/null)" = '0-3 0 0' ] \
  || fail "count-based placement did not report an unmeasured block"
eight_runners
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-build-3=3500 ci-runner-build-4=600 \
  ci-runner-build-5=3500 ci-runner-build-6=3500 ci-runner-build-7=0 ci-runner-build-8=1200
read -r block raw measured <<< "$(crf_cpu_pinning_choose 4 ci-runner-build-9 2>/dev/null)"
[ "$block" = 12-15 ] && [ "$measured" = 1 ] && [ "$raw" = 1200 ] \
  || fail "measured placement reported '$block $raw $measured', expected 12-15 at 1200 millicores"

# ---- usage samples -----------------------------------------------------------------
# A sample younger than the minimum window falls back to the previous one, a
# stale one gives no rate, and placement then counts cpusets.
eight_runners
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-build-3=0
mv "$CRF_RUNDIR/cpu-usage.sample" "$CRF_RUNDIR/cpu-usage.sample.prev"
{ printf '%s\n' "$(( NOW_MS - 3000 ))"; } > "$CRF_RUNDIR/cpu-usage.sample"
expect_place 4 ci-runner-build-9 4-7
eight_runners
set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-build-3=0
sed -i.bak "1s/.*/$(( NOW_MS - 301000 ))/" "$CRF_RUNDIR/cpu-usage.sample"
if crf_cpu_usage_rates "$(crf_cpu_usage_now)" >/dev/null 2>&1; then fail "a stale usage sample produced rates"; fi
expect_place 4 ci-runner-build-9 0-3
# Rates: millicores over the window; a counter that went backwards is skipped.
eight_runners
set_rates 100 ci-runner-build-1=2000 ci-runner-build-2=500
cpu_stat ci-runner-build-3 5
printf '%s 10\n' "$(id_of ci-runner-build-3)" >> "$CRF_RUNDIR/cpu-usage.sample"
rates="$(crf_cpu_usage_rates "$(crf_cpu_usage_now)")" || fail "rates were not computed"
rate_of_name() { awk -v id="$(id_of "$1")" '$1 == id { print $2 }' <<< "$rates"; }
r1="$(rate_of_name ci-runner-build-1)"; r2="$(rate_of_name ci-runner-build-2)"
[ "$r1" = 2000 ] && [ "$r2" = 500 ] \
  || fail "usage rates were not millicores over the window: $rates"
[ -z "$(rate_of_name ci-runner-build-3)" ] || fail "a counter that went backwards produced a rate"
# Refresh: a current sample younger than the refresh interval is kept; an
# older one becomes the previous sample.
eight_runners
rm -f "$CRF_RUNDIR"/cpu-usage.sample*  # the setup placements left one behind
cpu_stat ci-runner-build-1 7
crf_cpu_usage_refresh || fail "first usage refresh failed"
[ -f "$CRF_RUNDIR/cpu-usage.sample" ] && [ ! -f "$CRF_RUNDIR/cpu-usage.sample.prev" ] || fail "first refresh did not write one sample"
grep -qx "$(id_of ci-runner-build-1) 7" "$CRF_RUNDIR/cpu-usage.sample" || fail "refresh did not record cgroup usage"
cp "$CRF_RUNDIR/cpu-usage.sample" "$tmp/first.sample"
crf_cpu_usage_refresh || fail "second usage refresh failed"
cmp -s "$CRF_RUNDIR/cpu-usage.sample" "$tmp/first.sample" && [ ! -f "$CRF_RUNDIR/cpu-usage.sample.prev" ] \
  || fail "a fresh sample was replaced before the refresh interval"
sed -i.bak "1s/.*/$(( NOW_MS - 20000 ))/" "$CRF_RUNDIR/cpu-usage.sample"
cpu_stat ci-runner-build-1 9
crf_cpu_usage_refresh || fail "third usage refresh failed"
grep -qx "$(id_of ci-runner-build-1) 7" "$CRF_RUNDIR/cpu-usage.sample.prev" || fail "refresh did not keep the previous sample"
grep -qx "$(id_of ci-runner-build-1) 9" "$CRF_RUNDIR/cpu-usage.sample" || fail "refresh did not record a new sample"
# Placement itself leaves a sample behind for the next one.
eight_runners
rm -f "$CRF_RUNDIR"/cpu-usage.sample*
cpu_stat ci-runner-build-1 1
place 4 ci-runner-build-9 >/dev/null || fail "placement failed"
[ -f "$CRF_RUNDIR/cpu-usage.sample" ] || fail "placement did not record a usage sample"
[ ! -s "$tmp/warnings" ] || fail "load-aware placement emitted warnings: $(cat "$tmp/warnings")"
# The lifecycle tick keeps a sample fresh while pinning is on, and only then.
(
  crf_storage_pressure_cleanup() { :; }
  replenish_fixed_github_capacity() { :; }
  provider_call() { :; }
  eight_runners
  rm -f "$CRF_RUNDIR"/cpu-usage.sample*
  cpu_stat ci-runner-build-1 3
  CPU_PINNING=false lifecycle_tick || fail "lifecycle tick failed with pinning off"
  [ ! -e "$CRF_RUNDIR/cpu-usage.sample" ] || fail "the lifecycle tick sampled usage with pinning off"
  CPU_PINNING=true lifecycle_tick || fail "lifecycle tick failed with pinning on"
  grep -qx "$(id_of ci-runner-build-1) 3" "$CRF_RUNDIR/cpu-usage.sample" || fail "the lifecycle tick did not sample usage"
) || exit 1

# ---- usage through the Docker Engine API (CRF_HOST_VIEW=docker) ------------------
# The containerized controller cannot read the host cgroup tree. A stub curl answers
# the stats endpoint from the same fake cpu.stat files (in nanoseconds, with
# precpu_stats first so a reader that takes the first total_usage is caught),
# or from an override in $tmp/stats/<id>, so both views must agree.
CURL_LOG="$tmp/curl.log"; : > "$CURL_LOG"
mkdir -p "$tmp/stats"
curl() {
  local sock="" max_time="" url="" id usage file
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --unix-socket) sock="$2"; shift ;;
      --max-time) max_time="$2"; shift ;;
      http://*) url="$1" ;;
    esac
    shift
  done
  printf '%s %s %s\n' "$sock" "$max_time" "$url" >> "$CURL_LOG"
  [ ! -e "$tmp/stats/sleep" ] || sleep "$(cat "$tmp/stats/sleep")"
  id="${url#http://localhost/containers/}"; id="${id%%/*}"
  [ "$url" = "http://localhost/containers/$id/stats?stream=false&one-shot=true" ] || return 22
  if [ -e "$tmp/stats/$id" ]; then
    [ "$(cat "$tmp/stats/$id")" != FAIL ] || return 22
    cat "$tmp/stats/$id"; return 0
  fi
  for file in "$tmp/cgroup/docker/$id/cpu.stat" "$tmp/cgroup/system.slice/docker-$id.scope/cpu.stat"; do
    [ -r "$file" ] || continue
    usage="$(awk '$1 == "usage_usec" { print $2 }' "$file")"
    printf '{"read":"2026-12-10T00:00:00Z","id":"%s","precpu_stats":{"cpu_usage":{"total_usage":99999999999},"system_cpu_usage":0},"cpu_stats":{"cpu_usage":{"total_usage":%s,"usage_in_kernelmode":1},"system_cpu_usage":5,"online_cpus":32}}\n' \
      "$id" "$((usage * 1000))"
    return 0
  done
  return 22
}
(
  # Both views report the same containers and the same microseconds.
  eight_runners
  set_rates 100 ci-runner-build-1=2000 ci-runner-build-2=500 ci-runner-build-4=1500
  cpu_stat ci-runner-build-3 77 systemd
  host_view="$(crf_cpu_usage_now | sort)"
  [ -n "$host_view" ] && [ ! -s "$CURL_LOG" ] || fail "host-view usage was empty or used the Docker API"
  docker_view="$(CRF_HOST_VIEW=docker crf_cpu_usage_now)" || fail "docker-view usage failed"
  [ "$docker_view" = "$host_view" ] || fail "docker-view usage differs: $docker_view vs $host_view"
  [ "$(wc -l < "$CURL_LOG" | tr -d ' ')" = 8 ] || fail "docker view did not ask once per live managed container"
  if grep -qv '^/var/run/docker.sock 3 ' "$CURL_LOG"; then fail "docker-view stats requests used the wrong socket or no timeout"; fi
  # Placement measures load the same way through Docker.
  set_rates 100 ci-runner-build-1=3500 ci-runner-build-2=3500 ci-runner-build-3=3500 ci-runner-build-4=600 \
    ci-runner-build-5=3500 ci-runner-build-6=3500 ci-runner-build-7=0 ci-runner-build-8=1200
  [ "$(CRF_HOST_VIEW=docker crf_cpu_pinning_choose 4 ci-runner-build-9 2>/dev/null)" = '12-15 1200 1' ] \
    || fail "docker-view placement did not measure load"
  # DOCKER_HOST names the socket; one that is not a Unix socket gives no sample.
  : > "$CURL_LOG"
  CRF_HOST_VIEW=docker DOCKER_HOST=unix:///run/other/docker.sock crf_cpu_usage_now >/dev/null
  if grep -qv '^/run/other/docker.sock ' "$CURL_LOG"; then fail "DOCKER_HOST socket was not used"; fi
  if CRF_HOST_VIEW=docker DOCKER_HOST=tcp://127.0.0.1:2375 crf_cpu_usage_now >/dev/null 2>&1; then
    fail "a TCP DOCKER_HOST produced a usage sample"
  fi
  # A container whose stats cannot be read or are malformed is left out.
  reset_host "$smt_host"
  : > "$CURL_LOG"
  ok_id="$(id_of ok)"; rest=(missing curl-fails no-cpu-stats pre-only negative huge text)
  for name in ok "${rest[@]}"; do printf '%s running -\n' "$name" >> "$CONTAINERS"; done
  printf '{\n  "cpu_stats": {\n    "cpu_usage": {\n      "total_usage": 1234567999\n    }\n  }\n}\n' > "$tmp/stats/$ok_id"
  printf 'FAIL\n' > "$tmp/stats/$(id_of curl-fails)"
  printf '{"precpu_stats":{"cpu_usage":{"total_usage":5}}}\n' > "$tmp/stats/$(id_of no-cpu-stats)"
  printf '{"cpu_stats":{"system_cpu_usage":5},"precpu_stats":{"cpu_usage":{"total_usage":5}}}\n' > "$tmp/stats/$(id_of pre-only)"
  printf '{"cpu_stats":{"cpu_usage":{"total_usage":-5}}}\n' > "$tmp/stats/$(id_of negative)"
  printf '{"cpu_stats":{"cpu_usage":{"total_usage":1234567890123456789012}}}\n' > "$tmp/stats/$(id_of huge)"
  printf 'Error response from daemon\n' > "$tmp/stats/$(id_of text)"
  [ "$(CRF_HOST_VIEW=docker crf_cpu_usage_now)" = "$ok_id 1234567" ] \
    || fail "docker-view usage did not skip unreadable stats: $(CRF_HOST_VIEW=docker crf_cpu_usage_now)"
  # Requests run in parallel rounds, so slow answers do not add up per runner.
  : > "$CONTAINERS"; rm -f "$tmp/stats/"*
  for i in 1 2 3 4 5 6 7 8 9 10; do printf 'slow-%s running -\n' "$i" >> "$CONTAINERS"; cpu_stat "slow-$i" "$i"; done
  printf '1\n' > "$tmp/stats/sleep"
  SECONDS=0
  [ "$(CRF_HOST_VIEW=docker CRF_DOCKER_STATS_PARALLEL=5 crf_cpu_usage_now | wc -l | tr -d ' ')" = 10 ] \
    || fail "parallel docker-view usage lost containers"
  [ "$SECONDS" -lt 5 ] || fail "docker-view usage took ${SECONDS}s for two rounds of 1s requests"
  rm -f "$tmp/stats/sleep"
) || exit 1
rm -rf "$tmp/stats"; : > "$CURL_LOG"

# A limit larger than any L3 domain falls back to one host-wide domain.
reset_host "$smt_host"
expect_place 20 ci-runner-build-xl-1 0-19

# ---- 8 CPUs, no SMT, one L3 ---------------------------------------------------
reset_host "$flat_host"
expect_place 2 ci-runner-1 0-1
expect_place 2 ci-runner-2 2-3
expect_place 2 ci-runner-3 4-5
expect_place 2 ci-runner-4 6-7
expect_place 2 ci-runner-5 0-1
reset_host "$flat_host"
# A trailing partial block (CPUs 6-7 for N=3) is never a candidate.
expect_place 3 ci-runner-1 0-2
expect_place 3 ci-runner-2 3-5
expect_place 3 ci-runner-3 0-2
expect_place 8 ci-runner-4 0-7

# ---- package domains from core and package IDs --------------------------------
reset_host "$package_host"
expect_place 1 ci-runner-1 0
expect_place 1 ci-runner-2 2
expect_place 1 ci-runner-3 1
expect_place 1 ci-runner-4 3

# ---- degraded paths: warn and start unpinned -------------------------------------
expect_unpinned() {
  local n="$1" reason="$2" out rc=0
  : > "$tmp/warnings"
  out="$(crf_cpu_pinning_cpuset "$n" ci-runner-7 2>"$tmp/warnings")" || rc=$?
  [ "$rc" -ne 0 ] && [ -z "$out" ] || fail "degraded placement ($reason) returned '$out'"
  grep -qF "warning: CPU pinning skipped for ci-runner-7: $reason; starting it unpinned" "$tmp/warnings" \
    || fail "degraded placement did not warn '$reason': $(cat "$tmp/warnings")"
}
reset_host "$tmp/missing-sysfs"
expect_unpinned 4 'the host CPU topology could not be read'
reset_host "$flat_host"
expect_unpinned 9 'the CPU limit 9 exceeds the 8 online host CPUs'
expect_unpinned 2.5 'pinning needs a whole-number CPU limit'
expect_unpinned '' 'pinning needs a whole-number CPU limit'
expect_unpinned 0 'pinning needs a whole-number CPU limit'
# Online CPUs without per-CPU topology are unreadable, not a flat host.
mkdir -p "$tmp/sys-partial/devices/system/cpu/cpu0"
printf '0-31\n' > "$tmp/sys-partial/devices/system/cpu/online"
reset_host "$tmp/sys-partial"
expect_unpinned 4 'the host CPU topology could not be read'
reset_host "$smt_host"
DOCKER_PS_FAIL=1
expect_unpinned 4 'the cpusets of other managed containers could not be read'
DOCKER_PS_FAIL=0

# ---- whole-core groups (CPU_PINNING_WHOLE_CORES) -------------------------------------
[ "$CPU_PINNING_WHOLE_CORES" = false ] || fail "whole-core pinning is not off by default"
CPU_PINNING_WHOLE_CORES=true
# A 4-CPU runner gets all threads of 4 cores (a block and its sibling block),
# alternating L3 domains. The host holds four groups, so the fifth runner shares
# the first group, and every group then holds runners evenly.
reset_host "$smt_host"
expect_place 4 ci-runner-build-1 0-3,16-19
expect_place 4 ci-runner-build-2 8-11,24-27
expect_place 4 ci-runner-build-3 4-7,20-23
expect_place 4 ci-runner-build-4 12-15,28-31
expect_place 4 ci-runner-build-5 0-3,16-19
expect_place 4 ci-runner-build-6 8-11,24-27
# Groups never overlap: every cpuset is one of the four groups.
[ "$(awk '{ print $3 }' "$CONTAINERS" | sort -u | wc -l | tr -d ' ')" = 4 ] \
  || fail "whole-core groups overlapped: $(awk '{ print $3 }' "$CONTAINERS" | sort -u | tr '\n' ' ')"
# A 1-CPU runner gets both threads of one core; a 3-CPU runner gets 3 whole
# cores. The cores left over in each domain (6-7 and 14-15) form one more
# group across domains, offered last; the last leftover core is dropped.
reset_host "$smt_host"
expect_place 1 ci-runner-tiny-1 0,16
expect_place 1 ci-runner-tiny-2 8,24
reset_host "$smt_host"
expect_place 3 ci-runner-mid-1 0-2,16-18
expect_place 3 ci-runner-mid-2 8-10,24-26
expect_place 3 ci-runner-mid-3 3-5,19-21
expect_place 3 ci-runner-mid-4 11-13,27-29
expect_place 3 ci-runner-mid-5 6-7,14,22-23,30
expect_place 3 ci-runner-mid-6 0-2,16-18
# Runners that still hold 4-thread blocks from before the switch count as load
# where they overlap a group: 0-3,16-19 holds two, 8-11,24-27 one, and
# 4-7,20-23 none.
reset_host "$smt_host"
printf '%s\n' 'old-1 running 0-3' 'old-5 running 16-19' 'old-2 running 8-11' 'old-4 running 12-15' 'old-8 running 28-31' \
  >> "$CONTAINERS"
expect_place 4 ci-runner-build-9 4-7,20-23
# Measured: a saturated block next to an idle sibling block. As blocks, the
# idle half 16-19 would look free while it shares cores with 0-3. As groups,
# 0-3,16-19 scores 4 cores, 8-11,24-27 6, 4-7,20-23 7 and 12-15,28-31 4.5, so
# the runner joins 0-3,16-19, where its sibling threads are idle.
eight_runners_blocks() {
  reset_host "$smt_host"
  printf '%s\n' 'ci-runner-build-1 running 0-3' 'ci-runner-build-2 running 8-11' 'ci-runner-build-3 running 4-7' \
    'ci-runner-build-4 running 12-15' 'ci-runner-build-5 running 16-19' 'ci-runner-build-6 running 24-27' \
    'ci-runner-build-7 running 20-23' 'ci-runner-build-8 running 28-31' >> "$CONTAINERS"
}
eight_runners_blocks
set_rates 100 ci-runner-build-1=4000 ci-runner-build-5=0 ci-runner-build-2=3000 ci-runner-build-6=3000 \
  ci-runner-build-3=3500 ci-runner-build-7=3500 ci-runner-build-4=2500 ci-runner-build-8=2000
[ "$(crf_cpu_pinning_choose 4 ci-runner-build-9 2>/dev/null)" = '0-3,16-19 4000 1' ] \
  || fail "measured whole-core placement chose '$(crf_cpu_pinning_choose 4 ci-runner-build-9 2>/dev/null)'"
# Runners on whole-core groups: usage inside the group counts fully.
reset_host "$smt_host"
for i in 1 2 3 4 5 6 7 8; do place 4 "ci-runner-build-$i" >/dev/null || fail "group setup placement $i failed"; done
set_rates 100 ci-runner-build-1=3500 ci-runner-build-5=3500 ci-runner-build-2=1000 ci-runner-build-6=500 \
  ci-runner-build-3=3000 ci-runner-build-7=2000 ci-runner-build-4=4000 ci-runner-build-8=0
[ "$(crf_cpu_pinning_choose 4 ci-runner-build-9 2>/dev/null)" = '8-11,24-27 1500 1' ] \
  || fail "group occupants were not scored as group load"
# A runner without a usage sample counts as its CPU limit (one core per
# physical core of its group), not as twice that: the group with one new
# runner (4 cores) beats the group whose two runners use 3.9 cores each.
reset_host "$smt_host"
printf '%s\n' 'fresh running 0-3,16-19' 'busy-a running 8-11,24-27' 'busy-b running 8-11,24-27' \
  'busy-c running 4-7,20-23' 'busy-d running 12-15,28-31' >> "$CONTAINERS"
set_rates 100 busy-a=3900 busy-b=3900 busy-c=8000 busy-d=8000
[ "$(crf_cpu_pinning_choose 4 ci-runner-build-9 2>/dev/null)" = '0-3,16-19 4000 1' ] \
  || fail "a new runner on a group counted as more than its CPU limit"
# Without SMT a group is the same as a block.
reset_host "$flat_host"
expect_place 2 ci-runner-1 0-1
expect_place 2 ci-runner-2 2-3
# Older kernels: cores from core and package IDs, each package a domain.
reset_host "$package_host"
expect_place 2 ci-runner-1 0-1
expect_place 2 ci-runner-2 2-3
# A group larger than any L3 domain uses one host-wide domain; a limit with
# more cores than the host has warns and starts unpinned.
reset_host "$smt_host"
expect_place 10 ci-runner-build-xl-1 0-9,16-25
expect_unpinned 17 'no group of 17 whole host cores is available'
CPU_PINNING_WHOLE_CORES=false

# ---- runner argv and fingerprint ---------------------------------------------------
# Disabled pinning must keep today's fingerprint byte-for-byte so existing
# slots are not drained on upgrade; the chosen cpuset never enters it.
reset_host "$smt_host"
CACHE_ROOT="$tmp/cache"; CACHE_MOUNTS=''; USER_SHARE_MOUNTS=''
mkdir -p "$CACHE_ROOT"
GH_SCOPE=org; GH_OWNER='example-owner'; GH_REPOS=''; RUNNER_GROUP=''
RUNNER_LABELS='self-hosted,build'; RUNNER_CPUS='4'; RUNNER_MEMORY='8g'
IMAGE_SOURCE=builtin; IMAGE=''; WORK_TMPFS_SIZE='2g'; DIND=false; SHARE_DOCKER_SOCK=false
SHARED_IMAGE_CACHE=false; NETWORK_ISOLATION=off; EPHEMERAL=false; RUN_AS_ROOT=false; ACCESS_TOKEN=''
host() { printf 'mockhost\n'; }
runner_host_service_ipv4() { printf '192.0.2.10\n'; }
github_kvm_gid() { return 1; }
legacy_confgen="$(printf '%s\0' '' "$GH_SCOPE" "$GH_OWNER" "$GH_REPOS" "$RUNNER_GROUP" "$RUNNER_LABELS" \
  "$EPHEMERAL" "$RUNNER_CPUS" "$RUNNER_MEMORY" "$WORK_TMPFS_SIZE" "$CACHE_MOUNTS" \
  "$USER_SHARE_MOUNTS" \
  "$DIND" "$SHARE_DOCKER_SOCK" "$RUN_AS_ROOT" "$IMAGE_SOURCE" "$IMAGE" \
  "$REGISTRY_SERVER" "$REGISTRY_USERNAME" "$SHARED_IMAGE_CACHE" "$MIRROR_PORT" \
  "$NETWORK_ISOLATION" "$RUNNER_NETWORK" "$CACHE_ROOT" | sha256sum | cut -c1-12)"
[ "$CPU_PINNING" = false ] || fail "CPU pinning is not off by default"
[ "$(crf_confgen)" = "$legacy_confgen" ] || fail "disabled CPU pinning changed the runner fingerprint"
CPU_PINNING=true
enabled_confgen="$(crf_confgen)"
[ "$enabled_confgen" != "$legacy_confgen" ] || fail "enabling CPU pinning did not change the runner fingerprint"
printf '%s\n' 'other running 0-15' >> "$CONTAINERS"
[ "$(crf_confgen)" = "$enabled_confgen" ] || fail "the chosen cpuset leaked into the runner fingerprint"
RUNNER_CPUS='2.5'
[ "$(crf_confgen)" = "$(CPU_PINNING=false crf_confgen)" ] \
  || fail "pinning that cannot apply to a fractional limit changed the fingerprint"
RUNNER_CPUS='4'
: > "$CONTAINERS"

args_of() { printf '%s\n' "${ARGS[@]}"; }
CPU_PINNING=false
: > "$DOCKER_LOG"
NO_REGISTER=1 github_build_args 1 ci-runner-build-1 2>"$tmp/build.err" || fail "disabled argv build failed: $(cat "$tmp/build.err")"
grep -qx -- '--cpus=4' <<< "$(args_of)" || fail "disabled pinning dropped --cpus"
if grep -q -- '--cpuset-cpus' <<< "$(args_of)"; then fail "disabled pinning added --cpuset-cpus"; fi
if grep -q '^ps ' "$DOCKER_LOG"; then fail "disabled pinning inspected the container inventory"; fi
CPU_PINNING=true
NO_REGISTER=1 github_build_args 1 ci-runner-build-1 2>"$tmp/build.err" || fail "enabled argv build failed: $(cat "$tmp/build.err")"
grep -qx -- '--cpus=4' <<< "$(args_of)" || fail "enabled pinning dropped --cpus"
grep -qx -- '--cpuset-cpus=0-3' <<< "$(args_of)" || fail "enabled pinning did not add --cpuset-cpus=0-3"
grep -qx -- 'net.unraid.ci-runner-farm.cpuset=0-3' <<< "$(args_of)" || fail "enabled pinning did not label the cpuset"
grep -qx -- "net.unraid.ci-runner-farm.confgen=$enabled_confgen" <<< "$(args_of)" || fail "enabled argv carries a different fingerprint"
# Both container start paths receive the same argv.
run_owned_github_container 1 >/dev/null || fail "docker run path failed"
grep -qx -- '--cpuset-cpus=0-3' "$tmp/run.argv" || fail "docker run did not receive --cpuset-cpus"
grep -qx -- '--cpus=4' "$tmp/run.argv" || fail "docker run did not receive --cpus"
# A fractional limit keeps the quota, warns, and starts unpinned.
RUNNER_CPUS='2.5'
NO_REGISTER=1 github_build_args 1 ci-runner-build-1 2>"$tmp/build.err" || fail "fractional argv build failed"
grep -qx -- '--cpus=2.5' <<< "$(args_of)" || fail "fractional limit dropped --cpus"
if grep -q -- '--cpuset-cpus' <<< "$(args_of)"; then fail "fractional limit added --cpuset-cpus"; fi
grep -qF 'warning: CPU pinning skipped for ci-runner-build-1: pinning needs a whole-number CPU limit' "$tmp/build.err" \
  || fail "fractional limit did not warn"

# Whole-core groups change only the cpuset: the quota stays, the label records
# the group, and the fingerprint stays the same, so no runner is recreated.
reset_host "$smt_host"
RUNNER_CPUS='4' CPU_PINNING=true CPU_PINNING_WHOLE_CORES=true
NO_REGISTER=1 github_build_args 1 ci-runner-build-1 2>"$tmp/build.err" || fail "whole-core argv build failed: $(cat "$tmp/build.err")"
grep -qx -- '--cpus=4' <<< "$(args_of)" || fail "whole-core pinning dropped --cpus"
grep -qx -- '--cpuset-cpus=0-3,16-19' <<< "$(args_of)" || fail "whole-core pinning did not add --cpuset-cpus=0-3,16-19"
grep -qx -- 'net.unraid.ci-runner-farm.cpuset=0-3,16-19' <<< "$(args_of)" || fail "whole-core pinning did not label the group"
[ "$(crf_confgen)" = "$enabled_confgen" ] || fail "whole-core pinning changed the runner fingerprint"
# Without CPU pinning the setting does nothing.
CPU_PINNING=false
NO_REGISTER=1 github_build_args 1 ci-runner-build-1 2>"$tmp/build.err" || fail "unpinned whole-core argv build failed"
if grep -q -- '--cpuset-cpus' <<< "$(args_of)"; then fail "whole-core setting pinned a runner with CPU pinning off"; fi
CPU_PINNING=true CPU_PINNING_WHOLE_CORES=false
# The setting is read from the saved config, and omitting it turns it off.
printf '%s\n' 'CPU_PINNING="true"' 'CPU_PINNING_WHOLE_CORES="true"' > "$CFG"
load_cfg
[ "$CPU_PINNING_WHOLE_CORES" = true ] || fail "the saved whole-core setting was not loaded"
printf '%s\n' 'CPU_PINNING="true"' > "$CFG"
load_cfg
[ "$CPU_PINNING_WHOLE_CORES" = false ] || fail "an omitted whole-core setting did not turn it off"
rm -f "$CFG"

echo "cpu-pinning: OK — topology-aware placement, overcommit sharing, unpinned fallback, and argv/fingerprint contract"
