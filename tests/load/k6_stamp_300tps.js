import { check } from 'k6';
import exec from 'k6/execution';
import { Counter, Rate, Trend } from 'k6/metrics';
import { runId, wallet, write } from './ledger_http.js';

const earnLatency = new Trend('loyalty_earn_duration_ms', true);
const redeemLatency = new Trend('loyalty_redeem_duration_ms', true);
const balanceLatency = new Trend('loyalty_balance_duration_ms', true);
const errors = new Rate('loyalty_unexpected_error_rate');
const writes = new Counter('loyalty_committed_writes');
const prefix = `bench-stamp-${runId}`;
const seconds = Number(__ENV.LOAD_DURATION_SECONDS || 900);
const rate = Number(__ENV.LOAD_WRITE_RATE || 300);
const walletCount = 256;
if (!Number.isSafeInteger(seconds) || seconds < 2 || !Number.isSafeInteger(rate) || rate < 1
    || !Number.isSafeInteger(rate * seconds)) {
  throw new Error('LOAD_DURATION_SECONDS must be at least 2, LOAD_WRITE_RATE positive, and both safe integers');
}

export const options = {
  setupTimeout: '4m',
  scenarios: {
    stamp_writes: {
      executor: 'constant-arrival-rate',
      rate,
      timeUnit: '1s',
      duration: `${seconds}s`,
      gracefulStop: '1s',
      preAllocatedVUs: Math.ceil(rate * 0.4),
      maxVUs: Math.max(20, rate)
    }
  },
  thresholds: {
    loyalty_earn_duration_ms: ['p(95)<=80', 'p(99)<=150'],
    loyalty_redeem_duration_ms: ['p(95)<=120', 'p(99)<=220'],
    loyalty_balance_duration_ms: ['p(95)<=25', 'p(99)<=50'],
    loyalty_unexpected_error_rate: ['rate<0.0005'],
    dropped_iterations: ['count==0'],
    loyalty_committed_writes: [`count==${rate * seconds}`]
  }
};

export function setup() {
  const expires = Math.floor(Date.now() / 1000) + 86400;
  for (let i = 0; i < walletCount; i++) {
    const id = `${prefix}-seed-${i}`;
    const result = write('earns', id, { wallet_id: `${prefix}-${i}`, lot_id: id, points: 1000000, expires_epoch: expires });
    if (result.status !== 200 || result.json('idempotent_replay') !== false) {
      throw new Error(`Seed ${i} failed (${result.status}); use a fresh load ID in the test tenant`);
    }
  }
  return { expires };
}

export default function ({ expires }) {
  const iteration = exec.scenario.iterationInTest;
  if (iteration >= rate * seconds) return;
  const walletId = `${prefix}-${Math.floor(iteration / 2) % walletCount}`;
  const id = `${prefix}-live-${iteration}`;
  const isEarn = iteration % 2 === 0;
  const result = isEarn
    ? write('earns', id, { wallet_id: walletId, lot_id: id, points: 200, expires_epoch: expires })
    : write('redemptions', id, { wallet_id: walletId, points: 100 });
  (isEarn ? earnLatency : redeemLatency).add(result.timings.duration);
  const committed = check(result, {
    'a new mutation committed': (res) => res.status === 200 && res.json('idempotent_replay') === false
      && Number.isSafeInteger(res.json('available_balance')) && res.json('available_balance') >= 0
  });
  if (committed) writes.add(1);
  errors.add(!committed);

  if (!isEarn) {
    const response = wallet(walletId);
    balanceLatency.add(response.timings.duration);
    errors.add(!check(response, {
      'balance loaded from real API': (res) => res.status === 200
        && res.json('wallet.wallet_id') === walletId
        && Number.isSafeInteger(res.json('wallet.available_balance')) && res.json('wallet.available_balance') >= 0
    }));
  }
}
