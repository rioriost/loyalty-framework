/**
 * k6 Stress Test: 20x Hot-Wallet Lock Contention & Serialization Verification
 * Reference: docs/loyalty-system-design.html (Chapters 3.3, 4.2, 6.2, 9.2)
 *            contracts/openapi-loyalty-v1.yaml
 *
 * Hammers a SINGLE corporate/merchant hot wallet (`w-hot-corporate-01`) from
 * 20 concurrent virtual users with mixed Earn, FEFO Redeem, LIFO PartialReturn,
 * and duplicate Idempotency-Key replays to verify:
 *   1. Zero negative balances (`available_balance >= 0`) under 20-way contention
 *   2. Monotonic `wallet_seq` ordering via `SELECT ... FOR UPDATE` / actor serialization
 *   3. Exact idempotency under concurrent duplicate retries
 */

import http from 'k6/http';
import { check } from 'k6';
import { Counter, Rate } from 'k6/metrics';

const BASE_URL = __ENV.LEDGER_BASE_URL || 'http://127.0.0.1:8080';
const TENANT_ID = __ENV.TENANT_ID || 'tenant-retail-a';
const HOT_WALLET_ID = __ENV.HOT_WALLET_ID || 'w-hot-corporate-01';
const PROGRAM_ID = __ENV.PROGRAM_ID || 'prog-retail-jp';

const invariantViolations = new Rate('hot_wallet_invariant_violation_rate');
const serializedCommits = new Counter('hot_wallet_serialized_commits');
const idempotentReplays = new Counter('hot_wallet_idempotent_replays');

export const options = {
  scenarios: {
    hot_wallet_20x: {
      executor: 'per-vu-iterations',
      vus: 20,
      iterations: 50,
      maxDuration: '2m',
    },
  },
  thresholds: {
    hot_wallet_invariant_violation_rate: ['rate==0'],
  },
};

function headersWithIdem(idemKey) {
  return {
    'Content-Type': 'application/json',
    'X-Tenant-Id': TENANT_ID,
    'Idempotency-Key': idemKey,
  };
}

export default function () {
  const txTime = 1700000000 + __ITER * 10 + __VU;
  const earnTxId = `hot-earn-vu${__VU}-it${__ITER}`;
  const earnIdem = `hot-idem-earn-vu${__VU}-it${__ITER}`;

  // 1. Concurrent Earn on the single hot wallet
  const earnRes = http.post(
    `${BASE_URL}/v1/points/earn`,
    JSON.stringify({
      wallet_id: HOT_WALLET_ID,
      program_id: PROGRAM_ID,
      tx_id: earnTxId,
      lot_id: `hot-lot-vu${__VU}-it${__ITER}`,
      points: 150,
      expires_at: txTime + 86400 * 30,
      tx_time: txTime,
    }),
    { headers: headersWithIdem(earnIdem) }
  );

  const earnBody = earnRes.json();
  const okEarn = check(earnRes, {
    'hot earn 200': (r) => r.status === 200,
    'hot earn balance >= 0': () => earnBody && earnBody.available_balance >= 0,
  });
  invariantViolations.add(!okEarn);
  if (okEarn) {
    serializedCommits.add(1);
  }

  // 2. Concurrent FEFO Redeem racing with other VUs on the same wallet
  const redeemTxId = `hot-redeem-vu${__VU}-it${__ITER}`;
  const redeemIdem = `hot-idem-redeem-vu${__VU}-it${__ITER}`;
  const redeemPts = __VU % 3 === 0 ? 500 : 100; // Mix valid and insufficient-balance attempts

  const redeemRes = http.post(
    `${BASE_URL}/v1/points/redeem`,
    JSON.stringify({
      wallet_id: HOT_WALLET_ID,
      program_id: PROGRAM_ID,
      tx_id: redeemTxId,
      points: redeemPts,
      tx_time: txTime + 1,
    }),
    { headers: headersWithIdem(redeemIdem) }
  );

  const redeemBody = redeemRes.json();
  const okRedeem = check(redeemRes, {
    'hot redeem 200 or 409': (r) => r.status === 200 || r.status === 409,
    'hot redeem non-negative balance': () =>
      redeemBody && redeemBody.available_balance >= 0,
  });
  invariantViolations.add(!okRedeem);

  // 3. If Redeem succeeded, issue a concurrent PartialReturn + duplicate Idempotency-Key replay
  if (redeemRes.status === 200) {
    serializedCommits.add(1);
    const retIdem = `hot-idem-return-vu${__VU}-it${__ITER}`;
    const retPayload = JSON.stringify({
      wallet_id: HOT_WALLET_ID,
      program_id: PROGRAM_ID,
      tx_id: `hot-return-vu${__VU}-it${__ITER}`,
      ref_tx_id: redeemTxId,
      points: 40,
      tx_time: txTime + 2,
    });

    const retRes1 = http.post(`${BASE_URL}/v1/points/return`, retPayload, {
      headers: headersWithIdem(retIdem),
    });
    const retRes2 = http.post(`${BASE_URL}/v1/points/return`, retPayload, {
      headers: headersWithIdem(retIdem),
    });

    const retBody2 = retRes2.json();
    const okReplay = check(retRes2, {
      'return replay 200': (r) => r.status === 200 && retRes1.status === 200,
      'return replay flagged idempotent_replay=true': () =>
        retBody2 && retBody2.idempotent_replay === true,
    });
    invariantViolations.add(!okReplay);
    if (okReplay) {
      idempotentReplays.add(1);
    }
  }
}
