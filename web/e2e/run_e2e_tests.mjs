#!/usr/bin/env node
import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { createHmac, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import fs from 'node:fs/promises';
import http from 'node:http';
import https from 'node:https';
import os from 'node:os';
import path from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { createBffServer } from '../bff/server.mjs';
import { createDemoBffServer } from '../bff/demo-server.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '../..');
const exec = promisify(execFile);

async function requestJson(baseUrl, urlPath, { method = 'GET', headers = {}, body = null } = {}) {
  const init = {
    method,
    headers: { ...headers },
    signal: AbortSignal.timeout(10000)
  };
  if (body !== null) {
    init.headers['Content-Type'] = 'application/json';
    init.body = JSON.stringify(body);
  }
  const resp = await fetch(`${baseUrl}${urlPath}`, init);
  const text = await resp.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch {
    json = { raw: text };
  }
  return {
    status: resp.status,
    headers: resp.headers,
    body: json
  };
}

async function runProductionPersistenceTest(binary, dsn) {
  assert.ok(dsn, 'LEDGER_E2E_PG_DSN must point to a disposable migrated database');
  const secret = 'ci-only-production-http-test-key-32-bytes';
  const runId = `e2e-${randomUUID()}`;
  const tenant = `outbox-${runId}`;
  const settings = {
    ...process.env,
    PG_DSN: dsn,
    LOYALTY_API_MODE: 'production',
    LOYALTY_API_BIND: '127.0.0.1:0',
    ISOLATION_MODE: 'DeploymentStamp',
    TENANT_ID: tenant,
    LOYALTY_AUTH_HS256_KEY: secret,
    LOYALTY_AUTH_ISSUER: 'local-e2e',
    LOYALTY_AUTH_AUDIENCE: 'loyalty-api'
  };
  const encode = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');
  const now = Math.floor(Date.now() / 1000);
  const claims = `${encode({ alg: 'HS256', typ: 'JWT' })}.${encode({
    iss: settings.LOYALTY_AUTH_ISSUER, aud: settings.LOYALTY_AUTH_AUDIENCE, exp: now + 300,
    sub: 'e2e-principal', tenant_id: tenant, roles: ['loyalty.read', 'loyalty.write']
  })}`;
  const auth = `Bearer ${claims}.${createHmac('sha256', secret).update(claims).digest('base64url')}`;
  const id = `bench-stamp-${runId}-live-0`;
  const earn = { wallet_id: id, lot_id: id, tx_id: id, points: 123, expires_epoch: now + 3600 };
  const headers = { Authorization: auth, 'Idempotency-Key': id };

  async function withApi(fn) {
    const api = spawn(binary, [], { env: settings, stdio: ['ignore', 'pipe', 'inherit'] });
    let bff;
    let output = '';
    let startupTimeout;
    try {
      const upstream = await new Promise((resolve, reject) => {
        startupTimeout = setTimeout(() => reject(new Error('Rust API did not start within 15 seconds')), 15000);
        api.once('error', reject);
        api.once('exit', (code, signal) => reject(new Error(`Rust API exited during startup: ${code ?? signal}`)));
        api.stdout.on('data', (chunk) => {
          output += chunk;
          const match = output.match(/listening on (http:\/\/127\.0\.0\.1:\d+)/);
          if (match) resolve(match[1]);
        });
      });
      bff = createBffServer({ rustApiUrl: upstream }).server;
      bff.listen(0, '127.0.0.1');
      await once(bff, 'listening');
      const base = `http://127.0.0.1:${bff.address().port}`;
      assert.equal((await requestJson(base, '/healthz')).status, 200);
      await fn(base);
    } finally {
      clearTimeout(startupTimeout);
      if (bff?.listening) await new Promise((resolve) => bff.close(resolve));
      if (api.pid && api.exitCode === null && api.signalCode === null) {
        const done = once(api, 'exit');
        api.kill();
        await done;
      }
    }
  }

  await withApi(async (base) => {
    assert.equal((await requestJson(base, '/v1/earns', { method: 'POST', body: earn })).status, 401);
    const posted = await requestJson(base, '/v1/earns', {
      method: 'POST', headers: { ...headers, 'X-Debug-Tx-Time': '1' }, body: earn
    });
    assert.equal(posted.status, 200);
    assert.equal(posted.body.available_balance, 123);
    assert.equal(posted.body.idempotent_replay, false);
    assert.ok(posted.body.lots[0].earned_at >= now);
  });
  await withApi(async (base) => {
    const persisted = await requestJson(base, `/v1/wallets/${id}`, { headers });
    assert.equal(persisted.status, 200);
    assert.equal(persisted.body.wallet.available_balance, 123);
    assert.equal(persisted.body.wallet.wallet_seq, 1);
    const tx = await requestJson(base, `/v1/transactions/${id}`, { headers });
    assert.equal(tx.status, 200);
    assert.equal(tx.body.tx_id, id);
    const replay = await requestJson(base, '/v1/earns', { method: 'POST', headers, body: earn });
    assert.equal(replay.status, 200);
    assert.equal(replay.body.idempotent_replay, true);
    const changed = await requestJson(base, '/v1/earns', {
      method: 'POST', headers, body: { ...earn, expires_epoch: earn.expires_epoch + 1 }
    });
    assert.equal(changed.status, 409);
    assert.equal(changed.body.error_code, 'IDEMPOTENCY_CONFLICT');
  });
  console.log('[PASS] Production BFF -> Rust process -> PostgreSQL, including API restart');
  if (process.env.OUTBOX_E2E_WORKER_BINARY) {
    await verifyProductionOutbox({ tenant, runId, id, dsn });
  }
}

async function verifyProductionOutbox({ tenant, runId, id, dsn }) {
  const workerDsn = process.env.OUTBOX_E2E_PG_DSN;
  assert.ok(workerDsn, 'OUTBOX_E2E_PG_DSN must be a dedicated Outbox login in the disposable test DB');
  const scratch = await fs.mkdtemp(path.join(os.tmpdir(), 'loyalty-outbox-e2e-'));
  const certificate = 'receiver.pem';
  const key = 'receiver.key';
  const ca = 'ca.pem';
  const token = randomUUID();
  let server;
  let worker;
  let deliveryDeadline;

  async function gate() {
    try {
      const { stdout } = await exec('psql', [
        dsn, '-X', '-v', `tenant_id=${tenant}`, '-v', `load_run_id=${runId}`,
        '-v', 'expected_writes=1', '-f', path.join(REPO_ROOT, 'tests/load/verify_outbox_slo.sql')
      ], { timeout: 3000 });
      return { passed: true, output: stdout };
    } catch (error) {
      if (error.code !== 3 || !error.stderr.includes('Outbox SLO failed')) throw error;
      return { passed: false, output: error.stdout };
    }
  }

  try {
    const openssl = (args) => exec('openssl', args, { cwd: scratch, timeout: 10000 });
    await openssl(['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
      '-subj', '/CN=Loyalty Outbox E2E CA', '-addext', 'basicConstraints=critical,CA:TRUE',
      '-keyout', 'ca.key', '-out', ca]);
    await openssl(['req', '-new', '-newkey', 'rsa:2048', '-nodes', '-subj',
      '/CN=localhost', '-keyout', key, '-out', 'receiver.csr']);
    await fs.writeFile(path.join(scratch, 'receiver.ext'),
      'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1\n');
    await openssl(['x509', '-req', '-in', 'receiver.csr', '-CA', ca, '-CAkey', 'ca.key',
      '-CAcreateserial', '-days', '1', '-extfile', 'receiver.ext', '-out', certificate]);
    const [cert, privateKey] = await Promise.all([certificate, key].map((file) => fs.readFile(path.join(scratch, file))));
    server = https.createServer({ cert, key: privateKey });
    const incoming = new Promise((resolve, reject) => {
      server.once('request', async (req, res) => {
        try {
          assert.equal(req.method, 'POST');
          assert.equal(req.url, '/events');
          assert.equal(req.headers.authorization, `Bearer ${token}`);
          assert.match(req.headers['idempotency-key'] ?? '', /^[a-f0-9]{64}$/);
          const chunks = [];
          for await (const chunk of req) chunks.push(chunk);
          const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
          assert.equal(body.tenant_id, tenant);
          assert.equal(body.event_id, `tx:${id}`);
          assert.equal(body.wallet_id, id);
          assert.equal(body.wallet_seq, 1);
          assert.equal(body.event_type, 'EARN');
          assert.equal(body.payload.net_points, 123);
          resolve(() => res.writeHead(204).end());
        } catch (error) {
          res.writeHead(400).end();
          reject(error);
        }
      });
    });
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    worker = spawn(process.env.OUTBOX_E2E_WORKER_BINARY, [], {
      env: {
        ...process.env,
        PG_DSN: workerDsn,
        LOYALTY_WORKER_MODE: 'outbox',
        ISOLATION_MODE: 'DeploymentStamp',
        TENANT_ID: tenant,
        OUTBOX_DELIVERY_URL: `https://127.0.0.1:${server.address().port}/events`,
        OUTBOX_DELIVERY_TOKEN: token,
        OUTBOX_DELIVERY_CA_FILE: path.join(scratch, ca)
      },
      stdio: ['ignore', 'inherit', 'inherit']
    });
    const unexpectedExit = new Promise((_, reject) => {
      worker.once('error', reject);
      worker.once('exit', (code, signal) => reject(new Error(`Outbox worker exited: ${code ?? signal}`)));
    });
    const timeout = new Promise((_, reject) => {
      deliveryDeadline = setTimeout(() => reject(new Error('Outbox event did not reach HTTPS receiver')), 8000);
    });
    const acknowledge = await Promise.race([incoming, unexpectedExit, timeout]);
    clearTimeout(deliveryDeadline);
    const pending = await gate();
    assert.equal(pending.passed, false, 'Delivery must not be recorded before a 2xx');
    assert.match(pending.output, /writes=1 pending=1/);
    acknowledge();

    await Promise.race([unexpectedExit, (async () => {
      const until = performance.now() + 5000;
      do {
        const result = await gate();
        if (result.passed) {
          assert.match(result.output, /writes=1 pending=0/);
          console.log(`[PASS] Rust Outbox worker -> HTTPS -> PostgreSQL acknowledgment: ${result.output.match(/writes=1[^\n]*/)[0]}`);
          return;
        }
        await sleep(100);
      } while (performance.now() < until);
      throw new Error('Outbox delivery was not acknowledged in PostgreSQL after 204');
    })()]);
  } finally {
    clearTimeout(deliveryDeadline);
    if (worker?.pid && worker.exitCode === null && worker.signalCode === null) {
      const done = once(worker, 'exit');
      worker.kill();
      await done;
    }
    if (server?.listening) await new Promise((resolve) => {
      server.close(resolve);
      server.closeAllConnections();
    });
    await fs.rm(scratch, { recursive: true, force: true });
  }
}

function assertAll5LeanInvariants(invariants, contextLabel) {
  assert.ok(invariants, `[${contextLabel}] invariants object must be present`);
  assert.equal(invariants.lot_conservation_and_nonneg, true, `[${contextLabel}] Invariant 1 (lot_conservation_and_nonneg) failed`);
  assert.equal(invariants.fefo_deterministic_and_unexpired, true, `[${contextLabel}] Invariant 2 (fefo_deterministic_and_unexpired) failed`);
  assert.equal(invariants.partial_refund_bounded_and_post_exp_neutral, true, `[${contextLabel}] Invariant 3 (partial_refund_bounded_and_post_exp_neutral) failed`);
  assert.equal(invariants.clawback_accounting_identity, true, `[${contextLabel}] Invariant 4 (clawback_accounting_identity) failed`);
  assert.equal(invariants.idempotency, true, `[${contextLabel}] Invariant 5 (idempotency) failed`);
}

async function runE2ETests() {
  console.log('================================================================================');
  console.log(' HorizonDB 3-Tier Multi-Tenant Loyalty SaaS — Automated E2E Verification Suite');
  console.log('================================================================================');

  let server = null;
  let baseUrl = process.env.BFF_BASE_URL ? process.env.BFF_BASE_URL.replace(/\/+$/, '') : '';
  if (!baseUrl) {
    const created = createDemoBffServer();
    server = created.server;
    await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
    const address = server.address();
    baseUrl = `http://127.0.0.1:${address.port}`;
    console.log(`[PASS] 0. Started BFF server on ephemeral port: ${baseUrl}`);
  } else {
    console.log(`[PASS] 0. Targeting remote BFF endpoint: ${baseUrl}`);
    await requestJson(baseUrl, '/control-plane/v1/tenants', {
      method: 'POST',
      body: {
        tenant_id: 'tenant-card-b',
        tenant_name: 'カード・金融テナントB株式会社',
        industry: 'Card',
        isolation_mode: 'SharedRls',
        reset_state: true
      }
    });
  }

  try {
    // -------------------------------------------------------------------------
    // 1. Verify HTML & JS rendering of all 3 portals + unified shell + PWA manifest
    // -------------------------------------------------------------------------
    const portalChecks = [
      { path: '/', expectedSubstring: 'HorizonDB' },
      { path: '/control-plane/', expectedSubstring: 'SaaS事業者ポータル' },
      { path: '/control-plane/app.js', expectedSubstring: '/control-plane/v1/tenants' },
      { path: '/tenant-admin/', expectedSubstring: 'テナント運営・CSポータル' },
      { path: '/tenant-admin/app.js', expectedSubstring: '/v1/ai/cs-draft' },
      { path: '/member-app/', expectedSubstring: '会員ポイントウォレット Webアプリ' },
      { path: '/member-app/', expectedSubstring: 'qr-svg-box' },
      { path: '/member-app/', expectedSubstring: 'pwa-rank-progressbar' },
      { path: '/member-app/', expectedSubstring: 'sec-coupon-list' },
      { path: '/member-app/', expectedSubstring: 'phone-bottom-nav' },
      { path: '/member-app/app.js', expectedSubstring: 'qr-token' },
      { path: '/member-app/app.js', expectedSubstring: 'encodeQrVersion4LMatrix' },
      { path: '/member-app/app.js', expectedSubstring: 'buildQrCodeSvg' },
      { path: '/member-app/manifest.json', expectedSubstring: 'LoyaltyWallet' }
    ];

    for (const check of portalChecks) {
      const resp = await fetch(`${baseUrl}${check.path}`);
      assert.equal(resp.status, 200, `Expected HTTP 200 for ${check.path}`);
      const text = await resp.text();
      assert.ok(
        text.includes(check.expectedSubstring),
        `Expected ${check.path} to contain "${check.expectedSubstring}"`
      );
    }
    console.log('[PASS] 1. Verified HTML/JS/Manifest serving for /, /control-plane/, /tenant-admin/, /member-app/');

    // -------------------------------------------------------------------------
    // 2. Verify Tenant Provisioning (DeploymentStamp Default & SharedRls Selectable)
    //    and BFF Tenant Routing Headers
    // -------------------------------------------------------------------------
    // 2a. Provision tenant with default isolation_mode (must default to DeploymentStamp)
    const provStamp = await requestJson(baseUrl, '/control-plane/v1/tenants', {
      method: 'POST',
      body: {
        tenant_id: 'tenant-e2e-stamp',
        tenant_name: 'E2E 専用Stampテナント株式会社'
      }
    });
    assert.equal(provStamp.status, 201);
    assert.equal(provStamp.body.isolation_mode, 'DeploymentStamp');
    assert.equal(provStamp.body.status, 'Active');
    assert.equal(provStamp.body.onelake_mirror_status, 'Active');
    assert.ok(provStamp.body.writer_endpoint.includes('tenant-e2e-stamp'));
    assert.ok(provStamp.body.bicep_outputs.stampId.includes('tenant-e2e-stamp'));
    assert.ok(provStamp.body.rls_policy_preview.includes('deployment-stamp.bicep'));

    // Verify routing header for DeploymentStamp tenant
    const walletStampResp = await requestJson(baseUrl, '/v1/wallets/w-demo-01', {
      headers: { 'X-Tenant-Id': 'tenant-e2e-stamp' }
    });
    assert.equal(walletStampResp.status, 200);
    assert.equal(
      walletStampResp.headers.get('x-routed-stamp-endpoint'),
      `https://${provStamp.body.writer_endpoint}`
    );
    assert.equal(walletStampResp.headers.get('x-rls-context-tenant'), null);

    // 2b. Provision tenant with SharedRls selectable isolation_mode
    const provRls = await requestJson(baseUrl, '/control-plane/v1/tenants', {
      method: 'POST',
      body: {
        tenant_id: 'tenant-e2e-rls',
        tenant_name: 'E2E 共用RLSテナント株式会社',
        isolation_mode: 'SharedRls'
      }
    });
    assert.equal(provRls.status, 201);
    assert.equal(provRls.body.isolation_mode, 'SharedRls');
    assert.ok(provRls.body.rls_policy_preview.includes("current_setting('app.tenant_id'"));

    // Verify routing header for SharedRls tenant
    const walletRlsResp = await requestJson(baseUrl, '/v1/wallets/w-demo-01', {
      headers: { 'X-Tenant-Id': 'tenant-e2e-rls' }
    });
    assert.equal(walletRlsResp.status, 200);
    assert.equal(walletRlsResp.headers.get('x-rls-context-tenant'), 'tenant-e2e-rls');

    // Verify Tenant Isolation Probe
    const probeResp = await requestJson(
      baseUrl,
      '/control-plane/v1/tenants/tenant-e2e-rls/verify-isolation',
      { method: 'POST' }
    );
    assert.equal(probeResp.status, 200);
    assert.equal(probeResp.body.verified, true);
    assert.ok(probeResp.body.checks.every((c) => c.passed === true));
    console.log(
      '[PASS] 2. Verified Tenant Provisioning (DeploymentStamp [Default] & SharedRls [Selectable]) + BFF Routing Headers'
    );

    // -------------------------------------------------------------------------
    // 3. Execute Golden Differential Trace (contracts/diff-trace-protocol.json)
    //    both via /v1/trace/execute and via step-by-step HTTP REST endpoints:
    //    Earn -> FEFO Redeem -> Post-Exp LIFO PartialReturn -> Clawback -> Replay
    // -------------------------------------------------------------------------
    const diffTracePath = path.join(REPO_ROOT, 'contracts/diff-trace-protocol.json');
    const diffTraceDoc = JSON.parse(await fs.readFile(diffTracePath, 'utf8'));
    const goldenInput = diffTraceDoc.golden_vector_chapter4.input;
    const goldenExpected = diffTraceDoc.golden_vector_chapter4.expected_output;

    // 3a. Full trace execution check against golden_vector_chapter4
    const traceExecResp = await requestJson(baseUrl, '/v1/trace/execute', {
      method: 'POST',
      headers: { 'X-Tenant-Id': goldenInput.tenant_id },
      body: goldenInput
    });
    assert.equal(traceExecResp.status, 200);
    assert.deepEqual(traceExecResp.body, goldenExpected);
    assertAll5LeanInvariants(traceExecResp.body.invariants, 'Golden Vector Chapter 4 Trace');

    // 3b. Step-by-step REST API execution on a second tenant ('tenant-card-b')
    //     (Also proves idempotency keys are strictly tenant-scoped!)
    const restTenant = 'tenant-card-b';
    const restWallet = 'w-e2e-lifecycle-01';

    for (let i = 0; i < goldenInput.commands.length; i++) {
      const cmd = goldenInput.commands[i];
      const expectedStep = goldenExpected.steps[i];
      let resp;
      if (cmd.kind === 'Earn') {
        resp = await requestJson(baseUrl, '/v1/earns', {
          method: 'POST',
          headers: {
            'X-Tenant-Id': restTenant,
            'Idempotency-Key': cmd.idempotency_key,
            'X-Debug-Tx-Time': String(cmd.tx_time)
          },
          body: {
            wallet_id: restWallet,
            tx_id: cmd.tx_id,
            lot_id: cmd.lot_id,
            points: cmd.points,
            expires_epoch: cmd.expires_at
          }
        });
      } else if (cmd.kind === 'Redeem') {
        resp = await requestJson(baseUrl, '/v1/redemptions', {
          method: 'POST',
          headers: {
            'X-Tenant-Id': restTenant,
            'Idempotency-Key': cmd.idempotency_key,
            'X-Debug-Tx-Time': String(cmd.tx_time)
          },
          body: {
            wallet_id: restWallet,
            tx_id: cmd.tx_id,
            points: cmd.points
          }
        });
      } else if (cmd.kind === 'PartialReturn') {
        resp = await requestJson(baseUrl, '/v1/returns', {
          method: 'POST',
          headers: {
            'X-Tenant-Id': restTenant,
            'Idempotency-Key': cmd.idempotency_key,
            'X-Debug-Tx-Time': String(cmd.tx_time)
          },
          body: {
            wallet_id: restWallet,
            tx_id: cmd.tx_id,
            mode: 'PARTIAL_RETURN',
            ref_tx_id: cmd.ref_tx_id,
            points: cmd.points
          }
        });
      } else if (cmd.kind === 'Clawback') {
        resp = await requestJson(baseUrl, '/v1/returns', {
          method: 'POST',
          headers: {
            'X-Tenant-Id': restTenant,
            'Idempotency-Key': cmd.idempotency_key,
            'X-Debug-Tx-Time': String(cmd.tx_time)
          },
          body: {
            wallet_id: restWallet,
            tx_id: cmd.tx_id,
            mode: 'CLAWBACK',
            ref_tx_id: cmd.ref_tx_id,
            target_lot_id: cmd.target_lot_id,
            points: cmd.points
          }
        });
      }

      assert.equal(resp.status, 200, `Step ${cmd.step} (${cmd.kind}) must return 200`);
      assert.equal(resp.body.status, expectedStep.status);
      assert.equal(resp.body.idempotent_replay, expectedStep.idempotent_replay);
      assert.equal(resp.body.wallet_seq, expectedStep.wallet_seq);
      assert.equal(resp.body.available_balance, expectedStep.available_balance);
      assert.equal(resp.body.review_debt_total, expectedStep.review_debt_total);
      assert.deepEqual(resp.body.deltas, expectedStep.deltas);
      assertAll5LeanInvariants(resp.body.invariants, `REST Step #${cmd.step} (${cmd.kind})`);
    }
    console.log(
      '[PASS] 3. Verified exact Golden Trace match (Earn -> FEFO Redeem -> Post-Exp LIFO PartialReturn -> Clawback -> Idempotent Replay)'
    );

    // -------------------------------------------------------------------------
    // 4. Verify Insufficient Balance 409, Segregation of Duties, and Review Case Resolution
    // -------------------------------------------------------------------------
    // 4a. Insufficient balance must return HTTP 409 Conflict without mutating state
    const insuffResp = await requestJson(baseUrl, '/v1/redemptions', {
      method: 'POST',
      headers: {
        'X-Tenant-Id': restTenant,
        'Idempotency-Key': 'k-insuff-999',
        'X-Debug-Tx-Time': '750'
      },
      body: {
        wallet_id: restWallet,
        tx_id: 'tx-insuff-999',
        points: 9999
      }
    });
    assert.equal(insuffResp.status, 409);
    assert.equal(insuffResp.body.error_code, 'INSUFFICIENT_BALANCE');
    assert.equal(insuffResp.body.wallet_seq, 5);
    assert.equal(insuffResp.body.available_balance, 500);
    assertAll5LeanInvariants(insuffResp.body.invariants, 'Insufficient Balance 409');

    // 4b. Review Case resolution (OPEN -> WAIVED)
    const walletBeforeReview = await requestJson(baseUrl, `/v1/wallets/${restWallet}`, {
      headers: { 'X-Tenant-Id': restTenant }
    });
    assert.equal(walletBeforeReview.status, 200);
    assert.equal(walletBeforeReview.body.wallet.review_debt_total, 400);
    assert.equal(walletBeforeReview.body.wallet.has_open_review, true);
    assert.ok(walletBeforeReview.body.open_reviews.length >= 1);
    const openCase = walletBeforeReview.body.open_reviews[0];
    assert.equal(openCase.shortfall_points, 400);

    const resolveResp = await requestJson(
      baseUrl,
      `/v1/reviews/${encodeURIComponent(openCase.case_id)}/resolve`,
      {
        method: 'POST',
        headers: { 'X-Tenant-Id': restTenant },
        body: {
          resolution: 'WAIVED',
          resolved_by: 'cs_lead_approver_01',
          note: '初回購入返品につきCS承認のもと特例免除（WAIVED）'
        }
      }
    );
    assert.equal(resolveResp.status, 200);
    assert.equal(resolveResp.body.case.status, 'WAIVED');
    assert.equal(resolveResp.body.review_debt_total, 0);
    assert.ok(resolveResp.body.confidential_ledger_receipt.transaction_id.startsWith('ACL-REV-'));
    assertAll5LeanInvariants(resolveResp.body.invariants, 'After Review Resolution');

    // 4c. Administrative Adjustment Segregation of Duties (403 on same actor/approver, 200 on distinct)
    const adjFail = await requestJson(baseUrl, '/v1/adjustments', {
      method: 'POST',
      headers: {
        'X-Tenant-Id': restTenant,
        'Idempotency-Key': 'adj-fail-1',
        'X-Actor-Id': 'op_01',
        'X-Approver-Id': 'op_01'
      },
      body: { wallet_id: restWallet, delta_points: 50, reason: 'Self-approval attempt' }
    });
    assert.equal(adjFail.status, 403);
    assert.equal(adjFail.body.error_code, 'SEGREGATION_OF_DUTIES_VIOLATION');

    const adjOk = await requestJson(baseUrl, '/v1/adjustments', {
      method: 'POST',
      headers: {
        'X-Tenant-Id': restTenant,
        'Idempotency-Key': 'adj-ok-1',
        'X-Actor-Id': 'op_01',
        'X-Approver-Id': 'mgr_02',
        'X-Debug-Tx-Time': '760'
      },
      body: { wallet_id: restWallet, delta_points: 50, expires_epoch: 1200, reason: 'CS apology goodwill points' }
    });
    assert.equal(adjOk.status, 200);
    assert.equal(adjOk.body.available_balance, 550);
    assertAll5LeanInvariants(adjOk.body.invariants, 'After Admin Adjustment');

    // 4d. Gate 2 edge-case validations:
    // - Clawback with unknown ref_tx_id / missing target_lot_id -> 409 REF_TX_NOT_FOUND
    const cbMissingRef = await requestJson(baseUrl, '/v1/returns', {
      method: 'POST',
      headers: {
        'X-Tenant-Id': restTenant,
        'Idempotency-Key': 'cb-missing-ref-1',
        'X-Debug-Tx-Time': '765'
      },
      body: { wallet_id: restWallet, tx_id: 'tx-cb-missing', mode: 'CLAWBACK', ref_tx_id: 'tx-nonexistent', points: 10 }
    });
    assert.equal(cbMissingRef.status, 409);
    assert.equal(cbMissingRef.body.error_code, 'REF_TX_NOT_FOUND');

    // - Adjustment with delta_points: 0 -> 400 INVALID_POINTS
    const adjZero = await requestJson(baseUrl, '/v1/adjustments', {
      method: 'POST',
      headers: {
        'X-Tenant-Id': restTenant,
        'Idempotency-Key': 'adj-zero-1',
        'X-Actor-Id': 'op_01',
        'X-Approver-Id': 'mgr_02',
        'X-Debug-Tx-Time': '766'
      },
      body: { wallet_id: restWallet, delta_points: 0, reason: 'Zero delta' }
    });
    assert.equal(adjZero.status, 400);
    assert.equal(adjZero.body.error_code, 'INVALID_POINTS');

    // - Negative adjustment on non-existent or insufficient lot -> 409 INSUFFICIENT_LOT_BALANCE without sweeping
    const adjNegFail = await requestJson(baseUrl, '/v1/adjustments', {
      method: 'POST',
      headers: {
        'X-Tenant-Id': restTenant,
        'Idempotency-Key': 'adj-neg-fail-1',
        'X-Actor-Id': 'op_01',
        'X-Approver-Id': 'mgr_02',
        'X-Debug-Tx-Time': '767'
      },
      body: { wallet_id: restWallet, lot_id: 'L2', delta_points: -9999, reason: 'Excess negative adjustment' }
    });
    assert.equal(adjNegFail.status, 409);
    assert.equal(adjNegFail.body.error_code, 'INSUFFICIENT_LOT_BALANCE');
    assert.equal(adjNegFail.body.available_balance, 550);

    // - getWalletView excludes expired lots when clock advances past lot expiration
    const viewAt1100 = await requestJson(baseUrl, `/v1/wallets/${restWallet}`, {
      headers: {
        'X-Tenant-Id': restTenant,
        'X-Debug-Tx-Time': '1100'
      }
    });
    assert.equal(viewAt1100.status, 200);
    // At t=1100, L2 (expires_at=1000) is expired, so only LOT-ADJ-6 (50pt, expires_at=1200) is available
    assert.equal(viewAt1100.body.wallet.available_balance, 50);
    assertAll5LeanInvariants(viewAt1100.body.invariants, 'WalletView at t=1100');
    console.log(
      '[PASS] 4. Verified 409 INSUFFICIENT_BALANCE, Review Case Resolution (OPEN -> WAIVED), and Segregation of Duties'
    );

    // -------------------------------------------------------------------------
    // 5. Verify PII Masking (CS_OPERATOR) vs AEAD Decryption + Confidential Ledger (PRIV_AUDIT)
    // -------------------------------------------------------------------------
    const piiMasked = await requestJson(baseUrl, '/v1/members/mem_8f3a92c1/pii-decrypt', {
      method: 'POST',
      headers: {
        'X-Tenant-Id': 'tenant-retail-a',
        'X-Actor-Role': 'CS_OPERATOR'
      },
      body: { ticket_id: 'TCK-2026-901', reason: 'Standard CS lookup' }
    });
    assert.equal(piiMasked.status, 200);
    assert.equal(piiMasked.body.actor_role, 'CS_OPERATOR');
    assert.equal(piiMasked.body.masked, true);
    assert.ok(piiMasked.body.pii.display_name.includes('*'), 'CS_OPERATOR display_name must be dynamically masked');
    assert.ok(piiMasked.body.pii.email.includes('***'), 'CS_OPERATOR email must be dynamically masked');
    assert.equal(piiMasked.body.confidential_ledger_audit, null);

    const piiDecrypted = await requestJson(baseUrl, '/v1/members/mem_8f3a92c1/pii-decrypt', {
      method: 'POST',
      headers: {
        'X-Tenant-Id': 'tenant-retail-a',
        'X-Actor-Role': 'PRIV_AUDIT'
      },
      body: { ticket_id: 'TCK-2026-901', reason: 'Escalated Identity Verification' }
    });
    assert.equal(piiDecrypted.status, 200);
    assert.equal(piiDecrypted.body.actor_role, 'PRIV_AUDIT');
    assert.equal(piiDecrypted.body.masked, false);
    assert.ok(!piiDecrypted.body.pii.display_name.includes('*'), 'PRIV_AUDIT display_name must be AEAD decrypted');
    assert.ok(
      piiDecrypted.body.confidential_ledger_audit &&
        piiDecrypted.body.confidential_ledger_audit.transaction_id.startsWith('ACL-PII-'),
      'PRIV_AUDIT access must return an Azure Confidential Ledger receipt'
    );
    console.log(
      '[PASS] 5. Verified the demo masking, decrypt and receipt contract responses'
    );

    // -------------------------------------------------------------------------
    // 6. Verify Grounded AI CS Draft (/v1/ai/cs-draft), 128-Shard Fabric Sim (/v1/ai/campaign-sim),
    //    and Member PWA 60s HMAC QR Token (/v1/wallets/{id}/qr-token)
    // -------------------------------------------------------------------------
    const csDraft = await requestJson(baseUrl, '/v1/ai/cs-draft', {
      method: 'POST',
      headers: { 'X-Tenant-Id': 'tenant-retail-a' },
      body: {
        wallet_id: 'w-demo-01',
        inquiry_text: '8月3日に返品したのにポイント残高が増えない理由を知りたい'
      }
    });
    assert.equal(csDraft.status, 200);
    assert.ok(csDraft.body.draft_response.length > 20);
    assert.ok(Array.isArray(csDraft.body.citations) && csDraft.body.citations.length >= 2);
    assert.ok(csDraft.body.ledger_facts && typeof csDraft.body.ledger_facts.wallet_seq === 'number');

    const campSim = await requestJson(baseUrl, '/v1/ai/campaign-sim', {
      method: 'POST',
      headers: { 'X-Tenant-Id': 'tenant-retail-a' },
      body: {
        natural_language_prompt: 'GOLD/PLATINUM会員に週末1,000円以上購買で+2%ボーナス付与',
        total_budget_points: 5000000
      }
    });
    assert.equal(campSim.status, 200);
    assert.equal(campSim.body.shard_allocation.shard_count, 128);
    assert.equal(campSim.body.fabric_onelake_simulation.horizondb_writer_load_pct, 0);

    const qrResp = await requestJson(baseUrl, '/v1/wallets/w-demo-01/qr-token', {
      method: 'POST',
      headers: { 'X-Tenant-Id': 'tenant-retail-a' }
    });
    assert.equal(qrResp.status, 200);
    assert.equal(qrResp.body.ttl_seconds, 60);
    assert.ok(qrResp.body.token.startsWith('OTQ1.'));

    console.log(
      '[PASS] 6. Verified demo CS draft, Fabric simulation, and QR response shapes'
    );

    // -------------------------------------------------------------------------
    // 7. Verify Idempotency Conflict (409 IDEMPOTENCY_CONFLICT) &
    //    Production BFF No-Silent-Fallback Fault Injection (DoD 3)
    // -------------------------------------------------------------------------
    // 7a. Reusing an existing Idempotency-Key ('cmd-3' from step 3) with mutated points must fail with 409 IDEMPOTENCY_CONFLICT
    const idemConflictResp = await requestJson(baseUrl, '/v1/redemptions', {
      method: 'POST',
      headers: {
        'X-Tenant-Id': restTenant,
        'Idempotency-Key': 'cmd-3',
        'X-Debug-Tx-Time': '770'
      },
      body: {
        wallet_id: restWallet,
        tx_id: 'tx-3-mutated',
        points: 999
      }
    });
    assert.equal(idemConflictResp.status, 409);
    assert.equal(idemConflictResp.body.error_code, 'IDEMPOTENCY_CONFLICT');
    assert.equal(idemConflictResp.body.idempotent_replay, false);

    // 7b. Fault injection against Production BFF (when running local BFF test suite)
    if (server) {
      assert.throws(() => createBffServer({ rustApiUrl: '' }), /RUST_API_URL/);
      let faultBehavior = 'hang';
      let lastUpstreamHeaders;
      const mockUpstream = http.createServer((req, res) => {
        if (faultBehavior === 'hang') {
          // Intentionally do not respond so BFF proxy times out
          return;
        }
        if (faultBehavior === 'partial-body') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.write('{');
          return;
        }
        if (faultBehavior === 'http500') {
          res.writeHead(500, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ status: 'ERROR', error_code: 'INTERNAL_DB_FAILURE' }));
          return;
        }
        lastUpstreamHeaders = req.headers;
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ status: 'OK' }));
      });
      await new Promise((resolve) => mockUpstream.listen(0, '127.0.0.1', resolve));
      const upstreamPort = mockUpstream.address().port;

      const prodCreated = createBffServer({
        rustApiUrl: `http://127.0.0.1:${upstreamPort}`,
        proxyTimeoutMs: 120
      });
      const prodServer = prodCreated.server;
      await new Promise((resolve) => prodServer.listen(0, '127.0.0.1', resolve));
      const prodBaseUrl = `http://127.0.0.1:${prodServer.address().port}`;

      try {
        faultBehavior = 'ok';
        const authResp = await requestJson(prodBaseUrl, '/v1/wallets/w-demo-01', {
          headers: { Authorization: 'Bearer test-token', 'X-Actor-Id': 'untrusted-actor', 'X-Debug-Tx-Time': '500' }
        });
        assert.equal(authResp.status, 200);
        assert.equal(lastUpstreamHeaders.authorization, 'Bearer test-token');
        assert.equal(lastUpstreamHeaders['x-actor-id'], undefined);
        assert.equal(lastUpstreamHeaders['x-debug-tx-time'], undefined);

        // Case 1: Upstream hangs/times out -> 504 UPSTREAM_OUTCOME_UNKNOWN, zero JS ledger mutation
        faultBehavior = 'hang';
        const timeoutResp = await requestJson(prodBaseUrl, '/v1/earns', {
          method: 'POST',
          headers: {
            'X-Tenant-Id': 'tenant-retail-a',
            'Idempotency-Key': 'fault-timeout-key-01'
          },
          body: { wallet_id: 'w-demo-01', points: 777 }
        });
        assert.equal(timeoutResp.status, 504);
        assert.equal(timeoutResp.body.error_code, 'UPSTREAM_OUTCOME_UNKNOWN');
        assert.equal(timeoutResp.body.retry_safe_with_same_idempotency_key, true);
        assert.equal(timeoutResp.body.idempotency_key, 'fault-timeout-key-01');
        assert.equal(timeoutResp.headers.get('x-bff-engine'), 'rust-api-proxy-error');

        faultBehavior = 'partial-body';
        const partial = await requestJson(prodBaseUrl, '/v1/wallets/w-demo-01');
        assert.equal(partial.status, 504);
        assert.equal(partial.body.retry_safe_with_same_idempotency_key, false);

        // Case 2: Upstream returns HTTP 500 -> 500 passed through, zero JS ledger mutation
        faultBehavior = 'http500';
        const err500Resp = await requestJson(prodBaseUrl, '/v1/redemptions', {
          method: 'POST',
          headers: {
            'X-Tenant-Id': 'tenant-retail-a',
            'Idempotency-Key': 'fault-500-key-02'
          },
          body: { wallet_id: 'w-demo-01', points: 50 }
        });
        assert.equal(err500Resp.status, 500);
        assert.equal(err500Resp.body.error_code, 'INTERNAL_DB_FAILURE');
        assert.equal(err500Resp.headers.get('x-bff-engine'), 'rust-api-proxy');

        // Case 3: Demo endpoints blocked in production mode -> 403 DEMO_ENDPOINT_DISABLED_IN_PRODUCTION
        const demoBlockedResp = await requestJson(prodBaseUrl, '/v1/demo/reset', {
          method: 'POST',
          headers: { 'X-Tenant-Id': 'tenant-retail-a' },
          body: { wallet_id: 'w-demo-01' }
        });
        assert.equal(demoBlockedResp.status, 403);
        assert.equal(demoBlockedResp.body.error_code, 'DEMO_ENDPOINT_DISABLED_IN_PRODUCTION');

        // Case 4: Close upstream server so connection is refused -> 502 UPSTREAM_RUST_API_UNAVAILABLE, zero JS ledger mutation
        await new Promise((resolve) => {
          mockUpstream.close(resolve);
          mockUpstream.closeAllConnections();
        });
        const connRefusedResp = await requestJson(prodBaseUrl, '/v1/earns', {
          method: 'POST',
          headers: {
            'X-Tenant-Id': 'tenant-retail-a',
            'Idempotency-Key': 'fault-connrefused-key-03'
          },
          body: { wallet_id: 'w-demo-01', points: 888 }
        });
        assert.equal(connRefusedResp.status, 502);
        assert.equal(connRefusedResp.body.error_code, 'UPSTREAM_RUST_API_UNAVAILABLE');
        assert.equal(connRefusedResp.body.retry_safe_with_same_idempotency_key, true);
        assert.equal(connRefusedResp.headers.get('x-bff-engine'), 'rust-api-proxy-error');

      } finally {
        await new Promise((resolve) => prodServer.close(resolve));
        if (mockUpstream.listening) {
          await new Promise((resolve) => {
            mockUpstream.close(resolve);
            mockUpstream.closeAllConnections();
          });
        }
      }
    }
    console.log(
      '[PASS] 7. Verified 409 IDEMPOTENCY_CONFLICT and Production BFF No-Silent-Fallback Fault Injection (502/504/500/403)'
    );
    console.log('================================================================================');
    console.log(' DEMO CONTRACT CHECKS AND LOCAL PRODUCTION PROXY FAULT CHECKS PASSED');
    console.log('================================================================================');
  } finally {
    if (server) {
      await new Promise((resolve) => server.close(resolve));
    }
  }
}

const run = process.env.LEDGER_E2E_API_BINARY
  ? runProductionPersistenceTest(process.env.LEDGER_E2E_API_BINARY, process.env.LEDGER_E2E_PG_DSN)
  : runE2ETests();
run.catch((err) => {
  console.error('[FAIL] E2E Test Suite failed:', err);
  process.exitCode = 1;
});
