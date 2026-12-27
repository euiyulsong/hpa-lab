#!/usr/bin/env bash
# Measure wall-clock time from `docker run` to first HTTP 200 on /healthz,
# for a given WORKERS value. Usage: local_startup.sh <workers> <repeats>
set -euo pipefail
W=$1; N=${2:-5}; IMG=${IMG:-hpa-lab-app:v1}
for i in $(seq 1 "$N"); do
  name="startup-w$W-$i"
  docker rm -f "$name" >/dev/null 2>&1 || true
  t0=$(date +%s.%N)
  docker run -d --name "$name" -e WORKERS="$W" -p 0:8000 "$IMG" >/dev/null
  port=$(docker port "$name" 8000 | head -1 | sed 's/.*://')
  until curl -sf "http://127.0.0.1:$port/healthz" >/dev/null 2>&1; do sleep 0.02; done
  t1=$(date +%s.%N)
  printf "workers=%s run=%s ready_s=%.3f\n" "$W" "$i" "$(python3 -c "print($t1-$t0)")"
  docker rm -f "$name" >/dev/null
done
