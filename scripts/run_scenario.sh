#!/usr/bin/env bash
# Run one experiment end to end and save raw data under results/<NAME>/.
#   NAME=... SCALER=<none|hpa-cpu|hpa-mem|keda|hpa-prom> PROFILE=ramp|mem|fixed PATH_QS='/cpu?ms=20'
#   plus app knobs: WORKERS REPLICAS CPU_REQ CPU_LIM MEM_REQ MEM_LIM (see render.sh)
set -euo pipefail
cd "$(dirname "$0")/.."
CTX=kind-ops-lab
K="kubectl --context $CTX -n lab"
OUT=results/$NAME
mkdir -p "$OUT"
export SCENARIO="$NAME"
SCALER=${SCALER:-none}

cleanup() {
  if [ -n "${SAMPLER:-}" ]; then kill "$SAMPLER" 2>/dev/null || true; fi
  $K delete job "k6-$NAME" --ignore-not-found >/dev/null
  case "$SCALER" in
    hpa-*)  $K delete hpa fastapi --ignore-not-found >/dev/null ;;
    keda)   $K delete scaledobject fastapi --ignore-not-found >/dev/null ;;
  esac
  $K delete deploy fastapi --ignore-not-found >/dev/null
}
trap cleanup EXIT

# Start from a clean slate so every scenario begins with the same single pod.
cleanup
$K delete servicemonitor fastapi --ignore-not-found >/dev/null 2>&1 || true
kubectl --context $CTX get ns lab >/dev/null
$K apply -f <(scripts/render.sh k8s/app.yaml) >/dev/null
$K apply -f k8s/servicemonitor.yaml >/dev/null
case "$SCALER" in
  hpa-cpu)  scripts/render.sh k8s/hpa-cpu.yaml  | $K apply -f - >/dev/null ;;
  hpa-mem)  scripts/render.sh k8s/hpa-mem.yaml  | $K apply -f - >/dev/null ;;
  hpa-prom) scripts/render.sh k8s/hpa-prom-adapter.yaml | $K apply -f - >/dev/null ;;
  keda)     scripts/render.sh k8s/keda-scaledobject.yaml | $K apply -f - >/dev/null ;;
esac
$K rollout status deploy/fastapi --timeout=300s >/dev/null
sleep 20   # let HPA/KEDA settle at minReplicas and metrics pipeline warm up

# Sampler: replicas (spec/ready) and pod CPU/mem every 2s.
echo "epoch,spec,ready,cpu_m,mem_mi" > "$OUT/timeline.csv"
(
  set +e  # sampler must survive transient kubectl/top errors (pipefail would otherwise kill it)
  while true; do
    ts=$(date +%s)
    read -r spec ready < <($K get deploy fastapi -o jsonpath="{.spec.replicas} {.status.readyReplicas}" 2>/dev/null || echo "0 0") || true
    top=$($K top pods -l app=fastapi --no-headers 2>/dev/null | awk '{c+=$2+0; m+=$3+0} END{printf "%d,%d", c, m}')
    echo "$ts,${spec:-0},${ready:-0},${top:-0,0}" >> "$OUT/timeline.csv"
    sleep 2
  done
) &
SAMPLER=$!

T_LOAD=$(date +%s)
$K delete job "k6-$NAME" --ignore-not-found >/dev/null
# Always sync the k6 script from the repo (the ConfigMap is not refreshed by install).
$K create configmap k6-script --from-file=load.js=loadtest/load.js --dry-run=client -o yaml | $K apply -f - >/dev/null
scripts/render.sh k8s/loadtest-job.yaml | $K apply -f - >/dev/null
# Poll until the Job finishes or fails (kubectl wait on "complete" would block on a failed Job).
for _ in $(seq 1 360); do
  st=$($K get job "k6-$NAME" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null || echo "/")
  case "$st" in 1/*) break ;; */1|*/[1-9]*) echo "k6 job failed"; break ;; esac
  sleep 5
done
$K logs "job/k6-$NAME" | grep SUMMARY_JSON | sed 's/^SUMMARY_JSON //' > "$OUT/k6_summary.json" || true
echo "$T_LOAD" > "$OUT/t_load.txt"
sleep 5
kill "$SAMPLER" 2>/dev/null || true

# Pod lifecycle: create -> Ready per pod, and per-worker in-app ready time from logs.
$K get pods -l app=fastapi -o json > "$OUT/pods.json"
for p in $($K get pods -l app=fastapi -o name); do
  $K logs "$p" 2>/dev/null | grep "worker pid" | sed "s|^|${p#pod/} |" || true
done > "$OUT/worker_logs.txt"
echo "done: $OUT"
cat "$OUT/k6_summary.json" 2>/dev/null || echo "(no k6 summary)"
