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
echo "firewall-unmanaged: ok"
