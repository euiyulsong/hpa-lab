"""HPA lab workload: a FastAPI service with a CPU-bound and a memory-bound endpoint.

Each uvicorn worker is a separate process with its own event loop. CPU work in
an `async def` handler blocks that worker's loop, so one worker == one request
at a time for CPU-bound traffic. That is the property the worker-count
experiment exercises.
"""
import os
import time
import asyncio
import logging

from fastapi import FastAPI, Query, Response
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    CollectorRegistry,
    Counter,
    Histogram,
    generate_latest,
    multiprocess,
)

log = logging.getLogger("hpa-lab")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

# START_TS is exported by the container entrypoint (epoch seconds, float).
START_TS = float(os.environ.get("START_TS", time.time()))

REQS = Counter(
    "http_requests_total", "HTTP requests", ["handler", "status"]
)
LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency in seconds",
    ["handler"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.2, 0.4, 0.8, 1.6, 3.2, 6.4),
)

app = FastAPI(title="hpa-lab")


@app.on_event("startup")
async def _log_ready() -> None:
    # Logged once per worker process; the gap between worker lines is the
    # per-worker init cost, the last line gives "all workers ready".
    log.info("worker pid=%d ready after %.3fs since container start",
             os.getpid(), time.time() - START_TS)


@app.middleware("http")
async def _metrics_mw(request, call_next):
    handler = request.url.path
    t0 = time.perf_counter()
    response = await call_next(request)
    if handler != "/metrics":
        LATENCY.labels(handler=handler).observe(time.perf_counter() - t0)
        REQS.labels(handler=handler, status=str(response.status_code)).inc()
    return response


@app.get("/healthz")
async def healthz() -> dict:
    return {"ok": True, "pid": os.getpid()}


@app.get("/cpu")
async def cpu(ms: float = Query(20.0, ge=0, le=2000)) -> dict:
    """Burn ~ms of CPU on the event loop (blocks this worker)."""
    end = time.perf_counter() + ms / 1000.0
    x = 0
    while time.perf_counter() < end:
        x += sum(range(500))
    return {"ms": ms, "pid": os.getpid()}


@app.get("/mem")
async def mem(mb: int = Query(8, ge=1, le=512), hold: float = Query(1.0, ge=0, le=60)) -> dict:
    """Allocate and touch `mb` MiB, hold it for `hold` seconds, then release."""
    buf = bytearray(mb * 1024 * 1024)
    for i in range(0, len(buf), 4096):  # touch every page so RSS really grows
        buf[i] = 1
    await asyncio.sleep(hold)
    del buf
    return {"mb": mb, "hold": hold, "pid": os.getpid()}


@app.get("/metrics")
def metrics() -> Response:
    # Multiprocess aggregation: every worker writes to PROMETHEUS_MULTIPROC_DIR.
    registry = CollectorRegistry()
    multiprocess.MultiProcessCollector(registry)
    return Response(generate_latest(registry), media_type=CONTENT_TYPE_LATEST)
