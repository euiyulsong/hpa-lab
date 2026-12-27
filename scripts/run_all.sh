#!/usr/bin/env bash
# Run every scenario in README order, sequentially (they share the cluster and would interfere).
set -uo pipefail
cd "$(dirname "$0")/.."
export WORKERS=5
step() {  # step <name> <env assignments...>
  local name=$1; shift
  echo "=== $(date +%T) $name"
  # Subshell + export instead of `env` (on this host `env` resolves to ~/.local/bin/env, which does not run its args).
  (
    for kv in "$@"; do export "$kv"; done
    export NAME="$name"
    exec scripts/run_scenario.sh
  ) > "results/$name.log" 2>&1
  echo "    exit=$?"
}
step a-cpu-hpa    SCALER=hpa-cpu  PROFILE=ramp  PATH_QS='/cpu?ms=20'
step b-mem-hpa    SCALER=hpa-mem  MEM_TARGET=70 PROFILE=mem PATH_QS='/mem?mb=16&hold=3'
step c-keda       SCALER=keda     RPS_TARGET=20 PROFILE=ramp PATH_QS='/cpu?ms=20'
step d-prom-hpa   SCALER=hpa-prom RPS_TARGET=20 PROFILE=ramp PATH_QS='/cpu?ms=20'
step w1-1pod-5wrk SCALER=none REPLICAS=1 WORKERS=5 CPU_REQ=1 CPU_LIM=2 PROFILE=fixed PATH_QS='/cpu?ms=20'
step w2-2pod-1wrk SCALER=none REPLICAS=2 WORKERS=1 CPU_REQ=1 CPU_LIM=1 PROFILE=fixed PATH_QS='/cpu?ms=20'
echo "ALL DONE $(date +%T)"
