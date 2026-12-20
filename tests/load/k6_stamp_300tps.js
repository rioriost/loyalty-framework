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
const external = __ENV.LOAD_EXTERNAL_FIXTURE === '1';
const formalEvidence = external && __ENV.LOAD_FORMAL_EVIDENCE === '1';
const fixtureId = __ENV.LOAD_FIXTURE_ID;
const gate = JSON.parse(open('./formal_load.json'));
const seconds = Number(__ENV.LOAD_DURATION_SECONDS || gate.duration_seconds);
const rate = Number(__ENV.LOAD_WRITE_RATE || gate.write_rate_per_second);
const walletCount = external ? 1000000 : 256;
if (__ENV.LOAD_EXTERNAL_FIXTURE && !['0', '1'].includes(__ENV.LOAD_EXTERNAL_FIXTURE)) {
  throw new Error('LOAD_EXTERNAL_FIXTURE must be 0 (local seed) or 1 (staging fixture)');
}
if (external && (!fixtureId || !/^[A-Za-z0-9_-]{1,40}$/.test(fixtureId)
    || seconds !== gate.duration_seconds || rate !== gate.write_rate_per_second)) {
  throw new Error('External mode requires LOAD_FIXTURE_ID (1-40 safe ASCII characters) and the full 300 TPS / 900 s gate');
}
if (!external && fixtureId) {
  throw new Error('LOAD_FIXTURE_ID is only used with LOAD_EXTERNAL_FIXTURE=1');
}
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
      gracefulStop: external ? '30s' : '1s',
      preAllocatedVUs: Math.ceil(rate * 0.4),
      maxVUs: Math.max(20, rate)
    }
  },
  thresholds: {
    ...Object.fromEntries(Object.entries(gate.latency_ms).map(([operation, limits]) => [
      `loyalty_${operation}_duration_ms`, Object.entries(limits).map(([stat, limit]) => `${stat}<=${limit}`)
    ])),
    loyalty_unexpected_error_rate: [`rate<${gate.unexpected_error_rate}`],
    dropped_iterations: ['count==0'],
    loyalty_committed_writes: [`count==${rate * seconds}`]
  }
};

export function handleSummary(data) {
  if (!formalEvidence) return undefined; // Keep k6's built-in summary for direct and local runs.
  return { stdout: `LOYALTY_FORMAL_K6_SUMMARY ${JSON.stringify({
    run_id: runId,
    fixture_id: fixtureId,
    fixture_mode: 'external',
    write_rate_per_second: rate,
    duration_seconds: seconds,
    metrics: data.metrics,
    checks: data.root_group?.checks,
    k6_test_duration_ms: data.state?.testRunDurationMs
  })}\n` };
}

export function setup() {
  const expires = Math.floor(Date.now() / 1000) + 86400;
  if (external) {
    // Fail before generating traffic if this isn't the matching, untouched fixture.
    for (const index of [0, walletCount - 1]) {
      const id = `bench-fixture-${fixtureId}-${index}`;
      const response = wallet(id);
      const balance = response.status === 200 ? response.json('wallet.available_balance') : undefined;
      if (response.status !== 200 || response.json('wallet.wallet_id') !== id
          || response.json('wallet.wallet_seq') !== 0 || !Number.isSafeInteger(balance) || balance < 100) {
        throw new Error(`Missing or previously used external fixture wallet ${id} (${response.status})`);
      }
    }
    return { expires };
  }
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
  // The stride is coprime to one million; all 270,000 external iterations hit distinct wallets.
  const walletId = external
    ? `bench-fixture-${fixtureId}-${(iteration * 104729) % walletCount}`
    : `${prefix}-${Math.floor(iteration / 2) % walletCount}`;
  const id = `${prefix}-live-${iteration}`;
  const isEarn = iteration % 2 === 0;
  const result = isEarn
    ? write('earns', id, { wallet_id: walletId, lot_id: id, points: 200, expires_epoch: expires })
    : write('redemptions', id, { wallet_id: walletId, points: 100 });
  (isEarn ? earnLatency : redeemLatency).add(result.timings.duration);
  const commitCheck = formalEvidence ? (isEarn ? 'formal earn committed' : 'formal redeem committed')
    : 'a new mutation committed';
  const committed = check(result, {
    [commitCheck]: (res) => res.status === 200 && res.json('idempotent_replay') === false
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
