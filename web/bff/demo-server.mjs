import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { LoyaltyContractEngine } from './engine.mjs';
import { servePortal } from './static.mjs';

const __filename = fileURLToPath(import.meta.url);

async function readJsonBody(req) {
  const chunks = [];
  for await (const chunk of req) {
    chunks.push(chunk);
  }
  const raw = Buffer.concat(chunks).toString('utf8').trim();
  if (!raw) return {};
  try {
    return JSON.parse(raw);
  } catch {
    const err = new Error('Invalid JSON request body');
    err.statusCode = 400;
    throw err;
  }
}

function sendJson(res, statusCode, payload, extraHeaders = {}) {
  const body = JSON.stringify(payload, null, 2);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
    'Access-Control-Allow-Headers':
      'Content-Type, X-Tenant-Id, X-Isolation-Mode, Idempotency-Key, X-Debug-Tx-Time, X-Actor-Id, X-Approver-Id, X-Actor-Role',
    'Access-Control-Expose-Headers':
      'X-Tenant-Id, X-Isolation-Mode, X-Routed-Stamp-Endpoint, X-Routed-Stamp-Reader, X-Routed-Key-Vault, X-RLS-Context-Tenant, X-RLS-Session-Command, X-BFF-Engine',
    ...extraHeaders
  });
  res.end(body);
}

export function createDemoBffServer(options = {}) {
  const engine = options.engine || new LoyaltyContractEngine();

  const server = http.createServer(async (req, res) => {
    try {
      const parsedUrl = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);
      const pathname = parsedUrl.pathname;

      if (req.method === 'OPTIONS') {
        res.writeHead(204, {
          'Access-Control-Allow-Origin': '*',
          'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
          'Access-Control-Allow-Headers':
            'Content-Type, X-Tenant-Id, X-Isolation-Mode, Idempotency-Key, X-Debug-Tx-Time, X-Actor-Id, X-Approver-Id, X-Actor-Role'
        });
        res.end();
        return;
      }

      const headerTenantId =
        req.headers['x-tenant-id'] ||
        parsedUrl.searchParams.get('tenant_id') ||
        'tenant-retail-a';
      const headerIsolationMode = req.headers['x-isolation-mode'] || null;
      const routing = engine.resolveTenantRouting(String(headerTenantId), headerIsolationMode ? String(headerIsolationMode) : null);
      const routingHeaders = {
        ...routing.headers,
        'X-BFF-Engine': 'demo-contract-engine'
      };

      // Health & Routing inspection endpoint
      if (req.method === 'GET' && (pathname === '/bff/health' || pathname === '/healthz')) {
        sendJson(
          res,
          200,
          {
            status: 'OK',
            service: 'horizondb-loyalty-bff',
            bff_mode: 'demo',
            active_tenant: routing.tenant.tenant_id,
            isolation_mode: routing.effectiveMode,
            routing_headers: routing.headers
          },
          routingHeaders
        );
        return;
      }

      // =======================================================================
      // 1. Control Plane API (/control-plane/v1/*)
      // =======================================================================
      if (pathname === '/control-plane/v1/tenants' && req.method === 'GET') {
        const body = { tenants: engine.listTenants() };
        sendJson(res, 200, body, routingHeaders);
        return;
      }

      if (pathname === '/control-plane/v1/tenants' && req.method === 'POST') {
        const reqBody = await readJsonBody(req);
        const created = engine.provisionTenant(reqBody);
        const newRouting = engine.resolveTenantRouting(created.tenant_id, created.isolation_mode);
        sendJson(res, 201, created, {
          ...newRouting.headers,
          'X-BFF-Engine': 'builtin-contract-engine'
        });
        return;
      }

      const cpVerifyMatch = pathname.match(/^\/control-plane\/v1\/tenants\/([^/]+)\/verify-isolation$/);
      if (cpVerifyMatch && req.method === 'POST') {
        const targetTenantId = decodeURIComponent(cpVerifyMatch[1]);
        const targetRouting = engine.resolveTenantRouting(targetTenantId);
        const report = engine.verifyTenantIsolation(targetTenantId);
        sendJson(res, 200, report, {
          ...targetRouting.headers,
          'X-BFF-Engine': 'builtin-contract-engine'
        });
        return;
      }

      const cpTenantMatch = pathname.match(/^\/control-plane\/v1\/tenants\/([^/]+)$/);
      if (cpTenantMatch && req.method === 'GET') {
        const targetTenantId = decodeURIComponent(cpTenantMatch[1]);
        const tenantRecord = engine.getTenant(targetTenantId);
        if (!tenantRecord) {
          sendJson(res, 404, { status: 'ERROR', error_code: 'TENANT_NOT_FOUND' }, routingHeaders);
          return;
        }
        const targetRouting = engine.resolveTenantRouting(targetTenantId);
        sendJson(res, 200, tenantRecord, {
          ...targetRouting.headers,
          'X-BFF-Engine': 'builtin-contract-engine'
        });
        return;
      }

      // =======================================================================
      // 2. Loyalty Core, Tenant Admin & Member API (/v1/*)
      // =======================================================================
      if (pathname.startsWith('/v1/')) {
        const reqBody = ['POST', 'PUT', 'PATCH'].includes(req.method) ? await readJsonBody(req) : {};
        const tenantId = routing.tenant.tenant_id;
        const idempotencyKey = req.headers['idempotency-key']
          ? String(req.headers['idempotency-key'])
          : reqBody.idempotency_key || null;
        const debugTxTime = req.headers['x-debug-tx-time'] ?? reqBody.tx_time ?? parsedUrl.searchParams.get('tx_time');

        if (pathname === '/v1/earns' && req.method === 'POST') {
          const result = engine.earn(tenantId, {
            ...reqBody,
            idempotency_key: idempotencyKey,
            tx_time: debugTxTime
          });
          sendJson(res, result.httpStatus, result.body, routingHeaders);
          return;
        }

        if (pathname === '/v1/redemptions' && req.method === 'POST') {
          const result = engine.redeem(tenantId, {
            ...reqBody,
            idempotency_key: idempotencyKey,
            tx_time: debugTxTime
          });
          sendJson(res, result.httpStatus, result.body, routingHeaders);
          return;
        }

        if (pathname === '/v1/returns' && req.method === 'POST') {
          const result = engine.processReturn(tenantId, {
            ...reqBody,
            idempotency_key: idempotencyKey,
            tx_time: debugTxTime
          });
          sendJson(res, result.httpStatus, result.body, routingHeaders);
          return;
        }

        if (pathname === '/v1/adjustments' && req.method === 'POST') {
          const result = engine.adjust(
            tenantId,
            {
              ...reqBody,
              idempotency_key: idempotencyKey,
              tx_time: debugTxTime
            },
            req.headers
          );
          sendJson(res, result.httpStatus, result.body, routingHeaders);
          return;
        }

        const qrMatch = pathname.match(/^\/v1\/wallets\/([^/]+)\/qr-token$/);
        if (qrMatch && req.method === 'POST') {
          const walletId = decodeURIComponent(qrMatch[1]);
          const tokenPayload = engine.issueQrToken(tenantId, walletId);
          sendJson(res, 200, tokenPayload, routingHeaders);
          return;
        }

        const walletMatch = pathname.match(/^\/v1\/wallets\/([^/]+)$/);
        if (walletMatch && req.method === 'GET') {
          const walletId = decodeURIComponent(walletMatch[1]);
          const view = engine.getWalletView(tenantId, walletId, debugTxTime);
          sendJson(res, 200, view, routingHeaders);
          return;
        }

        const txMatch = pathname.match(/^\/v1\/transactions\/([^/]+)$/);
        if (txMatch && req.method === 'GET') {
          const txId = decodeURIComponent(txMatch[1]);
          const tx = engine.getTransaction(tenantId, txId);
          if (!tx) {
            sendJson(res, 404, { status: 'ERROR', error_code: 'TX_NOT_FOUND', tx_id: txId }, routingHeaders);
            return;
          }
          sendJson(res, 200, tx, routingHeaders);
          return;
        }

        if (pathname === '/v1/reviews' && req.method === 'GET') {
          const list = engine.listReviews(tenantId);
          sendJson(res, 200, list, routingHeaders);
          return;
        }

        const resolveMatch = pathname.match(/^\/v1\/reviews\/([^/]+)\/resolve$/);
        if (resolveMatch && req.method === 'POST') {
          const caseId = decodeURIComponent(resolveMatch[1]);
          const result = engine.resolveReview(tenantId, caseId, reqBody);
          sendJson(res, result.httpStatus, result.body, routingHeaders);
          return;
        }

        const piiMatch = pathname.match(/^\/v1\/members\/([^/]+)\/pii-decrypt$/);
        if (piiMatch && req.method === 'POST') {
          const memberPseudoId = decodeURIComponent(piiMatch[1]);
          const actorRole = String(req.headers['x-actor-role'] || reqBody.actor_role || 'CS_OPERATOR');
          const piiResult = engine.decryptMemberPii(tenantId, memberPseudoId, actorRole, reqBody);
          sendJson(res, 200, piiResult, routingHeaders);
          return;
        }

        if (pathname === '/v1/ai/cs-draft' && req.method === 'POST') {
          const draft = engine.generateCsDraft(tenantId, reqBody);
          sendJson(res, 200, draft, routingHeaders);
          return;
        }

        if (pathname === '/v1/ai/campaign-sim' && req.method === 'POST') {
          const sim = engine.simulateCampaign(tenantId, reqBody);
          sendJson(res, 200, sim, routingHeaders);
          return;
        }

        if (pathname === '/v1/demo/reset' && req.method === 'POST') {
          const walletId = reqBody.wallet_id || 'w-demo-01';
          const view = engine.seedDemoWallet(tenantId, walletId);
          sendJson(res, 200, view, routingHeaders);
          return;
        }

        if (pathname === '/v1/demo/advance-clock' && req.method === 'POST') {
          const walletId = reqBody.wallet_id || 'w-demo-01';
          const targetEpoch = reqBody.target_epoch ?? debugTxTime;
          const resBody = engine.advanceClockAndSweep(tenantId, walletId, targetEpoch);
          sendJson(res, 200, resBody, routingHeaders);
          return;
        }

        if (pathname === '/v1/trace/execute' && req.method === 'POST') {
          const traceOut = engine.executeTrace(reqBody);
          sendJson(res, 200, traceOut, routingHeaders);
          return;
        }

        sendJson(res, 404, { status: 'ERROR', error_code: 'ENDPOINT_NOT_FOUND', path: pathname }, routingHeaders);
        return;
      }

      // =======================================================================
      // 3. Static Portal Serving (/, /control-plane/, /tenant-admin/, /member-app/)
      // =======================================================================
      if (req.method === 'GET' && await servePortal(res, pathname, routingHeaders)) return;

      sendJson(res, 404, { error: 'Not Found', path: pathname }, routingHeaders);
    } catch (err) {
      const status = err.statusCode || 500;
      sendJson(res, status, {
        status: 'ERROR',
        error_code: err.code || 'BAD_REQUEST',
        message: err.message || 'Internal Server Error'
      });
    }
  });

  return { server, engine };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === __filename;
if (isMain) {
  const requestedPort = Number(process.env.PORT ?? 3000);
  const host = process.env.HOST || '127.0.0.1';
  const { server } = createDemoBffServer();
  server.listen(requestedPort, host, () => {
    const addr = server.address();
    const actualPort = typeof addr === 'object' && addr ? addr.port : requestedPort;
    console.log(`[DEMO] HorizonDB Loyalty BFF listening on http://${host}:${actualPort}`);
  });
}
