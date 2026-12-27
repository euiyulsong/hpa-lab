#!/usr/bin/env bash
# Stress comparison: 500 rps peak (beyond 8 pods' capacity). Same pod spec for all.
#   g-stress-fixed-8     : no autoscaler, 8 replicas
#   h-stress-cpu-hpa-min8: CPU HPA, minReplicas=8, maxReplicas=10
#   i-stress-cpu-hpa-min1: CPU HPA, minReplicas=1, maxReplicas=10 (reference, cold start)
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
step g-stress-fixed-8       SCALER=none REPLICAS=8 PROFILE=stress MAX_VUS=5000 PATH_QS='/cpu?ms=20'
step h-stress-cpu-hpa-min8  SCALER=hpa-cpu MIN_REPLICAS=8 REPLICAS=8 PROFILE=stress MAX_VUS=5000 PATH_QS='/cpu?ms=20'
step i-stress-cpu-hpa-min1  SCALER=hpa-cpu MIN_REPLICAS=1 REPLICAS=1 PROFILE=stress MAX_VUS=5000 PATH_QS='/cpu?ms=20'
echo "ALL DONE $(date +%T)"
