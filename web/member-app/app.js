const STORAGE_TENANT_KEY = 'loyalty_active_tenant_id';
const WALLET_ID = 'w-demo-01';

const EPOCH_2026_07_25 = 1784937600;
const EPOCH_2026_07_31 = 1785456000;
const EPOCH_2026_08_01 = 1785542400;
const EPOCH_2026_08_03 = 1785715200;
const EPOCH_2026_11_30 = 1796083200;

let tenants = [];
let activeTenantId = localStorage.getItem(STORAGE_TENANT_KEY) || 'tenant-retail-a';
let walletView = null;
let qrCountdown = 60;
let scenarioStep = 3;
let lastCommandSpec = null;
let activeTxFilter = 'ALL';
let activeCodeMode = 'BOTH'; // 'BOTH' | 'QR' | 'BAR'
let latestQrData = null;

function formatEpochDate(epoch) {
  const num = Number(epoch);
  if (num > 1000000000) {
    return new Date(num * 1000).toISOString().slice(0, 10);
  }
  return `t=${num}`;
}

// =============================================================================
// ISO/IEC 18004 Standard 2D QR Code SVG Generator (Version 4-L, 33x33 Matrix)
// Byte Mode + GF(256) Reed-Solomon Error Correction (80 data + 20 EC codewords)
// =============================================================================
const GF_EXP = new Uint8Array(512);
const GF_LOG = new Uint8Array(256);
(() => {
  let x = 1;
  for (let i = 0; i < 255; i++) {
    GF_EXP[i] = x;
    GF_LOG[x] = i;
    x <<= 1;
    if (x & 0x100) x ^= 0x11d;
  }
  for (let i = 255; i < 512; i++) {
    GF_EXP[i] = GF_EXP[i - 255];
  }
})();

function gfMul(a, b) {
  if (a === 0 || b === 0) return 0;
  return GF_EXP[GF_LOG[a] + GF_LOG[b]];
}

function rsGeneratorPoly(degree) {
  let poly = new Uint8Array([1]);
  for (let i = 0; i < degree; i++) {
    const next = new Uint8Array(poly.length + 1);
    const root = GF_EXP[i];
    for (let j = 0; j < poly.length; j++) {
      next[j] ^= poly[j];
      next[j + 1] ^= gfMul(poly[j], root);
    }
    poly = next;
  }
  return poly;
}

function rsComputeRemainder(dataBytes, ecDegree) {
  const gen = rsGeneratorPoly(ecDegree);
  const rem = new Uint8Array(ecDegree);
  for (let i = 0; i < dataBytes.length; i++) {
    const factor = dataBytes[i] ^ rem[0];
    rem.copyWithin(0, 1);
    rem[ecDegree - 1] = 0;
    if (factor !== 0) {
      for (let j = 0; j < ecDegree; j++) {
        rem[j] ^= gfMul(gen[j + 1], factor);
      }
    }
  }
  return rem;
}

function encodeQrVersion4LMatrix(text) {
  const size = 33; // Version 4: 33x33
  const dataCapacity = 80;
  const ecCount = 20;

  const utf8 = Array.from(new TextEncoder().encode(String(text))).slice(0, 78);
  const bits = [];
  const pushBits = (val, len) => {
    for (let i = len - 1; i >= 0; i--) {
      bits.push((val >>> i) & 1);
    }
  };

  // Byte mode indicator (0100) + 8-bit character count
  pushBits(0b0100, 4);
  pushBits(utf8.length, 8);
  for (const b of utf8) pushBits(b, 8);

  // Terminator (up to 4 zeros)
  const maxDataBits = dataCapacity * 8;
  for (let i = 0; i < 4 && bits.length < maxDataBits; i++) bits.push(0);
  while (bits.length % 8 !== 0) bits.push(0);

  const dataBytes = new Uint8Array(dataCapacity);
  for (let i = 0; i < bits.length / 8; i++) {
    let byteVal = 0;
    for (let b = 0; b < 8; b++) byteVal = (byteVal << 1) | bits[i * 8 + b];
    dataBytes[i] = byteVal;
  }
  const padBytes = [0xec, 0x11];
  for (let i = bits.length / 8, p = 0; i < dataCapacity; i++, p ^= 1) {
    dataBytes[i] = padBytes[p];
  }

  const ecBytes = rsComputeRemainder(dataBytes, ecCount);
  const codewords = new Uint8Array(dataCapacity + ecCount);
  codewords.set(dataBytes, 0);
  codewords.set(ecBytes, dataCapacity);

  const modules = Array.from({ length: size }, () => new Uint8Array(size));
  const isFunc = Array.from({ length: size }, () => new Uint8Array(size));

  const setFunctionModule = (r, c, dark) => {
    if (r >= 0 && r < size && c >= 0 && c < size) {
      modules[r][c] = dark ? 1 : 0;
      isFunc[r][c] = 1;
    }
  };

  // Finder patterns (7x7) + separators at (0,0), (0, size-7), (size-7, 0)
  const drawFinder = (topR, leftC) => {
    for (let dr = -1; dr <= 7; dr++) {
      for (let dc = -1; dc <= 7; dc++) {
        const r = topR + dr;
        const c = leftC + dc;
        const inOuter = dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6;
        const onBorder = dr === 0 || dr === 6 || dc === 0 || dc === 6;
        const inCore = dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4;
        setFunctionModule(r, c, inOuter && (onBorder || inCore));
      }
    }
  };
  drawFinder(0, 0);
  drawFinder(0, size - 7);
  drawFinder(size - 7, 0);

  // Timing patterns on row 6 and col 6
  for (let i = 8; i < size - 8; i++) {
    setFunctionModule(6, i, i % 2 === 0);
    setFunctionModule(i, 6, i % 2 === 0);
  }

  // Alignment pattern for Version 4 at center (26, 26)
  for (let dr = -2; dr <= 2; dr++) {
    for (let dc = -2; dc <= 2; dc++) {
      const dist = Math.max(Math.abs(dr), Math.abs(dc));
      setFunctionModule(26 + dr, 26 + dc, dist !== 1);
    }
  }

  // Dark module at (4*4 + 9, 8) = (25, 8)
  setFunctionModule(size - 8, 8, true);

  // Reserve format information areas
  for (let i = 0; i <= 8; i++) {
    if (i !== 6) {
      isFunc[8][i] = 1;
      isFunc[i][8] = 1;
    }
  }
  for (let i = 0; i < 8; i++) {
    isFunc[8][size - 1 - i] = 1;
    isFunc[size - 1 - i][8] = 1;
  }

  // Place data & EC bits in upward/downward 2-column zig-zag
  let bitIdx = 0;
  const totalBits = codewords.length * 8;
  let upward = true;
  for (let rightCol = size - 1; rightCol >= 1; rightCol -= 2) {
    if (rightCol === 6) rightCol = 5; // skip vertical timing line
    for (let step = 0; step < size; step++) {
      const r = upward ? size - 1 - step : step;
      for (let dc = 0; dc < 2; dc++) {
        const c = rightCol - dc;
        if (!isFunc[r][c]) {
          let dark = false;
          if (bitIdx < totalBits) {
            dark = ((codewords[bitIdx >>> 3] >>> (7 - (bitIdx & 7))) & 1) === 1;
            bitIdx++;
          }
          // Mask pattern 0: (r + c) % 2 === 0
          if ((r + c) % 2 === 0) dark = !dark;
          modules[r][c] = dark ? 1 : 0;
        }
      }
    }
    upward = !upward;
  }

  // Format information bits for Error Correction Level L (01) + Mask 0 (000) -> 0x77c4
  const formatBits = 0x77c4;
  const getFmtBit = (i) => ((formatBits >>> i) & 1) === 1;
  for (let i = 0; i <= 5; i++) setFunctionModule(8, i, getFmtBit(i));
  setFunctionModule(8, 7, getFmtBit(6));
  setFunctionModule(8, 8, getFmtBit(7));
  setFunctionModule(7, 8, getFmtBit(8));
  for (let i = 9; i < 15; i++) setFunctionModule(14 - i, 8, getFmtBit(i));

  for (let i = 0; i < 8; i++) setFunctionModule(8, size - 1 - i, getFmtBit(i));
  for (let i = 8; i < 15; i++) setFunctionModule(size - 15 + i, 8, getFmtBit(i));

  return modules;
}

function buildQrCodeSvg(payloadText) {
  const matrix = encodeQrVersion4LMatrix(payloadText);
  const size = matrix.length;
  const margin = 2;
  const viewSize = size + margin * 2;
  const paths = [];
  for (let r = 0; r < size; r++) {
    for (let c = 0; c < size; c++) {
      if (matrix[r][c]) {
        paths.push(`M${c + margin},${r + margin}h1v1h-1z`);
      }
    }
  }
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${viewSize} ${viewSize}" role="img" aria-label="QR Code">
    <rect width="${viewSize}" height="${viewSize}" fill="#ffffff"/>
    <path d="${paths.join('')}" fill="#0d2627"/>
    <rect x="${margin + 13.4}" y="${margin + 13.4}" width="6.2" height="6.2" rx="1.2" fill="#ffffff" stroke="#103c3d" stroke-width="0.45"/>
    <text x="${margin + 16.5}" y="${margin + 17.8}" text-anchor="middle" font-size="3.9" font-weight="900" font-family="-apple-system,sans-serif" fill="#103c3d">P</text>
  </svg>`;
}

// =============================================================================
// 1D Code-128 Style High-Contrast Barcode SVG Generator
// =============================================================================
function buildBarcodeSvg(tokenSeed) {
  const clean = String(tokenSeed || '880083920001');
  const bars = [];
  // Start pattern (Code-128 Start B)
  bars.push(2, 1, 1, 2, 1, 4);
  for (let i = 0; i < Math.min(clean.length, 18); i++) {
    const code = clean.charCodeAt(i);
    const b1 = (code % 3) + 1;
    const s1 = ((code >> 2) % 2) + 1;
    const b2 = ((code >> 3) % 3) + 1;
    const s2 = ((code >> 5) % 2) + 1;
    bars.push(b1, s1, b2, s2);
  }
  // Stop pattern
  bars.push(2, 3, 3, 1, 1, 1, 2);

  let x = 4;
  const rects = [];
  for (let i = 0; i < bars.length; i++) {
    const w = bars[i];
    if (i % 2 === 0) {
      rects.push(`<rect x="${x}" y="2" width="${w}" height="34" fill="#0d2627"/>`);
    }
    x += w;
  }
  const totalWidth = x + 4;
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${totalWidth} 38" preserveAspectRatio="none" role="img" aria-label="1D Barcode">
    <rect width="${totalWidth}" height="38" fill="#ffffff"/>
    ${rects.join('')}
  </svg>`;
}

function formatMemberCardDigits(pseudoId, token) {
  const hex = `${pseudoId || ''}${token || ''}`.replace(/[^0-9a-fA-F]/g, '').padEnd(12, '8');
  const digits = hex
    .slice(0, 12)
    .split('')
    .map((ch) => String(parseInt(ch, 16) % 10))
    .join('');
  return `8800-${digits.slice(0, 4)}-${digits.slice(4, 8)}`;
}

async function loadTenants() {
  const resp = await fetch('/control-plane/v1/tenants');
  const data = await resp.json();
  tenants = data.tenants || [];
  const sel = document.getElementById('sel-tenant');
  sel.innerHTML = '';
  for (const t of tenants) {
    const opt = document.createElement('option');
    opt.value = t.tenant_id;
    opt.textContent = `${t.tenant_name} (${t.isolation_mode})`;
    if (t.tenant_id === activeTenantId) opt.selected = true;
    sel.appendChild(opt);
  }
}

async function issueNewQrToken() {
  const resp = await fetch(`/v1/wallets/${encodeURIComponent(WALLET_ID)}/qr-token`, {
    method: 'POST',
    headers: { 'X-Tenant-Id': activeTenantId }
  });
  const data = await resp.json();
  latestQrData = data;
  qrCountdown = data.ttl_seconds || 60;

  const qrUri = `horizon-loyalty://v1/card?t=${activeTenantId}&m=${data.member_pseudo_id}&k=${data.token}`;
  const qrSvg = buildQrCodeSvg(qrUri);
  const barcodeSvg = buildBarcodeSvg(`${data.member_pseudo_id}-${data.token}`);
  const cardNumber = formatMemberCardDigits(data.member_pseudo_id, data.token);

  const qrBox = document.getElementById('qr-svg-box');
  if (qrBox) qrBox.innerHTML = qrSvg;
  const zoomQrBox = document.getElementById('qr-zoom-svg-box');
  if (zoomQrBox) zoomQrBox.innerHTML = qrSvg;

  const barBox = document.getElementById('barcode-svg-box');
  if (barBox) barBox.innerHTML = barcodeSvg;
  const zoomBarBox = document.getElementById('barcode-zoom-svg-box');
  if (zoomBarBox) zoomBarBox.innerHTML = barcodeSvg;

  const numEl = document.getElementById('pwa-member-number');
  if (numEl) numEl.textContent = cardNumber;
  const barDigitsEl = document.getElementById('barcode-human-digits');
  if (barDigitsEl) barDigitsEl.textContent = cardNumber.replace(/-/g, ' ');
  const zoomNumEl = document.getElementById('qr-zoom-member-num');
  if (zoomNumEl) zoomNumEl.textContent = cardNumber;
  const zoomTokenEl = document.getElementById('qr-zoom-token-label');
  if (zoomTokenEl) zoomTokenEl.textContent = `${data.member_pseudo_id} · ${data.token}`;

  document.getElementById('qr-barcode-bars').textContent =
    data.barcode_visual || '|||| ||| |||| || ||||| ||| ||||';
  document.getElementById('qr-token-str').textContent = `${data.member_pseudo_id} · ${data.token}`;
  document.getElementById('qr-countdown').textContent = String(qrCountdown);
}

function updateCodeDisplayMode(mode) {
  activeCodeMode = mode;
  const qrStage = document.getElementById('qr-main-stage');
  const barStage = document.getElementById('barcode-stage');
  if (qrStage) qrStage.style.display = mode === 'BAR' ? 'none' : 'flex';
  if (barStage) barStage.style.display = mode === 'QR' ? 'none' : 'block';

  const mapping = {
    BOTH: 'mode-btn-both',
    QR: 'mode-btn-qr',
    BAR: 'mode-btn-bar'
  };
  for (const [key, btnId] of Object.entries(mapping)) {
    const btn = document.getElementById(btnId);
    if (btn) btn.setAttribute('aria-pressed', String(key === mode));
  }
}

async function refreshWallet() {
  const resp = await fetch(`/v1/wallets/${encodeURIComponent(WALLET_ID)}`, {
    headers: { 'X-Tenant-Id': activeTenantId }
  });
  const stampHdr = resp.headers.get('x-routed-stamp-endpoint');
  const rlsHdr = resp.headers.get('x-rls-context-tenant');
  const routingEl = document.getElementById('hdr-routing-status');
  if (routingEl) {
    routingEl.textContent = rlsHdr
      ? `RLS Shared (${rlsHdr})`
      : `Stamp Dedicated (${activeTenantId})`;
    routingEl.title = rlsHdr
      ? `X-RLS-Context-Tenant: ${rlsHdr}`
      : `X-Routed-Stamp-Endpoint: ${stampHdr || '-'}`;
  }

  walletView = await resp.json();
  renderPwa();
}

function renderTierProgress(selectedTier, fefoLots) {
  const headerSurface = document.getElementById('pwa-header-surface');
  if (headerSurface) headerSurface.setAttribute('data-tier', selectedTier);

  const tierIcons = {
    PLATINUM: '◆ PLATINUM',
    GOLD: '★ GOLD',
    SILVER: '● SILVER',
    REGULAR: '○ REGULAR'
  };
  document.getElementById('pwa-tier-badge').textContent = tierIcons[selectedTier] || selectedTier;

  const totalEarnedPts = (fefoLots || []).reduce((acc, l) => acc + (Number(l.initial_points) || 0), 0);
  const tierThresholds = {
    REGULAR: { next: 'SILVER', targetPts: 100, rate: 0.01 },
    SILVER: { next: 'GOLD', targetPts: 200, rate: 0.015 },
    GOLD: { next: 'PLATINUM', targetPts: 500, rate: 0.02 },
    PLATINUM: { next: null, targetPts: 500, rate: 0.03 }
  };
  const cfg = tierThresholds[selectedTier] || tierThresholds.GOLD;
  const summaryEl = document.getElementById('pwa-next-tier-summary');
  const fillEl = document.getElementById('pwa-rank-progress-fill');
  const barEl = document.getElementById('pwa-rank-progressbar');
  const periodEl = document.getElementById('pwa-rank-period');
  const pctEl = document.getElementById('pwa-rank-pct');

  if (!cfg.next) {
    const pct = 100;
    if (summaryEl) summaryEl.textContent = '最高ランク PLATINUM 達成済';
    if (fillEl) fillEl.style.width = `${pct}%`;
    if (barEl) barEl.setAttribute('aria-valuenow', String(pct));
    if (periodEl) periodEl.textContent = `獲得累計: ${totalEarnedPts} pt（常時還元率 3.0%）`;
    if (pctEl) pctEl.textContent = '100%';
  } else {
    const remainingPts = Math.max(0, cfg.targetPts - totalEarnedPts);
    const remainingYen = Math.round(remainingPts / cfg.rate);
    const pct = Math.min(100, Math.round((totalEarnedPts / cfg.targetPts) * 100));
    if (summaryEl) {
      summaryEl.textContent =
        remainingPts > 0
          ? `${cfg.next}まで あと ${remainingPts} pt`
          : `${cfg.next}昇格条件達成済`;
    }
    if (fillEl) fillEl.style.width = `${pct}%`;
    if (barEl) barEl.setAttribute('aria-valuenow', String(pct));
    if (periodEl) {
      periodEl.textContent =
        remainingPts > 0
          ? `獲得累計 ${totalEarnedPts} pt（購買 ${remainingYen.toLocaleString()}円相当で昇格）`
          : `獲得累計 ${totalEarnedPts} pt`;
    }
    if (pctEl) pctEl.textContent = `${pct}%`;
  }

  const tbody = document.getElementById('pwa-tier-tbody');
  if (tbody) {
    for (const tr of tbody.querySelectorAll('tr[data-row-tier]')) {
      const rowTier = tr.getAttribute('data-row-tier');
      const isCurrent = rowTier === selectedTier;
      tr.classList.toggle('active-tier-row', isCurrent);
      const firstCell = tr.querySelector('td');
      if (firstCell) {
        firstCell.textContent = isCurrent ? `${rowTier} (現在)` : rowTier;
      }
    }
  }
}

function renderPwa() {
  if (!walletView) return;
  const w = walletView.wallet;
  const tenant = tenants.find((t) => t.tenant_id === activeTenantId);
  const selectedTier = document.getElementById('sel-tier').value || w.tier_code || 'GOLD';

  document.getElementById('pwa-tenant-title').textContent =
    `${tenant ? tenant.tenant_name : activeTenantId} 公式アプリ`;
  document.getElementById('pwa-clock-label').textContent = formatEpochDate(w.current_epoch);
  document.getElementById('pwa-avail-balance').textContent = String(w.available_balance);
  const yenEl = document.getElementById('pwa-yen-equiv');
  if (yenEl) yenEl.textContent = `（${Number(w.available_balance).toLocaleString()}円相当）`;

  document.getElementById('pwa-sub-meta').textContent =
    `wallet_seq: #${w.wallet_seq} ／ 要審査: ${w.review_debt_total} pt`;

  const banner = document.getElementById('pwa-review-banner');
  banner.style.display = w.has_open_review || w.review_debt_total > 0 ? 'block' : 'none';

  // 3-Color Expiration Bucket Bar
  const buckets = walletView.expiration_buckets || {
    expiring_30d: 0,
    expiring_31_90d: 0,
    expiring_over_90d: 0
  };
  document.getElementById('bucket-30d').textContent = `${buckets.expiring_30d} pt`;
  document.getElementById('bucket-90d').textContent = `${buckets.expiring_31_90d} pt`;
  document.getElementById('bucket-over90d').textContent = `${buckets.expiring_over_90d} pt`;

  const regularPts = (buckets.expiring_31_90d || 0) + (buckets.expiring_over_90d || 0);
  const limitedPts = buckets.expiring_30d || 0;
  const regEl = document.getElementById('pwa-regular-pts');
  if (regEl) regEl.textContent = `${regularPts} pt`;
  const limEl = document.getElementById('pwa-limited-pts');
  if (limEl) limEl.textContent = `${limitedPts} pt`;

  const totalBucket = Math.max(
    1,
    buckets.expiring_30d + buckets.expiring_31_90d + buckets.expiring_over_90d
  );
  const bar = document.getElementById('pwa-bucket-bar');
  bar.innerHTML = '';
  const segments = [
    { val: buckets.expiring_30d, color: '#c94a29', label: '≤30d' },
    { val: buckets.expiring_31_90d, color: '#da9853', label: '31-90d' },
    { val: buckets.expiring_over_90d, color: '#2b7a78', label: '>90d' }
  ];
  for (const seg of segments) {
    if (seg.val > 0) {
      const el = document.createElement('div');
      el.style.width = `${Math.max(8, Math.round((seg.val / totalBucket) * 100))}%`;
      el.style.background = seg.color;
      el.title = `${seg.label}: ${seg.val} pt`;
      bar.appendChild(el);
    }
  }

  // Per-lot summary list & rank progress
  const lotListEl = document.getElementById('pwa-lot-list');
  lotListEl.innerHTML = '';
  const fefoLots = walletView.fefo_lots || walletView.lots || [];
  renderTierProgress(selectedTier, fefoLots);

  const activeLots = fefoLots.filter((l) => l.remaining_points > 0 && !l.is_expired);
  document.getElementById('pwa-nearest-expiry').textContent = activeLots[0]
    ? `最短失効: ${formatEpochDate(activeLots[0].expires_at)} に ${activeLots[0].remaining_points} pt 失効`
    : '直近で失効するポイントはありません';

  for (const l of fefoLots) {
    const row = document.createElement('div');
    row.style.cssText =
      'display:flex;justify-content:space-between;align-items:center;font-size:12px;padding:5px 0;border-bottom:1px dashed #d7e2d9';
    const statusChip = l.is_expired
      ? '<span style="background:#fbe6e2;color:#8c2318;padding:1px 6px;border-radius:4px;font-size:10px;font-weight:700">期限満了</span>'
      : '<span style="background:#e5f3ec;color:#145a3e;padding:1px 6px;border-radius:4px;font-size:10px;font-weight:700">有効</span>';
    row.innerHTML = `
      <span><code>${l.lot_id}</code> ${statusChip} <small style="color:#48665c">期限: ${formatEpochDate(l.expires_at)}</small></span>
      <span class="mono"><strong>${l.remaining_points} pt</strong> <small style="color:#48665c">/ 初期 ${l.initial_points} (失効 ${l.expired_points})</small></span>
    `;
    lotListEl.appendChild(row);
  }

  // Expandable Transaction History Drawers (with category filter)
  const drawersEl = document.getElementById('pwa-tx-drawers');
  drawersEl.innerHTML = '';
  const allTxs = walletView.recent_transactions || [];
  const filteredTxs = allTxs.filter((tx) => {
    if (activeTxFilter === 'ALL') return true;
    if (activeTxFilter === 'EARN') return tx.tx_kind === 'EARN';
    if (activeTxFilter === 'REDEEM') return tx.tx_kind === 'REDEEM';
    return tx.tx_kind !== 'EARN' && tx.tx_kind !== 'REDEEM';
  });

  if (filteredTxs.length === 0) {
    drawersEl.innerHTML =
      '<div style="font-size:12px;color:#526e65;padding:8px 2px">該当する取引履歴はありません。</div>';
  }

  const kindLabels = {
    EARN: 'ポイント獲得',
    REDEEM: 'ポイント利用 (FEFO)',
    PARTIAL_RETURN: '利用ポイント返還 (LIFO)',
    CLAWBACK: '獲得ポイント取消',
    EXPIRE_SWEEP: '有効期限満了失効'
  };

  for (const tx of filteredTxs) {
    const det = document.createElement('details');
    det.className = 'txdrawer';
    const deltaItems = (tx.deltas || [])
      .map(
        (d) =>
          `<li><code>${d.lot_id}</code>: <strong>${d.delta >= 0 ? '+' : ''}${d.delta} pt</strong> <span class="badge">${d.reason}</span></li>`
      )
      .join('');
    const signClass = tx.net_points >= 0 ? 'tx-plus' : 'tx-minus';
    const label = kindLabels[tx.tx_kind] || tx.tx_kind;
    det.innerHTML = `
      <summary>
        <span><code>#${tx.wallet_seq}</code> ${label} <small style="color:#526e65">(${formatEpochDate(tx.tx_epoch)})</small></span>
        <span class="mono ${signClass}">${tx.net_points >= 0 ? '+' : ''}${tx.net_points} pt</span>
      </summary>
      <div style="margin-top:6px;padding-top:6px;border-top:1px dashed #dfe7e0">
        <div class="mono" style="font-size:11px;color:#48665c">tx_id: ${tx.tx_id} ${tx.ref_tx_id ? `／ 元取引: ${tx.ref_tx_id}` : ''}</div>
        <ul style="margin:4px 0 0;padding-left:18px">${deltaItems || '<li>ロット変動なし（期限後即時失効相殺）</li>'}</ul>
      </div>
    `;
    drawersEl.appendChild(det);
  }

  // Invariants footer
  const inv = walletView.invariants || {};
  document.getElementById('inv-1').textContent =
    `✔ ① ロット保存則: ∑lot = ${w.available_balance} pt (${inv.lot_conservation_and_nonneg ? '非負成立' : '違反'})`;
  document.getElementById('inv-2').textContent =
    `✔ ② FEFO/未失効全順序: ${inv.fefo_deterministic_and_unexpired ? '成立' : '違反'}`;
  document.getElementById('inv-3').textContent =
    `✔ ③ 返還上限＆期限後中立: ${inv.partial_refund_bounded_and_post_exp_neutral ? '成立' : '違反'}`;
  document.getElementById('inv-4').textContent =
    `✔ ④ Clawback恒等式: ${inv.clawback_accounting_identity ? '成立' : '違反'} (未回収: ${w.review_debt_total} pt)`;
  document.getElementById('inv-5').textContent =
    `✔ ⑤ 冪等キー再送保護: ${inv.idempotency ? '有効' : '違反'}`;
}

async function sendCommand(path, body, idempotencyKey, debugTxTime = null) {
  const headers = {
    'Content-Type': 'application/json',
    'X-Tenant-Id': activeTenantId,
    'Idempotency-Key': idempotencyKey
  };
  if (debugTxTime !== null) {
    headers['X-Debug-Tx-Time'] = String(debugTxTime);
  }
  lastCommandSpec = { path, body, idempotencyKey, debugTxTime };

  const resp = await fetch(path, {
    method: 'POST',
    headers,
    body: JSON.stringify(body)
  });
  const data = await resp.json();
  const deltaText = (data.deltas || [])
    .map((d) => `${d.lot_id}:${d.delta >= 0 ? '+' : ''}${d.delta}(${d.reason})`)
    .join(', ');
  document.getElementById('sim-api-text').textContent =
    `POST ${path} [key=${idempotencyKey}] → HTTP ${resp.status} (${data.status}${data.idempotent_replay ? ' / IDEMPOTENT_REPLAY' : ''}): wallet_seq=#${data.wallet_seq}, avail=${data.available_balance} pt, deltas=[${deltaText}]`;

  await refreshWallet();
  return data;
}

async function cmdRefund50() {
  return sendCommand(
    '/v1/returns',
    {
      wallet_id: WALLET_ID,
      tx_id: 'tx-return-0725',
      mode: 'PARTIAL_RETURN',
      ref_tx_id: 'tx-seed-3',
      points: 50
    },
    'idem-return-0725-01',
    EPOCH_2026_07_25
  );
}

async function cmdExpireAug1() {
  const resp = await fetch('/v1/demo/advance-clock', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Tenant-Id': activeTenantId
    },
    body: JSON.stringify({
      wallet_id: WALLET_ID,
      target_epoch: EPOCH_2026_08_01
    })
  });
  const data = await resp.json();
  const deltaText = (data.deltas || [])
    .map((d) => `${d.lot_id}:${d.delta}(${d.reason})`)
    .join(', ');
  document.getElementById('sim-api-text').textContent =
    `CLOCK 2026-08-01 (EXPIRE_SWEEP) → wallet_seq=#${data.wallet_seq}, avail=${data.available_balance} pt, deltas=[${deltaText}]`;
  await refreshWallet();
}

async function cmdRefund40PostExp() {
  return sendCommand(
    '/v1/returns',
    {
      wallet_id: WALLET_ID,
      tx_id: 'tx-return-0803',
      mode: 'PARTIAL_RETURN',
      ref_tx_id: 'tx-seed-3',
      points: 40
    },
    'idem-return-0803-01',
    EPOCH_2026_08_03
  );
}

async function cmdEarn73() {
  const seq = (walletView?.wallet?.wallet_seq || 3) + 1;
  return sendCommand(
    '/v1/earns',
    {
      wallet_id: WALLET_ID,
      tx_id: `tx-earn-${seq}`,
      lot_id: `LOT-C${seq}`,
      points: 73,
      expires_epoch: EPOCH_2026_11_30,
      campaign_id: 'camp_pos_bonus'
    },
    `idem-earn-${seq}`
  );
}

async function cmdEarnLimited100() {
  const seq = (walletView?.wallet?.wallet_seq || 3) + 1;
  return sendCommand(
    '/v1/earns',
    {
      wallet_id: WALLET_ID,
      tx_id: `tx-lim-earn-${seq}`,
      lot_id: `LOT-LIM-${seq}`,
      points: 100,
      expires_epoch: EPOCH_2026_07_31,
      campaign_id: 'camp_stamp_limited'
    },
    `idem-lim-earn-${seq}`
  );
}

// =============================================================================
// Interactive UI Event Wiring (QR Modes, Brightness Modal, Tabs, Filters, Sim)
// =============================================================================
document.getElementById('mode-btn-both')?.addEventListener('click', () => updateCodeDisplayMode('BOTH'));
document.getElementById('mode-btn-qr')?.addEventListener('click', () => updateCodeDisplayMode('QR'));
document.getElementById('mode-btn-bar')?.addEventListener('click', () => updateCodeDisplayMode('BAR'));

const zoomModal = document.getElementById('qr-zoom-modal');
document.getElementById('btn-open-qr-zoom')?.addEventListener('click', () => {
  if (zoomModal) zoomModal.setAttribute('aria-hidden', 'false');
});
document.getElementById('btn-close-qr-zoom')?.addEventListener('click', () => {
  if (zoomModal) zoomModal.setAttribute('aria-hidden', 'true');
});
zoomModal?.addEventListener('click', (e) => {
  if (e.target === zoomModal) zoomModal.setAttribute('aria-hidden', 'true');
});
document.addEventListener('keydown', (e) => {
  if (e.key === 'Escape' && zoomModal?.getAttribute('aria-hidden') === 'false') {
    zoomModal.setAttribute('aria-hidden', 'true');
  }
});

// History Filter Pills
for (const btn of document.querySelectorAll('.filter-pill[data-tx-filter]')) {
  btn.addEventListener('click', () => {
    activeTxFilter = btn.getAttribute('data-tx-filter') || 'ALL';
    for (const b of document.querySelectorAll('.filter-pill[data-tx-filter]')) {
      b.setAttribute('aria-pressed', String(b === btn));
    }
    renderPwa();
  });
}

// Smartphone 5-Tab Bottom Bar
function switchPhoneTab(tabKey) {
  for (const btn of document.querySelectorAll('.phone-tab-btn[data-app-tab]')) {
    btn.setAttribute('aria-selected', String(btn.getAttribute('data-app-tab') === tabKey));
  }
  const sections = {
    card: document.getElementById('sec-card-cassette'),
    rank: document.getElementById('sec-rank-card'),
    coupon: document.getElementById('sec-coupon-list'),
    lots: document.getElementById('sec-lot-buckets'),
    history: document.getElementById('sec-tx-history')
  };
  const targetMap = {
    HOME: ['card', 'rank'],
    ALL: ['card', 'rank'],
    COUPON: ['coupon'],
    LOTS: ['lots'],
    HISTORY: ['history'],
    RANK: ['rank']
  };
  const visibleKeys = new Set(targetMap[tabKey] || ['card', 'rank']);
  for (const [k, el] of Object.entries(sections)) {
    if (el) el.style.display = visibleKeys.has(k) ? '' : 'none';
  }
  const rankDetails = document.getElementById('pwa-rank-details');
  if (rankDetails) {
    rankDetails.style.display = tabKey === 'RANK' ? '' : 'none';
    rankDetails.open = tabKey === 'RANK';
  }
}

for (const btn of document.querySelectorAll('.phone-tab-btn[data-app-tab]')) {
  btn.addEventListener('click', () => {
    switchPhoneTab(btn.getAttribute('data-app-tab') || 'HOME');
  });
}

document.getElementById('link-jump-lots')?.addEventListener('click', () => {
  switchPhoneTab('LOTS');
  document.getElementById('sec-lot-buckets')?.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
});

document.getElementById('btn-coupon-earn73')?.addEventListener('click', cmdEarn73);
document.getElementById('btn-coupon-limited100')?.addEventListener('click', cmdEarnLimited100);

document.getElementById('btn-sim-next').addEventListener('click', async () => {
  const guide = document.getElementById('sim-step-guide');
  if (scenarioStep === 3) {
    await cmdRefund50();
    scenarioStep = 4;
    guide.textContent =
      'ステップ4/6 完了（7/25 LIFO部分返還 +50pt → LOT-B +30pt, LOT-A +20pt、残高100pt）。次は 8/01 期限失効です。';
  } else if (scenarioStep === 4) {
    await cmdExpireAug1();
    scenarioStep = 5;
    guide.textContent =
      'ステップ5/6 完了（8/01 00:00 LOT-A −20pt 期限失効、残高80pt）。次は 8/03 期限経過後返還です。';
  } else if (scenarioStep === 5) {
    await cmdRefund40PostExp();
    scenarioStep = 6;
    guide.textContent =
      '全6ステップ完了（8/03 LOT-A +40pt RETURN_RESTORE ＆ −40pt IMMEDIATE_EXPIRE、利用可能残高80pt不変）。';
  } else {
    await fetch('/v1/demo/reset', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Tenant-Id': activeTenantId },
      body: JSON.stringify({ wallet_id: WALLET_ID })
    });
    scenarioStep = 3;
    guide.textContent = '初期状態（7/20 利用後 50pt）にリセットしました。';
    await refreshWallet();
  }
});

document.getElementById('btn-sim-clawback').addEventListener('click', async () => {
  const seq = (walletView?.wallet?.wallet_seq || 3) + 1;
  await sendCommand(
    '/v1/returns',
    {
      wallet_id: WALLET_ID,
      tx_id: `tx-clawback-${seq}`,
      mode: 'CLAWBACK',
      ref_tx_id: 'tx-seed-1',
      target_lot_id: 'LOT-A',
      points: 120
    },
    `idem-clawback-${seq}`
  );
});

document.getElementById('btn-sim-reset').addEventListener('click', async () => {
  await fetch('/v1/demo/reset', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'X-Tenant-Id': activeTenantId },
    body: JSON.stringify({ wallet_id: WALLET_ID })
  });
  scenarioStep = 3;
  document.getElementById('sim-api-text').textContent = '初期状態 (wallet_seq=#3, 残高50pt) にリセットしました。';
  await refreshWallet();
});

document.getElementById('btn-cmd-earn').addEventListener('click', cmdEarn73);

document.getElementById('btn-cmd-redeem').addEventListener('click', async () => {
  const seq = (walletView?.wallet?.wallet_seq || 3) + 1;
  await sendCommand(
    '/v1/redemptions',
    {
      wallet_id: WALLET_ID,
      tx_id: `tx-redeem-${seq}`,
      points: 40
    },
    `idem-redeem-${seq}`
  );
});

document.getElementById('btn-cmd-refund50').addEventListener('click', cmdRefund50);
document.getElementById('btn-cmd-aug1').addEventListener('click', cmdExpireAug1);
document.getElementById('btn-cmd-refund40').addEventListener('click', cmdRefund40PostExp);

document.getElementById('btn-cmd-idempotent').addEventListener('click', async () => {
  if (!lastCommandSpec) {
    await sendCommand(
      '/v1/redemptions',
      { wallet_id: WALLET_ID, tx_id: 'tx-seed-3', points: 150 },
      `seed-${WALLET_ID}-3`
    );
    return;
  }
  await sendCommand(
    lastCommandSpec.path,
    lastCommandSpec.body,
    lastCommandSpec.idempotencyKey,
    lastCommandSpec.debugTxTime
  );
});

document.getElementById('btn-refresh-qr').addEventListener('click', issueNewQrToken);
document.getElementById('sel-tier').addEventListener('change', renderPwa);
document.getElementById('sel-tenant').addEventListener('change', async (e) => {
  activeTenantId = e.target.value;
  localStorage.setItem(STORAGE_TENANT_KEY, activeTenantId);
  await refreshWallet();
  await issueNewQrToken();
});

setInterval(() => {
  qrCountdown = Math.max(0, qrCountdown - 1);
  const el = document.getElementById('qr-countdown');
  if (el) el.textContent = String(qrCountdown);
  if (qrCountdown === 0) issueNewQrToken();
}, 1000);

await loadTenants();
await refreshWallet();
await issueNewQrToken();
