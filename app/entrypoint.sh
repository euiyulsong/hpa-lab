#!/bin/sh
# Container entrypoint. Records container start time (for startup measurement),
# resets the Prometheus multiprocess dir, then starts uvicorn with WORKERS processes.
set -e
export START_TS="$(date +%s.%N)"
export PROMETHEUS_MULTIPROC_DIR="${PROMETHEUS_MULTIPROC_DIR:-/tmp/prom}"
rm -rf "$PROMETHEUS_MULTIPROC_DIR" && mkdir -p "$PROMETHEUS_MULTIPROC_DIR"
exec uvicorn main:app --host 0.0.0.0 --port 8000 --workers "${WORKERS:-5}" --no-access-log
