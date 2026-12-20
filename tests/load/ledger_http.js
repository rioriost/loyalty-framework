import http from 'k6/http';

const origin = __ENV.LEDGER_BASE_URL;
const token = __ENV.LEDGER_BEARER_TOKEN;
const run = __ENV.LOAD_RUN_ID;
if (!origin || !/^https?:\/\/[^/?#]+\/?$/.test(origin) || !token || !run || !/^[A-Za-z0-9_-]{1,40}$/.test(run)) {
  throw new Error('Set LEDGER_BASE_URL, LEDGER_BEARER_TOKEN, and a unique LOAD_RUN_ID (1-40 ASCII letters, digits, _ or -)');
}
export const base = origin.replace(/\/$/, '');
export const runId = run;
const headers = { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' };

export function write(endpoint, id, payload) {
  return http.post(`${base}/v1/${endpoint}`, JSON.stringify({ tx_id: id, ...payload }), {
    headers: { ...headers, 'Idempotency-Key': id },
    redirects: 0,
    timeout: '5s'
  });
}

export function wallet(id) {
  return http.get(`${base}/v1/wallets/${encodeURIComponent(id)}`, { headers, redirects: 0, timeout: '5s' });
}
