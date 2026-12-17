import fs from 'node:fs/promises';
import { fileURLToPath } from 'node:url';

const portals = new Set(['control-plane', 'tenant-admin', 'member-app']);
const assets = new Map([
  ['index.html', 'text/html; charset=utf-8'],
  ['app.js', 'application/javascript; charset=utf-8'],
  ['manifest.json', 'application/json; charset=utf-8']
]);

export async function servePortal(res, pathname, headers = {}) {
  const [portal, file = '', ...rest] = pathname.slice(1).split('/');
  const asset = file || 'index.html';
  if (rest.length || !assets.has(asset) || (!portals.has(portal) && pathname !== '/' && pathname !== '/index.html')) {
    return false;
  }
  const key = portals.has(portal) ? `${portal}/${asset}` : 'index.html';
  try {
    const data = await fs.readFile(fileURLToPath(new URL(`../${key}`, import.meta.url)));
    res.writeHead(200, { 'Content-Type': assets.get(asset), 'Cache-Control': 'no-store', ...headers });
    res.end(data);
    return true;
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    return false;
  }
}
