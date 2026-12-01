// Nightly load test (nightly.yml, job "load") against the dev server.
// Keep handleSummary(): the nightly report reads /out/k6-summary.json.
//
// Env (set by nightly.yml):
//   API_URL   e.g. https://api-dev.example.com      (required)
//   WEB_URL   e.g. https://dev.example.com          (optional)
//   VUS       peak virtual users (repository variable LOAD_VUS, default 300)
//
// ADD the endpoints that matter: only public GET endpoints here, never a write and
// never a real user's account. Each entry is [name, url].
import http from 'k6/http';
import { check, sleep } from 'k6';

const API = __ENV.API_URL;
const WEB = __ENV.WEB_URL;
const PEAK = Number(__ENV.VUS || 300);

const targets = [
  ['api health', `${API}/api/health`],
  ...(WEB ? [['web home', `${WEB}/`]] : []),
];

export const options = {
  stages: [
    { duration: '1m', target: Math.round(PEAK / 3) }, // warm up
    { duration: '2m', target: PEAK },                 // ramp to the peak
    { duration: '3m', target: PEAK },                 // hold the peak
    { duration: '1m', target: 0 },                    // ramp down
  ],
  thresholds: {
    http_req_duration: ['p(95)<800'], // 95% of requests faster than 800 ms (P95_LIMIT_MS in nightly.yml)
    http_req_failed: ['rate<0.01'],   // less than 1% errors
  },
  summaryTrendStats: ['avg', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

export default function () {
  for (const [name, url] of targets) {
    const res = http.get(url, { tags: { name } });
    check(res, { [`${name}: 2xx`]: (r) => r.status >= 200 && r.status < 300 });
  }
  sleep(1);
}

export function handleSummary(data) {
  const p95 = data.metrics.http_req_duration?.values?.['p(95)'];
  const err = data.metrics.http_req_failed?.values?.rate;
  return {
    '/out/k6-summary.json': JSON.stringify(data),
    stdout: `peak=${PEAK} VUs  p95=${p95?.toFixed(0)}ms  errors=${((err || 0) * 100).toFixed(2)}%\n`,
  };
}
