#!/usr/bin/env bash
# Fair comparison: identical start capacity (8 ready pods), identical ramp load and pod spec.
#   e-fixed-8   : no autoscaler, 8 replicas
#   f-cpu-hpa-min8 : CPU HPA with minReplicas=8, maxReplicas=10
set -uo pipefail
cd "$(dirname "$0")/.."
export WORKERS=5
step() {
  local name=$1; shift
  echo "=== $(date +%T) $name"
  (
    for kv in "$@"; do export "$kv"; done
    export NAME="$name"
    exec scripts/run_scenario.sh
  ) > "results/logs/$name.log" 2>&1
  echo "    exit=$?"
}
step e-fixed-8       SCALER=none REPLICAS=8 PROFILE=ramp PATH_QS='/cpu?ms=20'
step f-cpu-hpa-min8  SCALER=hpa-cpu MIN_REPLICAS=8 REPLICAS=8 PROFILE=ramp PATH_QS='/cpu?ms=20'
echo "ALL DONE $(date +%T)"
