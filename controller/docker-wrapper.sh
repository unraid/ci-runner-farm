#!/bin/sh
# Adds Core's broker parent label to every container the engine creates, so
# Core attributes the runners to this plugin's controller workload. All other
# docker commands pass through unchanged.
real="${CRF_REAL_DOCKER:-/usr/local/libexec/ci-runner-farm/docker}"
label="${CRF_CONTAINER_PARENT_LABEL:-}"
cache_root="${CRF_BOUND_CACHE_ROOT:-}"
control_dir="${CRF_CONTROL_DIR:-}"
case "${1:-}${2:+ $2}" in
  run|run\ *|create|create\ *|start|start\ *|container\ run|container\ create|container\ start)
    if [ -n "$control_dir" ] && { [ -e "$control_dir/request" ] || [ -L "$control_dir/request" ]; }; then
      echo "docker wrapper: Stop is active; runner creation and restart are paused" >&2
      exit 125
    fi ;;
esac
case "${1:-}${2:+ $2}" in
  run*|create*|"container run"*|"container create"*)
    # Fail closed: Core requires the label on every child container.
    [ -n "$label" ] || { echo "docker wrapper: CRF_CONTAINER_PARENT_LABEL is not set" >&2; exit 125; }
    [ -n "$cache_root" ] || { echo "docker wrapper: CRF_BOUND_CACHE_ROOT is not set" >&2; exit 125; } ;;
esac
case "${1:-}" in
  run|create)
    sub="$1"; shift
    exec "$real" "$sub" --label "$label" --label "net.unraid.ci-runner-farm.cache-root=$cache_root" "$@" ;;
  container)
    case "${2:-}" in
      run|create)
        sub="$2"; shift 2
        exec "$real" container "$sub" --label "$label" --label "net.unraid.ci-runner-farm.cache-root=$cache_root" "$@" ;;
    esac ;;
esac
exec "$real" "$@"
