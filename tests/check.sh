#!/usr/bin/env bash
# Full repository check used by GitHub Actions and the containerized local runner.
set -euo pipefail
cd "$(dirname "$0")/.."

RUNTIME="src/usr/local/emhttp/plugins/ci-runner-farm"

echo "== Shell syntax =="
while IFS= read -r file; do
  echo "bash -n $file"
  bash -n "$file"
done < <(find . -path './.git' -prune -o -type f -name '*.sh' -print | sort)
while IFS= read -r file; do
  case "$(head -1 "$file" 2>/dev/null)" in
    '#!'*sh*) echo "bash -n $file"; bash -n "$file" ;;
  esac
done < <(find "$RUNTIME/event" "$RUNTIME/nchan" -type f -print | sort)

echo "== PHP syntax =="
command -v php >/dev/null 2>&1 || {
  echo "php is required; run ./tests/run-linux-checks.sh for the bundled Linux environment" >&2
  exit 1
}
while IFS= read -r file; do
  grep -q '<?php' "$file" || continue
  echo "php -l $file"
  php -l "$file" >/dev/null
done < <(find "$RUNTIME" -type f \( -name '*.php' -o -name '*.page' \) -print | sort)

php tests/page-template-syntax.php "$RUNTIME"

echo "== Contracts and package =="
bash tests/config-parity.sh
bash tests/controller-entrypoint.sh
bash tests/firewall-unmanaged.sh
bash tests/image-validation.sh
bash tests/boot-log.sh
bash tests/editorconfig.sh
bash tests/runner-pools.sh
bash tests/autoscale-queue.sh
bash tests/github-repo-demand.sh
bash tests/imageupdate-drift.sh
bash tests/github-liveness.sh
bash tests/github-drain.sh
bash tests/legacy-graceful-stop.sh
bash tests/runner-registration.sh
bash tests/github-rate-budget.sh
bash tests/github-app-auth.sh
bash tests/lifecycle-enforcement.sh
bash tests/lifecycle-events.sh
bash tests/runner-recommendations.sh
bash tests/runner-history.sh
bash tests/recommendations-engine.sh
bash tests/recommendation-boundaries.sh
bash tests/recommendation-history-integration.sh
bash tests/nightly-channel.sh
python3 tests/test-nightly-migration.py
bash tests/pool-runtime.sh
bash tests/runner-only.sh
bash tests/runner-pool-growth.sh
bash tests/removed-pool.sh
bash tests/runner-network-endpoint.sh
bash tests/runner-dns.sh
bash tests/cold-image-auth.sh
bash tests/numeric-config.sh
bash tests/safe-paths.sh
bash tests/provider-contract.sh
bash tests/exec-csrf.sh
bash tests/secret-write.sh
bash tests/utf8-safety.sh
bash tests/log-redaction.sh
bash tests/provider-mocks.sh
bash tests/cpu-pinning.sh
bash tests/growth-backpressure.sh
bash tests/phase-timing.sh
bash tests/store-purge.sh
bash tests/fresh-workspace.sh
bash tests/pooled-podman-storage.sh
bash tests/storage-start-pressure.sh
bash tests/retired-docker-cache.sh
bash tests/completed-docker-cache.sh
bash tests/job-docker-cache.sh
bash tests/job-cache-pressure.sh
bash tests/job-docker-prune.sh
bash tests/docker-store-budget.sh
bash tests/retired-slot-cleanup.sh
bash tests/runner-image-prune.sh
bash tests/job-workspace-pressure.sh
bash tests/pnpm-cache.sh
bash tests/pnpm-recovery.sh
bash tests/blob-cache.sh
bash tests/playwright-cache.sh
bash tests/lease-selfheal.sh
bash tests/layer-integrity.sh
bash tests/ownership-safety.sh
bash tests/temp-safety.sh
bash tests/resource-ownership.sh
bash tests/gitlab-policy.sh
bash tests/firewall-transition.sh
bash tests/firewall-forward-order.sh
bash tests/deploy-uninstall-safety.sh
bash tests/install-dev-safety.sh
bash tests/release-guard.sh
bash tests/package-contents.sh
bash tests/xml-escape.sh
bash tests/dev-package.sh

echo "All repository checks passed."
