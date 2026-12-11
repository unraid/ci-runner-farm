#!/usr/bin/env bash
# The containerized controller runs the engine with CRF_FIREWALL=unmanaged because
# it cannot change host firewall rules. Off and isolate must not touch iptables;
# strict must be refused rather than run unrestricted.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export CRF_CFGDIR="$tmp/config" CRF_RUNDIR="$tmp/run" CRF_SOURCE_ONLY=1 CRF_FIREWALL=unmanaged
mkdir -p "$CRF_CFGDIR" "$CRF_RUNDIR"
# shellcheck source=/dev/null
source src/usr/local/emhttp/plugins/ci-runner-farm/include/runner-farm.sh

fail() { printf 'FIREWALL UNMANAGED FAIL: %s\n' "$*" >&2; exit 1; }
iptables() { echo "iptables $*" >>"$tmp/iptables.log"; return 4; }
managed_names() { return 0; }
validate_artifact_endpoint() { return 0; }

for mode in off isolate; do
  export NETWORK_ISOLATION=$mode
  firewall_clear || fail "clear failed in $mode"
  firewall_apply || fail "apply failed in $mode"
  firewall_prepare_replacement || fail "prepare failed in $mode"
done
[ ! -e "$tmp/iptables.log" ] || fail "iptables was called: $(cat "$tmp/iptables.log")"

export NETWORK_ISOLATION=strict
if firewall_apply 2>"$tmp/err"; then fail "strict apply succeeded"; fi
grep -q "strict isolation needs host firewall access" "$tmp/err" || fail "strict apply message: $(cat "$tmp/err")"
if firewall_prepare_replacement 2>/dev/null; then fail "strict replacement succeeded"; fi
[ ! -e "$tmp/iptables.log" ] || fail "iptables was called in strict mode"

driver=bridge; owner=1
timeout() {
  [ "$1" = --kill-after=1 ] && [ "$2" = 5 ] || fail "unbounded network observation"
  shift 2
  "$@"
}
docker() {
  [ "$1" = network ] && [ "$2" = inspect ] || fail "unexpected Docker action $*"
  case "$3" in
    --format) printf '%s|%s\n' "$driver" "$owner" ;;
  esac
}
NETWORK_ISOLATION=isolate
ensure_network || fail "owned bridge refused"
driver=host
if ensure_network 2>"$tmp/network-error"; then fail "owned host network admitted"; fi
grep -q "requires an owned Docker bridge" "$tmp/network-error"
driver=bridge; owner=""
if ensure_network 2>"$tmp/network-error"; then fail "unowned bridge admitted"; fi
runner_starts_allowed() { return 0; }
crf_storage_start_admit() { return 0; }
clear_dangling_endpoint() { fail "unowned bridge reached endpoint inspection"; }
if run_owned_github_container 1 2>"$tmp/network-error"; then fail "refill admitted an unowned bridge"; fi
grep -q "requires an owned Docker bridge" "$tmp/network-error"
echo "firewall-unmanaged: ok"
