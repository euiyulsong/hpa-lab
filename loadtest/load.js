// Open-model load (constant arrival rate) so latency reflects server behaviour,
// not client back-pressure. PROFILE selects the rate schedule.
// PATH_QS is the request path+query, e.g. "/cpu?ms=20" or "/mem?mb=16&hold=3".
import http from 'k6/http';
import { check } from 'k6';

const PROFILES = {
  // ~4 min: warm-up, ramp, plateau, cool-down (scale-in observation).
  ramp: [
    { duration: '30s', target: 10 },
    { duration: '60s', target: 120 },
    { duration: '90s', target: 120 },
    { duration: '60s', target: 10 },
    { duration: '40s', target: 10 },
  ],
  // Memory profile: lower rate, long hold so in-flight memory builds up.
  mem: [
    { duration: '30s', target: 2 },
    { duration: '60s', target: 10 },
    { duration: '90s', target: 10 },
    { duration: '60s', target: 2 },
    { duration: '40s', target: 2 },
  ],
  // Smoke test for validating the script (not used in results).
  smoke: [{ duration: '5s', target: 5 }],
  // Stress: 500 rps peak, beyond what 8 pods of 1 worker-cpu can serve (~50 rps/pod at 20ms).
  stress: [
    { duration: '30s', target: 10 },
    { duration: '60s', target: 500 },
    { duration: '90s', target: 500 },
    { duration: '60s', target: 10 },
    { duration: '40s', target: 10 },
  ],
  // Fixed-rate profile for the worker-vs-replica experiment.
  fixed: [
    { duration: '20s', target: 60 },
    { duration: '120s', target: 60 },
  ],
};

const stages = PROFILES[__ENV.PROFILE || 'ramp'];
const rateOf = (s) => s.target;

export const options = {
  scenarios: {
    open: {
      executor: 'ramping-arrival-rate',
      startRate: 0,
      timeUnit: '1s',
      preAllocatedVUs: 200,
      maxVUs: __ENV.MAX_VUS ? Number(__ENV.MAX_VUS) : 1000,
      stages: stages.map((s) => ({ duration: s.duration, target: rateOf(s) })),
    },
  },
  thresholds: {},
  summaryTrendStats: ['avg', 'min', 'med', 'max', 'p(95)', 'p(99)'],
};

export default function () {
  const r = http.get(`${__ENV.TARGET}${__ENV.PATH_QS}`, { timeout: '30s', tags: { name: 'app' } });
  check(r, { 'status 200': (res) => res.status === 200 });
}

export function handleSummary(data) {
  const m = data.metrics;
  const d = m.http_req_duration.values;
  const out = {
    profile: __ENV.PROFILE,
    path: __ENV.PATH_QS,
    requests: m.http_reqs.values.count,
    rps_avg: +m.http_reqs.values.rate.toFixed(2),
    p50_ms: +d.med.toFixed(1),
    p95_ms: +d['p(95)'].toFixed(1),
    p99_ms: +d['p(99)'].toFixed(1),
    max_ms: +d.max.toFixed(1),
    fail_rate: +(m.http_req_failed.values.rate).toFixed(4),
    dropped_iterations: m.dropped_iterations ? m.dropped_iterations.values.count : 0,
  };
  return { stdout: '\nSUMMARY_JSON ' + JSON.stringify(out) + '\n' };
}
