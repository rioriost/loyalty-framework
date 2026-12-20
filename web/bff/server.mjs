import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { servePortal } from './static.mjs';

const forwardRequestHeaders = ['authorization', 'content-type', 'idempotency-key', 'x-tenant-id'];
const forwardResponseHeaders = ['content-type', 'www-authenticate'];
const bodyLimit = 64 * 1024;

function respond(res, status, body, engine = 'rust-api-proxy-error') {
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'X-BFF-Engine': engine
  });
  res.end(JSON.stringify(body));
}

export function createBffServer(options = {}) {
  let upstream;
  try {
    upstream = new URL(options.rustApiUrl ?? process.env.RUST_API_URL ?? '');
  } catch {
    throw new Error('RUST_API_URL must specify the production Rust API');
  }
  if (!['http:', 'https:'].includes(upstream.protocol) || upstream.username || upstream.password ||
      upstream.pathname !== '/' || upstream.search || upstream.hash) {
    throw new Error('RUST_API_URL must be an HTTP(S) origin without credentials or a path');
  }
  const timeoutMs = Number(options.proxyTimeoutMs ?? process.env.BFF_PROXY_TIMEOUT_MS ?? 10000);
  if (!Number.isSafeInteger(timeoutMs) || timeoutMs < 1 || timeoutMs > 120000) {
    throw new Error('BFF_PROXY_TIMEOUT_MS must be an integer from 1 to 120000');
  }
  const server = http.createServer(async (req, res) => {
    let pathname, search;
    try {
      ({ pathname, search } = new URL(req.url, 'http://localhost'));
    } catch {
      respond(res, 400, { status: 'ERROR', error_code: 'INVALID_REQUEST_TARGET' });
      return;
    }
    if (pathname.startsWith('/v1/demo/') || pathname.startsWith('/v1/debug/') || pathname === '/v1/trace/execute') {
      respond(res, 403, { status: 'ERROR', error_code: 'DEMO_ENDPOINT_DISABLED_IN_PRODUCTION' });
      return;
    }
    const health = req.method === 'GET' && ['/healthz', '/bff/health', '/bff/rust-health'].includes(pathname);
    if (!health && !pathname.startsWith('/v1/') && !pathname.startsWith('/control-plane/v1/')) {
      try {
        if (req.method === 'GET' && await servePortal(res, pathname)) return;
      } catch (error) {
        console.error('Read static portal:', error.message);
        respond(res, 500, { status: 'ERROR', error_code: 'STATIC_PORTAL_UNAVAILABLE' });
        return;
      }
      respond(res, 404, { status: 'ERROR', error_code: 'ENDPOINT_NOT_FOUND' });
      return;
    }
    const headers = {};
    for (const name of forwardRequestHeaders) {
      if (typeof req.headers[name] === 'string') headers[name] = req.headers[name];
    }
    if (req.method === 'POST' && pathname === '/v1/adjustments' &&
        typeof req.headers['x-adjustment-approval'] === 'string') {
      headers['x-adjustment-approval'] = req.headers['x-adjustment-approval'];
    }
    let body;
    if (req.method !== 'GET' && req.method !== 'HEAD') {
      const chunks = [];
      let size = 0;
      try {
        for await (const chunk of req.iterator({ destroyOnReturn: false })) {
          size += chunk.length;
          if (size > bodyLimit) {
            respond(res, 413, { status: 'ERROR', error_code: 'REQUEST_TOO_LARGE' });
            req.resume();
            return;
          }
          chunks.push(chunk);
        }
      } catch (error) {
        console.error('Read client request:', error.message);
        if (!res.destroyed) respond(res, 400, { status: 'ERROR', error_code: 'INVALID_REQUEST' });
        return;
      }
      body = Buffer.concat(chunks);
    }
    const target = new URL(upstream);
    target.pathname = health ? '/healthz' : pathname;
    target.search = health ? '' : search;
    const signal = AbortSignal.timeout(timeoutMs);
    try {
      const result = await fetch(target, { method: req.method, headers, body, signal, redirect: 'manual' });
      const data = Buffer.from(await result.arrayBuffer());
      const responseHeaders = { 'Cache-Control': 'no-store', 'X-BFF-Engine': 'rust-api-proxy' };
      for (const name of forwardResponseHeaders) {
        if (result.headers.has(name)) responseHeaders[name] = result.headers.get(name);
      }
      res.writeHead(result.status, responseHeaders);
      res.end(data);
    } catch (error) {
      if (!signal.aborted) console.error('Rust API proxy:', error.message);
      const idempotencyKey = headers['idempotency-key']?.trim() || null;
      respond(res, signal.aborted ? 504 : 502, {
        status: 'ERROR',
        error_code: signal.aborted ? 'UPSTREAM_OUTCOME_UNKNOWN' : 'UPSTREAM_RUST_API_UNAVAILABLE',
        outcome_unknown: req.method !== 'GET' && req.method !== 'HEAD',
        retry_safe_with_same_idempotency_key: Boolean(idempotencyKey),
        idempotency_key: idempotencyKey
      });
    }
  });
  return { server };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const port = Number(process.env.PORT ?? 3000);
  const host = process.env.HOST || '127.0.0.1';
  const { server } = createBffServer();
  server.listen(port, host, () => console.log(`HorizonDB Loyalty BFF listening on ${host}:${server.address().port}`));
}
