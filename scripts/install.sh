#!/usr/bin/env bash
# Install the lab stack into kind cluster hpa-lab:
#   metrics-server (resource metrics for native HPA), kube-prometheus-stack (Prometheus + Grafana),
#   prometheus-adapter (custom metric for the Grafana-style HPA), KEDA, and the app image.
set -euo pipefail
cd "$(dirname "$0")/.."
CTX=kind-ops-lab
K="kubectl --context $CTX"
H="helm --kube-context $CTX"

helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >/dev/null
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo add kedacore https://kedacore.github.io/charts >/dev/null
helm repo update >/dev/null

# 1) metrics-server (kind kubelets use self-signed certs)
$H upgrade --install metrics-server metrics-server/metrics-server -n kube-system \
  --set 'args={--kubelet-insecure-tls}' --wait

# 2) Prometheus + Grafana. Small footprint, control-plane scrapers disabled (kind doesn't expose them).
$H upgrade --install kps prometheus-community/kube-prometheus-stack -n monitoring --create-namespace \
  -f k8s/kps-values.yaml --wait --timeout 10m

# 3) prometheus-adapter -> custom.metrics.k8s.io
$H upgrade --install prom-adapter prometheus-community/prometheus-adapter -n monitoring \
  -f k8s/prom-adapter-values.yaml --wait

# 4) KEDA
$H upgrade --install keda kedacore/keda -n keda --create-namespace --wait

# 5) Grafana dashboard (picked up by the kps grafana sidecar via label)
$K -n monitoring create configmap hpa-lab-dashboard --from-file=grafana/dashboard.json \
  --dry-run=client -o yaml | $K apply -f -
$K -n monitoring label configmap hpa-lab-dashboard grafana_dashboard=1 --overwrite

# 6) namespace, k6 script, app image
$K create namespace lab --dry-run=client -o yaml | $K apply -f -
$K -n lab create configmap k6-script --from-file=load.js=loadtest/load.js \
  --dry-run=client -o yaml | $K apply -f -
kind load docker-image hpa-lab-app:v1 --name ops-lab
echo "install done"
