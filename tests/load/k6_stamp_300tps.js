/**
 * k6 Load Test: Deployment Stamp Sustained 300 TPS / Peak 1,000 TPS SLO Verification
 * Reference: docs/loyalty-system-design.html (Chapters 1.4, 2.3, 6.2, 9.2)
 *            contracts/openapi-loyalty-v1.yaml
 *
 * Verifies:
 *   - Earn API (`POST /v1/points/earn`):       p95 <= 80ms,  p99 <= 150ms
 *   - Redeem FEFO (`POST /v1/points/redeem`):  p95 <= 120ms, p99 <= 220ms
 *   - Balance Inquiry (`GET /v1/wallets/{id}/balance`): p95 <= 25ms, p99 <= 50ms
 *   - 128-Way Campaign Budget Shard contention under burst traffic
 */

import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter, Rate, Trend } from 'k6/metrics';

const earnLatency = new Trend('loyalty_earn_duration_ms', true);
const redeemLatency = new Trend('loyalty_redeem_duration_ms', true);
const balanceLatency = new Trend('loyalty_balance_duration_ms', true);
const ledgerErrors = new Rate('loyalty_unexpected_error_rate');
const fefoRedeemCount = new Counter('loyalty_fefo_redeem_total');

const BASE_URL = __ENV.LEDGER_BASE_URL || 'http://127.0.0.1:8080';
const TENANT_ID = __ENV.TENANT_ID || 'tenant-retail-a';
const PROGRAM_ID = __ENV.PROGRAM_ID || 'prog-retail-jp';
const CAMPAIGN_ID = __ENV.CAMPAIGN_ID || 'camp-golden-week-128shard';

export const options = {
  scenarios: {
    sustained_300tps: {
      executor: 'ramping-arrival-rate',
      startRate: 100,
      timeUnit: '1s',
      preAllocatedVUs: 60,
      maxVUs: 250,
      stages: [
        { target: 300, duration: '1m' },  // Ramp to sustained 300 TPS per Stamp
        { target: 300, duration: '3m' },  // Hold sustained 300 TPS
        { target: 1000, duration: '30s' }, // Burst to 1,000 TPS campaign peak
        { target: 300, duration: '1m' },  // Recover to 300 TPS
      ],
    },
  },
  thresholds: {
    loyalty_earn_duration_ms: ['p(95)<80', 'p(99)<150'],
    loyalty_redeem_duration_ms: ['p(95)<120', 'p(99)<220'],
    loyalty_balance_duration_ms: ['p(95)<25', 'p(99)<50'],
    loyalty_unexpected_error_rate: ['rate<0.0005'],
  },
};

function buildHeaders(idemKey) {
  const headers = {
    'Content-Type': 'application/json',
    'X-Tenant-Id': TENANT_ID,
  };
  if (idemKey) {
    headers['Idempotency-Key'] = idemKey;
  }
  return headers;
}

export default function () {
  const walletIdx = (__VU * 1000 + (__ITER % 500)) % 10000;
  const walletId = `w-stamp-${walletIdx}`;
  const nowEpoch = Math.floor(Date.now() / 1000);
  const expiresAt = nowEpoch + 365 * 86400;

  // 1. Earn points (with 128-way sharded campaign budget)
  const earnIdem = `k6-earn-${__VU}-${__ITER}`;
  const earnPayload = JSON.stringify({
    wallet_id: walletId,
    program_id: PROGRAM_ID,
    tx_id: `tx-earn-${__VU}-${__ITER}`,
    lot_id: `lot-${__VU}-${__ITER}`,
    points: 200,
    expires_at: expiresAt,
    tx_time: nowEpoch,
    campaign_id: CAMPAIGN_ID,
  });

  const earnRes = http.post(`${BASE_URL}/v1/points/earn`, earnPayload, {
    headers: buildHeaders(earnIdem),
  });
  earnLatency.add(earnRes.timings.duration);

  const earnOk = check(earnRes, {
    'earn status is 200': (r) => r.status === 200,
    'earn available_balance >= 0': (r) => {
      const body = r.json();
      return body && body.available_balance >= 0 && body.wallet_seq >= 1;
    },
  });
  ledgerErrors.add(!earnOk);

  // 2. Redeem points via FEFO (every 2nd iteration)
  if (__ITER % 2 === 0) {
    const redeemIdem = `k6-redeem-${__VU}-${__ITER}`;
    const redeemPayload = JSON.stringify({
      wallet_id: walletId,
      program_id: PROGRAM_ID,
      tx_id: `tx-redeem-${__VU}-${__ITER}`,
      points: 100,
      tx_time: nowEpoch + 1,
    });

    const redeemRes = http.post(`${BASE_URL}/v1/points/redeem`, redeemPayload, {
      headers: buildHeaders(redeemIdem),
    });
    redeemLatency.add(redeemRes.timings.duration);
    fefoRedeemCount.add(1);

    const redeemOk = check(redeemRes, {
      'redeem status 200 or 409 INSUFFICIENT_BALANCE': (r) =>
        r.status === 200 || r.status === 409,
      'redeem never produces negative balance': (r) => {
        const body = r.json();
        return body && body.available_balance >= 0;
      },
    });
    ledgerErrors.add(!redeemOk);
  }

  // 3. Balance Inquiry
  const balRes = http.get(`${BASE_URL}/v1/wallets/${walletId}/balance`, {
    headers: buildHeaders(null),
  });
  balanceLatency.add(balRes.timings.duration);

  const balOk = check(balRes, {
    'balance status is 200': (r) => r.status === 200,
    'balance non-negative': (r) => {
      const body = r.json();
      return body && body.available_balance >= 0;
    },
  });
  ledgerErrors.add(!balOk);

  sleep(0.01);
}
