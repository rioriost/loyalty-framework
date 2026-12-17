import { check, fail } from 'k6';
import exec from 'k6/execution';
import { Counter, Rate } from 'k6/metrics';
import { runId, wallet, write } from './ledger_http.js';

const walletId = `bench-hot-${runId}`;
const replayWallet = `${walletId}-idem`;
const committed = new Counter('hot_wallet_redeem_committed');
const insufficient = new Counter('hot_wallet_redeem_insufficient');
const first = new Counter('hot_wallet_same_key_first');
const retries = new Counter('hot_wallet_same_key_replays');
const violated = new Rate('hot_wallet_invariant_violation_rate');

export const options = {
  scenarios: {
    hot_wallet: { executor: 'per-vu-iterations', vus: 20, iterations: 1, maxDuration: '30s' }
  },
  thresholds: {
    hot_wallet_redeem_committed: ['count==10'],
    hot_wallet_redeem_insufficient: ['count==10'],
    hot_wallet_same_key_first: ['count==1'],
    hot_wallet_same_key_replays: ['count==19'],
    hot_wallet_invariant_violation_rate: ['rate==0']
  }
};

export function setup() {
  const expires = Math.floor(Date.now() / 1000) + 86400;
  const res = write('earns', `${walletId}-seed`, {
    wallet_id: walletId, lot_id: `${walletId}-lot`, points: 1000,
    expires_epoch: expires
  });
  if (res.status !== 200 || res.json('idempotent_replay') !== false) {
    fail(`Hot wallet could not be seeded (${res.status}); LOAD_RUN_ID must be fresh`);
  }
  return { expires };
}

export default function ({ expires }) {
  const duplicate = write('earns', replayWallet, {
    wallet_id: replayWallet, lot_id: replayWallet, points: 77, expires_epoch: expires
  });
  const replayFlag = duplicate.status === 200 ? duplicate.json('idempotent_replay') : null;
  violated.add(typeof replayFlag !== 'boolean');
  if (replayFlag === false) first.add(1);
  if (replayFlag === true) retries.add(1);

  const id = `${walletId}-${exec.scenario.iterationInTest}`;
  const payload = { wallet_id: walletId, points: 100 };
  const res = write('redemptions', id, payload);
  const statusOk = res.status === 200 && res.json('idempotent_replay') === false
    && res.json('available_balance') >= 0;
  const rejected = res.status === 409 && res.json('error_code') === 'INSUFFICIENT_BALANCE';
  violated.add(!(statusOk || rejected));
  if (statusOk) {
    committed.add(1);
    const replay = write('redemptions', id, payload);
    violated.add(!check(replay, {
      'replay does not reapply redemption': (r) => r.status === 200 && r.json('idempotent_replay') === true
    }));
  } else if (rejected) {
    insufficient.add(1);
  }
}

export function teardown() {
  const res = wallet(walletId);
  const ok = check(res, {
    'final PostgreSQL wallet is 0 with sequence 11': (r) => r.status === 200
      && r.json('wallet.available_balance') === 0 && r.json('wallet.wallet_seq') === 11
  });
  violated.add(!ok);
  violated.add(!check(wallet(replayWallet), {
    'same-key wallet was written exactly once': (r) => r.status === 200
      && r.json('wallet.available_balance') === 77 && r.json('wallet.wallet_seq') === 1
  }));
  if (!ok) return;

  const redemption = res.json('recent_transactions').find((tx) => tx.tx_kind === 'REDEEM');
  if (!redemption) {
    violated.add(true);
    return;
  }
  const returnId = `${walletId}-return`;
  const payload = { wallet_id: walletId, ref_tx_id: redemption.tx_id, mode: 'PARTIAL_RETURN', points: 40 };
  const returned = write('returns', returnId, payload);
  violated.add(!check(returned, {
    'partial return restores the requested points': (r) => r.status === 200
      && r.json('idempotent_replay') === false && r.json('available_balance') === 40
  }));
  violated.add(!check(write('returns', returnId, payload), {
    'partial return is replayed, not applied twice': (r) => r.status === 200
      && r.json('idempotent_replay') === true
  }));
  violated.add(!check(wallet(walletId), {
    'partial return leaves 40 points and sequence 12': (r) => r.status === 200
      && r.json('wallet.available_balance') === 40 && r.json('wallet.wallet_seq') === 12
  }));
}
