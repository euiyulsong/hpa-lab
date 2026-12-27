#!/usr/bin/env bash
# Render a manifest template by replacing __KEY__ placeholders from env vars.
# Usage: KEY=val ... render.sh <template.yaml>
set -euo pipefail
# '&' in the replacement means "matched text" for sed, so escape it in PATH_QS.
PQS=${PATH_QS:-/cpu?ms=20}; PQS=${PQS//&/\\&}
sed -e "s|__REPLICAS__|${REPLICAS:-1}|g" \
    -e "s|__WORKERS__|${WORKERS:-5}|g" \
    -e "s|__CPU_REQ__|${CPU_REQ:-500m}|g" \
    -e "s|__CPU_LIM__|${CPU_LIM:-1}|g" \
    -e "s|__MEM_REQ__|${MEM_REQ:-512Mi}|g" \
    -e "s|__MEM_LIM__|${MEM_LIM:-1Gi}|g" \
    -e "s|__MIN_REPLICAS__|${MIN_REPLICAS:-1}|g" \
    -e "s|__MEM_TARGET__|${MEM_TARGET:-70}|g" \
    -e "s|__RPS_TARGET__|${RPS_TARGET:-20}|g" \
    -e "s|__SCENARIO__|${SCENARIO:-x}|g" \
    -e "s|__PROFILE__|${PROFILE:-ramp}|g" \
    -e "s|__MAX_VUS__|${MAX_VUS:-1000}|g" \
    -e "s|__PATH_QS__|$PQS|g" "$1"
