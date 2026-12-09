#!/bin/sh
# Adds Core's broker parent label to every container the engine creates, so
# Core attributes the runners to this plugin's controller workload. All other
# docker commands pass through unchanged.
real="${CRF_REAL_DOCKER:-/usr/local/libexec/ci-runner-farm/docker}"
label="${CRF_CONTAINER_PARENT_LABEL:-}"
case "${1:-}${2:+ $2}" in
  run*|create*|"container run"*|"container create"*)
    # Fail closed: Core requires the label on every child container.
    [ -n "$label" ] || { echo "docker wrapper: CRF_CONTAINER_PARENT_LABEL is not set" >&2; exit 125; } ;;
esac
case "${1:-}" in
  run|create)
    sub="$1"; shift
    exec "$real" "$sub" --label "$label" "$@" ;;
  container)
    case "${2:-}" in
      run|create)
        sub="$2"; shift 2
        exec "$real" container "$sub" --label "$label" "$@" ;;
    esac ;;
esac
exec "$real" "$@"
