#!/usr/bin/env node
/**
 * Standalone Demo BFF Entrypoint (`web/bff/demo-server.mjs`)
 * Explicitly runs `LoyaltyContractEngine` in isolated `demo` mode (`rustApiUrl: null`).
 * Separated from production BFF proxy mode so production deployments never silently
 * fall back to an in-memory JS ledger when the upstream Rust API fails or times out.
 */
import { createBffServer } from './server.mjs';

const requestedPort = Number(process.env.PORT ?? 3000);
const host = process.env.HOST || (process.env.PORT ? '0.0.0.0' : '127.0.0.1');

const { server } = createBffServer({
  mode: 'demo',
  rustApiUrl: null
});

server.listen(requestedPort, host, () => {
  const addr = server.address();
  const actualPort = typeof addr === 'object' && addr ? addr.port : requestedPort;
  console.log(
    `[DEMO MODE] HorizonDB Loyalty Demo BFF (in-memory simulation engine) listening on http://${host}:${actualPort}`
  );
});
