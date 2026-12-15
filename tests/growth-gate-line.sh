#!/usr/bin/env bash
# The growth gate's timing line ("op=gate" in timing.log). It must only observe:
# every decision, the gate's state and everything it prints are the same with
# the line on, off, or failing. Each reason the gate can have writes one line.
# shellcheck disable=SC2034,SC2329  # engine globals and stubs are read by sourced functions
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export CRF_CFGDIR="$tmp/config" CRF_RUNDIR="$tmp/run" CRF_SOURCE_ONLY=1 CRF_GROWTH_CPU_WINDOW=0
mkdir -p "$CRF_CFGDIR" "$CRF_RUNDIR" "$tmp/proc"
# shellcheck source=/dev/null
. src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-farm.sh
fail() { printf 'GROWTH GATE LINE FAIL: %s\n' "$*" >&2; exit 1; }
T="$RUNDIR/timing.log"
CRF_PROC_ROOT="$tmp/proc"
CI_PROVIDER=github GH_SCOPE=org RUNNER_MODE=pools AUTOSCALE=true GROWTH_BACKPRESSURE=true
RUNNER_POOLS='v3|alpha|label-a|self-hosted|2|2|9|1|4|4g|builtin;v3|beta|label-b|self-hosted|1|1|4|1|1|2g|builtin'
pool_base_refresh
set_host() {  # BUSY_PERCENT MEM_GIB: one tick of host state
  printf 'cpu  %s 0 0 %s 0 0 0 0 0 0\n' "$1" "$((100 - $1))" > "$tmp/proc/stat"
  printf 'MemTotal: 131072000 kB\nMemAvailable: %s kB\n' "$(($2 * 1048576))" > "$tmp/proc/meminfo"
  printf '%s 0 0\n' "$(( $(date +%s) - 30 ))" > "$RUNDIR/growth-cpu.sample"
  growth_gate_reset
}
# Block checks: BLOCK is "<cpus> <millicores in use> <measured>".
BLOCK=""
CPU_PINNING=false
growth_runner_cpus() { printf '4\n'; }
crf_cpu_pinning_choose() { [ -n "$BLOCK" ] || return 1; printf '%s\n' "$BLOCK"; }
crf_cpu_pinning_whole_cores_enabled() { return 1; }

# Every decision the gate can make, in a fixed order, with the gate's result.
# <gate> is the function under test.
scenario() {
  local gate="$1"
  ask() { local rc=0; "$gate" "$@" || rc=$?; printf 'rc=%s %s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$rc" "$GROWTH_ADMITTED" "$GROWTH_DEDUCTED" \
    "$GROWTH_BLOCK_ADMITTED" "$GROWTH_BLOCK_BUSY" "$GROWTH_SAMPLED" "$GROWTH_CPU_PCT" "$GROWTH_MEM_AVAIL" "${GROWTH_MEM_PSI_SOME:-}/${GROWTH_MEM_PSI_FULL:-}" "${GROWTH_POOL_DECISION[$1]:-}" \
    "$(cut -d'|' -f1,3 "$RUNDIR/growth-gate.state" 2>/dev/null)" "$(cut -d' ' -f2- "$RUNDIR/growth-cpu.sample" 2>/dev/null)"; }
  rm -f "$RUNDIR/growth-gate.state"
  set_host 50 80; ask alpha 3 ci-runner-alpha-3      # admitted
  ask alpha 4 ci-runner-alpha-4                       # admitted
  ask alpha 5 ci-runner-alpha-5                       # paced: count
  set_host 95 80; ask alpha 3 ci-runner-alpha-3       # cpu
  set_host 10 1; ask alpha 3 ci-runner-alpha-3        # memory
  set_host 10 80; GROWTH_MEM_PSI_FULL=600 GROWTH_MEM_PSI_SOME=0 GROWTH_SAMPLED=true \
    GROWTH_CPU_PCT=10 GROWTH_MEM_AVAIL=$((80 * 1073741824)); ask alpha 3 ci-runner-alpha-3   # pressure
  set_host 10 80; GROWTH_CPU_CEILING=oops; ask alpha 3 ci-runner-alpha-3; GROWTH_CPU_CEILING=80  # settings
  CRF_PROC_ROOT="$tmp/none"; growth_gate_reset; ask alpha 3 ci-runner-alpha-3; CRF_PROC_ROOT="$tmp/proc"  # metrics
  ask alpha 2 ci-runner-alpha-2                       # not gated (at the floor)
  set_host 10 80; CPU_PINNING=true
  BLOCK='0-3 100 1'; ask alpha 3 ci-runner-alpha-3    # admitted on a measured block
  ask alpha 4 ci-runner-alpha-4                       # paced: block
  growth_gate_reset; set_host 10 80; BLOCK='0-3 9000 1'; ask alpha 3 ci-runner-alpha-3   # block busy
  ask alpha 4 ci-runner-alpha-4                       # block busy, checked earlier in this tick
  growth_gate_reset; set_host 10 80; BLOCK=""; ask alpha 3 ci-runner-alpha-3             # no measurement
  CPU_PINNING=false
  RUNNER_MODE=single; AUTOSCALE_MIN=2; BASE_RUNNER_MEMORY=1g; pool_base_refresh 2>/dev/null || true
  set_host 10 80; ask default 3 'runner 3'            # admitted, a label with a space
  RUNNER_MODE=pools; BASE_RUNNER_MEMORY=4g; pool_base_refresh
  printf 'state %s\n' "$(cut -d'|' -f1,3 "$RUNDIR/growth-gate.state")"
  printf 'decisions %s\n' "$(for k in "${!GROWTH_POOL_DECISION[@]}"; do printf '%s=%s;' "$k" "${GROWTH_POOL_DECISION[$k]}"; done | tr ';' '\n' | sort | tr '\n' ';')"
  unset -f ask
}
run() { ( scenario "$1" ) 2>&1; }
# Off: the decision function with no line at all.
off="$(run growth_gate_evaluate)"
rm -f "$T"
on="$(run growth_gate_admit)"
[ -s "$T" ] || fail 'the gate wrote no line'
cp "$T" "$tmp/lines"
[ "$off" = "$on" ] || fail "the line changed a decision or the output: $(diff <(printf '%s\n' "$off") <(printf '%s\n' "$on") || true)"
# The decisions themselves, in order, so that the comparison above cannot hide a
# change made to both.
decisions="$(grep -oE '^rc=[01]' <<< "$off" | cut -d= -f2 | tr '\n' ' ')"
[ "$decisions" = '0 0 1 1 1 1 1 1 0 0 1 1 1 0 0 ' ] || fail "decisions: $decisions"
# A writer that fails, prints, or cannot open its file changes nothing.
noisy="$( crf_timing_write() { echo stray; echo stray >&2; return 1; }; run growth_gate_admit )"
[ "$noisy" = "$off" ] || fail "a failing writer changed a decision or the output: $(diff <(printf '%s\n' "$off") <(printf '%s\n' "$noisy") || true)"
unset_writer="$( unset -f crf_timing_write; run growth_gate_admit )"
[ "$unset_writer" = "$off" ] || fail 'a missing writer changed a decision or the output'
rm -f "$T"; mkdir "$T"
dir="$(run growth_gate_admit)"
[ "$dir" = "$off" ] || fail 'an unwritable file changed a decision or the output'
rmdir "$T"
# Inside a timed operation the line keeps the caller's phases and variables.
outer() {
  local _tm_start _tm_last _tm_parts rc=7
  crf_timing_begin; crf_timing_mark before
  growth_gate_admit alpha 3 ci-runner-alpha-3 >/dev/null || fail 'an admitted start was refused'
  crf_timing_mark after; crf_timing_end outer - "$rc"
}
set_host 10 80; GROWTH_GATE_REASON=mine; outer
grep -qE '^ts=[0-9]+\.[0-9]{3} op=outer subject=- rc=7 total_ms=[0-9]+ before_ms=[0-9]+ after_ms=[0-9]+$' "$T" || fail "the line disturbed the caller's timing: $(cat "$T")"
[ "$GROWTH_GATE_REASON" = mine ] || fail 'the gate leaked its reason'

# One line per gated decision, in order, with the gate's own reason.
seen="$(awk '{ split($4, r, "="); split($5, w, "="); split($6, c, "="); printf "%s:%s:%s ", r[2], w[2], c[2] }' "$tmp/lines")"
want='0:admitted:50 0:admitted:50 1:paced:count:50 1:withheld:cpu:95 1:withheld:memory:10 1:withheld:memory-pressure:10 1:withheld:settings:- 1:withheld:metrics:- 0:admitted:10 1:paced:block:10 1:withheld:cpu-block:10 1:withheld:cpu-block:10 0:admitted:10 0:admitted:10 '
[ "$seen" = "$want" ] || fail "lines: got '$seen' want '$want'"
[ -z "$(grep -vE '^ts=[0-9]+\.[0-9]{3} op=gate subject=[A-Za-z0-9._-]+ rc=[01] reason=[a-z:-]+ cpu=([0-9]+|-)$' "$tmp/lines")" ] || fail 'a line has the wrong shape'
# A start at or below the floor is not gated and writes none.
grep -q 'subject=ci-runner-alpha-2 ' "$tmp/lines" && fail 'a start that is not gated wrote a line'
# A label with a space is one field, so the line stays key=value.
grep -qE '^ts=[^ ]+ op=gate subject=runner_3 rc=0 reason=admitted cpu=10$' "$tmp/lines" || fail "the label was not made safe: $(tail -1 "$tmp/lines")"
[ "$(awk '{ print NF }' "$tmp/lines" | sort -u)" = 6 ] || fail 'a line does not have six fields'
# An odd label cannot add a field or a line.
rm -f "$T"; set_host 10 80
growth_gate_admit alpha 3 $'x y\nts=1 op=evil=1' >/dev/null
[ "$(wc -l < "$T" | tr -d ' ')" = 1 ] && [ "$(awk '{ print NF }' "$T")" = 6 ] && ! grep -q 'op=evil' "$T" || fail "an odd label broke the line: $(cat "$T")"
# The check's CPU reading is on the line.
rm -f "$T"; set_host 81 80; growth_gate_admit alpha 3 ci-runner-alpha-3 >/dev/null || true
[ "$(cut -d' ' -f2- "$T")" = 'op=gate subject=ci-runner-alpha-3 rc=1 reason=withheld:cpu cpu=81' ] || fail "cpu field: $(cat "$T")"
# An unreadable pool is a refusal of its own, and one that the gate does not
# explain is never silent.
# The refusal itself (status, messages, state) is the same with and without the
# line. The caller's own variables are untouched.
pool_refusal() {
  local rc=7 status=0
  # One earlier admission, so the counters are not at their fresh values.
  set_host 50 80; growth_gate_admit alpha 3 ci-runner-alpha-3 >/dev/null 2>&1
  rm -f "$RUNDIR/growth-gate.state"
  runner_pool() { return 1; }
  growth_gate_admit_slot ci-runner-alpha-3 3 || status=$?
  unset -f runner_pool
  printf 'status=%s rc=%s state=%s decisions=%s gate=%s|%s|%s|%s|%s|%s|%s|%s/%s\n' "$status" "$rc" \
    "$(cat "$RUNDIR/growth-gate.state" 2>/dev/null)" "${!GROWTH_POOL_DECISION[*]}" \
    "$GROWTH_SAMPLED" "$GROWTH_ADMITTED" "$GROWTH_DEDUCTED" "$GROWTH_BLOCK_ADMITTED" "$GROWTH_BLOCK_BUSY" \
    "$GROWTH_CPU_PCT" "$GROWTH_MEM_AVAIL" "${GROWTH_MEM_PSI_SOME:-}" "${GROWTH_MEM_PSI_FULL:-}"
}
rm -f "$T"
pool_on="$( (pool_refusal) 2>&1 )"
[ "$(tail -1 "$T" | cut -d' ' -f2-)" = 'op=gate subject=ci-runner-alpha-3 rc=1 reason=withheld:pool cpu=50' ] || fail "pool line: $(cat "$T")"
pool_off="$( (growth_gate_timing() { :; }; pool_refusal) 2>&1 )"
[ "$pool_on" = "$pool_off" ] || fail "the pool line changed the refusal: $(diff <(printf '%s\n' "$pool_off") <(printf '%s\n' "$pool_on") || true)"
[ "$pool_off" = $'[ci-runner-farm] ERROR: growth backpressure: could not read the pool of ci-runner-alpha-3\nstatus=1 rc=7 state= decisions=alpha gate=true|1|4294967296|false||50|85899345920|/' ] \
  || fail "pool refusal: $pool_off"
rm -f "$T"; growth_gate_reset
if ( growth_gate_evaluate() { return 1; }; growth_gate_admit alpha 3 ci-runner-alpha-3 ); then fail 'a refusal became an admission'; fi
[ "$(cut -d' ' -f2- "$T")" = 'op=gate subject=ci-runner-alpha-3 rc=1 reason=unrecorded cpu=-' ] || fail "unrecorded line: $(cat "$T")"
echo 'growth-gate-line: OK — decisions, output and state unchanged, every reason recorded, safe labels, failures ignored'
