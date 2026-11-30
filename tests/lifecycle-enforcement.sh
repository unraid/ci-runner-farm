#!/usr/bin/env bash
# Legacy recovery must replace dead slots without using logs to infer idle.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export CRF_CFGDIR="$tmp/config" CRF_RUNDIR="$tmp/run" CRF_SOURCE_ONLY=1
mkdir -p "$CRF_CFGDIR" "$CRF_RUNDIR"
# shellcheck source=/dev/null
source src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-farm.sh
fail() { printf 'LIFECYCLE ENFORCEMENT FAIL: %s\n' "$*" >&2; exit 1; }
CI_PROVIDER=github
RUNNER_COUNT=1
DIND=true
LIFECYCLE_CONFIRMATIONS=2
OWNER_ID=owner-1
NATIVE_STATE='running|true|false|false|123'
INSPECT_RESULT=0
managed_names() { printf 'ci-runner-1\n'; }
managed_runner_snapshot() { printf '%s|github|runner|1|test-generation\n' "$OWNER_ID"; }
# Old logs/native heuristics report idle even when inspection is unavailable.
runner_state() { echo idle; }
github_runner_state() { echo idle; }
docker() {
  case "${1:-}" in
    inspect) [ "$INSPECT_RESULT" -eq 0 ] || return 1; printf '%s\n' "$NATIVE_STATE" ;;
    *) fail 'watchdog attempted live process inspection or cleanup' ;;
  esac
}
marker="$CRF_RUNDIR/github-lifecycle.ci-runner-1"
for NATIVE_STATE in 'running|true|false|false|123' 'running|true|true|false|123' 'restarting|false|false|true|0' 'exited|false|false|false|123' ''; do
  printf '%s 9\n' "$OWNER_ID" > "$marker"
  [ -z "$(github_lifecycle_candidates)" ] || fail "unsafe native state became candidate: $NATIVE_STATE"
  [ ! -e "$marker" ] || fail 'unknown/live state retained confirmation'
done
INSPECT_RESULT=1
[ -z "$(github_lifecycle_candidates)" ] || fail 'failed inspection became candidate'
INSPECT_RESULT=0
NATIVE_STATE='exited|false|false|false|0'
[ -z "$(github_lifecycle_candidates)" ] || fail 'first exit check recycled runner'
OWNER_ID=owner-2
[ -z "$(github_lifecycle_candidates)" ] || fail 'replacement inherited old confirmation'
[ "$(github_lifecycle_candidates)" = ci-runner-1 ] || fail 'confirmed dead slot was not recovered'
recycle_log="$tmp/recycle.log"
cmd_recycle() { printf '%s\n' "$1" >> "$recycle_log"; }
rm -f "$marker"
lifecycle_tick
[ ! -s "$recycle_log" ] || fail 'first lifecycle tick recycled runner'
lifecycle_tick
[ "$(cat "$recycle_log")" = ci-runner-1 ] || fail 'confirmed exit was not replaced'
# Recheck the exact owner immediately before native replacement.
provider_call() { echo ci-runner-1; }
NATIVE_STATE='running|true|false|false|123'
: > "$recycle_log"
lifecycle_tick
[ ! -s "$recycle_log" ] || fail 'owner restarted after selection was recycled'
DIND=false
NATIVE_STATE='exited|false|false|false|0'
rm -f "$marker"
[ -z "$(github_lifecycle_candidates)" ] || fail 'first non-DinD exit check recycled runner'
[ "$(github_lifecycle_candidates)" = ci-runner-1 ] || fail 'non-DinD dead slot was not recovered'
# A burst of exits drains in one tick, and one call counts as one confirmation.
DIND=true
provider_call() { "${CI_PROVIDER}_$1" "${@:2}"; }
managed_names() { printf 'ci-runner-1\nci-runner-2\nci-runner-3\n'; }
# fd 8 is the caller's fleet.lock. FLOCK_TAKEN models a waiter that takes it.
flock_log="$tmp/flock.log"
FLOCK_TAKEN=false
flock() {
  printf '%s\n' "$*" >> "$flock_log"
  [ "$1" = -n ] && [ "$FLOCK_TAKEN" = true ] && return 1
  return 0
}
sleep() { :; }
reload_locked_snapshot() { printf 'reload\n' >> "$flock_log"; }
cmd_recycle() { printf '%s\n' "$1" >> "$recycle_log"; }
rm -f "$CRF_RUNDIR"/github-lifecycle.*
: > "$recycle_log"
lifecycle_tick
[ ! -s "$recycle_log" ] || fail 'one tick satisfied two confirmations'
lifecycle_tick
[ "$(tr '\n' ' ' < "$recycle_log")" = 'ci-runner-1 ci-runner-2 ci-runner-3 ' ] \
  || fail 'confirmed exits were not all replaced in one tick'
# fleet.lock is released between slots, never before the first slot or after
# the last, and the batch resumes from a fresh snapshot.
[ "$(tr '\n' ' ' < "$flock_log")" = '-u 8 -n 8 reload -u 8 -n 8 reload ' ] \
  || fail "batch did not yield fleet.lock between slots: $(tr '\n' ' ' < "$flock_log")"
# A waiter that takes the lock keeps it. The remaining slots wait for the next
# tick, and they stay confirmed.
FLOCK_TAKEN=true
: > "$recycle_log"
lifecycle_tick
[ "$(cat "$recycle_log")" = ci-runner-1 ] || fail 'batch continued after losing fleet.lock'
FLOCK_TAKEN=false
: > "$recycle_log"
lifecycle_tick
[ "$(tr '\n' ' ' < "$recycle_log")" = 'ci-runner-1 ci-runner-2 ci-runner-3 ' ] \
  || fail 'slots left by a yield were not replaced on the next tick'
# A stop during the yield ends the batch without a failed replacement.
runner_starts_allowed() { [ "$(wc -l < "$recycle_log")" -lt 1 ]; }
: > "$recycle_log"
lifecycle_tick || fail 'a stop during the yield reported failure'
[ "$(cat "$recycle_log")" = ci-runner-1 ] || fail 'batch continued after starts were refused'
runner_starts_allowed() { return 0; }
# One failed slot does not hold back the rest, and the tick still reports it.
cmd_recycle() { printf '%s\n' "$1" >> "$recycle_log"; [ "$1" != ci-runner-1 ]; }
: > "$recycle_log"
if lifecycle_tick 2>/dev/null; then fail 'failed replacement in a batch reported success'; fi
[ "$(tr '\n' ' ' < "$recycle_log")" = 'ci-runner-1 ci-runner-2 ci-runner-3 ' ] \
  || fail 'a failed slot blocked the rest of the batch'
# A slot that cannot be inspected fails the scan, not the rest of the batch.
cmd_recycle() { printf '%s\n' "$1" >> "$recycle_log"; }
managed_runner_snapshot() {
  [ "$1" != ci-runner-2 ] || return 1
  printf '%s|github|runner|1|test-generation\n' "$OWNER_ID"
}
: > "$recycle_log"
if lifecycle_tick 2>/dev/null; then fail 'failed slot inspection reported success'; fi
[ "$(tr '\n' ' ' < "$recycle_log")" = 'ci-runner-1 ci-runner-3 ' ] \
  || fail 'one uninspectable slot discarded the confirmed batch'
managed_runner_snapshot() { printf '%s|github|runner|1|test-generation\n' "$OWNER_ID"; }
# A failed slot list replaces nothing.
managed_names() { return 1; }
: > "$recycle_log"
if lifecycle_tick 2>/dev/null; then fail 'failed slot enumeration reported success'; fi
[ ! -s "$recycle_log" ] || fail 'failed slot enumeration replaced a runner'
managed_names() { printf 'ci-runner-1\nci-runner-2\nci-runner-3\n'; }
# A slot that restarts during the batch is rechecked and left alone.
cmd_recycle() {
  printf '%s\n' "$1" >> "$recycle_log"
  NATIVE_STATE='running|true|false|false|123'
}
: > "$recycle_log"
lifecycle_tick
[ "$(cat "$recycle_log")" = ci-runner-1 ] || fail 'restarted slot was replaced from a stale batch'
# ---- a tick that cannot continue after a yield ends there -------------------
# Every step of the tick, in order, as it runs. "other" means that another
# process held fleet.lock while the step ran. The lock is a real flock here.
steps="$tmp/steps"
lock="$CRF_RUNDIR/fleet.lock"
holder="$tmp/rival"
unset -f flock sleep
NATIVE_STATE='exited|false|false|false|0'
cmd_recycle() { :; }
step() { if [ -e "$holder" ]; then printf '%s:other ' "$1" >> "$steps"; else printf '%s ' "$1" >> "$steps"; fi; }
crf_storage_pressure_cleanup() { step pressure; }
crf_retired_slot_cleanup() { step retired; }
crf_reap_staged_stores() { step staged; }
crf_runner_image_prune() { step prune; }
replenish_fixed_github_capacity() { step replenish; }
lifecycle_replace() { step "replace-$1"; [ ! -e "$tmp/replace-fails" ]; }
heal_corrupt_layers() { step heal; [ ! -e "$tmp/heal-fails" ]; }
github_reap_stale_registrations() { step reap; }
before='pressure retired staged prune replenish candidates replace-ci-runner-1'
whole="$before replace-ci-runner-2 heal reap "
# The tick holds the lock, as the daemon's tick does.
locked_tick() { ( flock 8; lifecycle_tick ) 8>"$lock"; }
# The pause between slots: another process takes the lock and keeps it for a
# second, so the tick cannot take it back.
# It holds the lock until the test lets it go (release), so the tick cannot
# take it back late. A tick that never gave the lock back fails, not hangs.
release="$tmp/release"
rival_pause() {
  rm -f "$release"
  ( exec 8>"$lock"; flock -w 5 8 || exit 0; : > "$holder"
    for _ in $(seq 1000); do [ -e "$release" ] && break; command sleep 0.01; done; rm -f "$holder" ) &
  for _ in $(seq 500); do [ -e "$holder" ] && return 0; command sleep 0.01; done
  fail 'the tick kept the lock in its pause'
}
reset_tick() {
  : > "$release"; while [ -e "$holder" ]; do command sleep 0.05; done
  : > "$steps"; rm -f "$tmp/replace-fails" "$tmp/heal-fails"
  provider_call() { step candidates; printf 'ci-runner-1\nci-runner-2\n'; }
  reload_locked_snapshot() { :; }
  runner_starts_allowed() { :; }
  sleep() { :; }
}
# With the lock kept, the tick runs the same steps in the same order as before,
# also when a replacement fails or heal fails.
reset_tick
locked_tick || fail 'a whole tick failed'
[ "$(cat "$steps")" = "$whole" ] || fail "a tick that keeps the lock changed its steps: $(cat "$steps")"
tick_line() { grep 'op=lifecycle-tick' "$CRF_RUNDIR/timing.log" | tail -1; }
[[ "$(tick_line)" == *' replace_ms='*' yield_ms='*' replace_ms='*' heal_layers_ms='* ]] \
  || fail "a whole tick lost a timing step: $(tick_line)"
reset_tick; touch "$tmp/replace-fails"
if locked_tick 2>/dev/null; then fail 'a failed replacement reported success'; fi
[ "$(cat "$steps")" = "$whole" ] || fail "a failed replacement changed the steps: $(cat "$steps")"
reset_tick; touch "$tmp/heal-fails"
locked_tick 2>/dev/null || fail 'a failed heal failed the tick'
[ "$(cat "$steps")" = "$whole" ] || fail "a failed heal changed the steps: $(cat "$steps")"
# No candidates: heal and reap still run.
reset_tick
provider_call() { step candidates; }
locked_tick || fail 'a tick with no candidates failed'
[ "$(cat "$steps")" = 'pressure retired staged prune replenish candidates heal reap ' ] \
  || fail "a tick with no candidates changed its steps: $(cat "$steps")"
# One slot never pauses, so a tick with one candidate always runs to its end.
reset_tick
provider_call() { step candidates; printf 'ci-runner-1\n'; }
locked_tick || fail 'a one-slot tick failed'
[ "$(cat "$steps")" = "$before heal reap " ] || fail "a one-slot tick changed its steps: $(cat "$steps")"
# Someone else takes the lock in the pause: the tick ends. No heal, no reap and
# no other step runs while that process holds the lock.
reset_tick; sleep() { rival_pause; }
locked_tick || fail 'a tick that lost the lock failed'
[ "$(cat "$steps")" = "$before " ] || fail "the tick went on after it lost the lock: $(cat "$steps")"
# Its timing line ends at the last replacement: the failed pause and the skipped
# steps are not timed.
[[ "$(tick_line)" =~ \ replace_ms=[0-9]+$ ]] || fail "a lost pause changed the timing line: $(tick_line)"
# A failed replacement before the loss is still reported.
reset_tick; sleep() { rival_pause; }; touch "$tmp/replace-fails"
if locked_tick 2>/dev/null; then fail 'a lost lock hid a failed replacement'; fi
[ "$(cat "$steps")" = "$before " ] || fail "the tick went on after it lost the lock: $(cat "$steps")"
# Settings that cannot be reloaded, or refused starts, end the tick as well.
reset_tick
reload_locked_snapshot() { return 1; }
locked_tick || fail 'a failed reload in the pause reported failure'
[ "$(cat "$steps")" = "$before " ] || fail "the tick went on after a failed reload: $(cat "$steps")"
reset_tick
runner_starts_allowed() { [ "$(grep -c 'replace-ci-runner-1' "$steps" || true)" = 0 ]; }
locked_tick || fail 'refused starts in the pause reported failure'
[ "$(cat "$steps")" = "$before " ] || fail "the tick went on after starts were refused: $(cat "$steps")"
reset_tick; unset -f sleep
echo 'lifecycle-enforcement: OK — positively exited immutable owners only'
