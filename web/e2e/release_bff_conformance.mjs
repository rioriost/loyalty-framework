import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { once } from 'node:events';
import http from 'node:http';
import { createBffServer } from '../bff/server.mjs';

const requests = [
  { method: 'POST', path: '/v1/earns', query: '?fixture=earn', outcome: 'response', status: 201 },
  { method: 'POST', path: '/v1/redemptions', query: '', outcome: 'response', status: 409 },
  { method: 'GET', path: '/control-plane/v1/tenants', query: '?fixture=tenants', outcome: 'response', status: 500 },
  { method: 'GET', path: '/bff/rust-health', query: '?fixture=removed', outcome: 'response', status: 200 },
  { method: 'POST', path: '/v1/debug/run-trace', query: '', outcome: 'local' },
  { method: 'GET', path: '/v1/demo/fixture', query: '', outcome: 'local' },
  { method: 'POST', path: '/v1/trace/execute', query: '', outcome: 'local' },
  { method: 'GET', path: '/not-a-portal', query: '', outcome: 'local' },
  { method: 'POST', path: '/v1/returns', query: '', outcome: 'timeout' },
  { method: 'POST', path: '/v1/adjustments', query: '', outcome: 'unavailable' }
];

const expected = JSON.parse(execFileSync(process.argv[2], ['--release-model', 'bff-production'], {
  input: JSON.stringify(requests), encoding: 'utf8', timeout: 15000
}));
assert.equal(expected.length, requests.length);
assert.throws(() => createBffServer({ rustApiUrl: '' }), /RUST_API_URL/);

async function start(server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return `http://127.0.0.1:${server.address().port}`;
}

async function stop(server) {
  if (!server?.listening) return;
  const closed = once(server, 'close');
  server.close();
  server.closeAllConnections();
  await closed;
}

const observed = [];
let active;
const fixtureBody = { from: 'controlled-upstream' };
const approval = 'synthetic-approval-token';
const upstream = http.createServer((req, res) => {
  assert.equal(req.headers['x-adjustment-approval'],
    req.url === '/v1/adjustments' && req.method === 'POST' ? approval : undefined);
  assert.equal(req.headers['x-approver-id'], undefined);
  observed.push({ method: req.method, url: req.url });
  if (active.outcome === 'unavailable') {
    req.socket.destroy();
    return;
  }
  res.writeHead(active.status ?? 200, { 'Content-Type': 'application/json' });
  if (active.outcome === 'timeout') {
    res.write('{"unfinished":');
    return;
  }
  res.end(JSON.stringify(fixtureBody));
});

let bff;
try {
  const rustApiUrl = await start(upstream);
  ({ server: bff } = createBffServer({ rustApiUrl, proxyTimeoutMs: 1000 }));
  const origin = await start(bff);
  for (const [index, request] of requests.entries()) {
    active = request;
    observed.length = 0;
    const actual = await fetch(`${origin}${request.path}${request.query}`, {
      method: request.method,
      headers: { 'X-Adjustment-Approval': approval, 'X-Approver-Id': 'untrusted-principal' },
      signal: AbortSignal.timeout(5000)
    });
    const payload = await actual.json();
    const { target, response } = expected[index];
    assert.deepEqual(observed, target === null ? [] : [{ method: request.method, url: target }], request.path);
    assert.deepEqual({
      status: actual.status,
      engine: actual.headers.get('x-bff-engine'),
      error_code: payload.error_code ?? null
    }, response, request.path);
    if (request.outcome === 'response') assert.deepEqual(payload, fixtureBody, request.path);
  }
} finally {
  await stop(bff);
  await stop(upstream);
}
