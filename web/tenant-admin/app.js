const STORAGE_TENANT_KEY = 'loyalty_active_tenant_id';

let tenants = [];
let activeTenantId = localStorage.getItem(STORAGE_TENANT_KEY) || 'tenant-retail-a';
let currentWalletView = null;
let currentReviews = [];

function formatEpoch(epoch) {
  const num = Number(epoch);
  if (num > 1000000000) {
    return new Date(num * 1000).toISOString().slice(0, 10);
  }
  return `t=${num}`;
}

async function initTenants() {
  const resp = await fetch('/control-plane/v1/tenants');
  const data = await resp.json();
  tenants = data.tenants || [];
  const sel = document.getElementById('sel-tenant');
  sel.innerHTML = '';
  for (const t of tenants) {
    const opt = document.createElement('option');
    opt.value = t.tenant_id;
    opt.textContent = `${t.tenant_name} (${t.tenant_id} · ${t.isolation_mode})`;
    if (t.tenant_id === activeTenantId) opt.selected = true;
    sel.appendChild(opt);
  }
}

async function loadPii() {
  const role = document.getElementById('sel-actor-role').value;
  const ticketId = document.getElementById('inp-audit-ticket').value.trim() || 'TCK-2026-901';
  const memberPseudoId = currentWalletView?.wallet?.member_pseudo_id || 'mem_8f3a92c1';

  const resp = await fetch(`/v1/members/${encodeURIComponent(memberPseudoId)}/pii-decrypt`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Tenant-Id': activeTenantId,
      'X-Actor-Role': role
    },
    body: JSON.stringify({
      ticket_id: ticketId,
      reason: 'Tenant Admin Portal Member Verification'
    })
  });
  const data = await resp.json();
  const panel = document.getElementById('pii-display-panel');

  if (data.actor_role === 'PRIV_AUDIT') {
    panel.innerHTML = `
      <div><strong>[特権監査復号モード: ${data.protection_mode}]</strong></div>
      <div class="mono" style="margin-top:4px">
        会員仮名ID: <code>${data.member_pseudo_id}</code> ／
        氏名: <strong>${data.pii.display_name}</strong> ／
        メール: <strong>${data.pii.email}</strong> ／
        電話: <strong>${data.pii.phone}</strong> ／
        住所: ${data.pii.address}
      </div>
      <div class="mono" style="margin-top:4px;font-size:12px;color:#154e47">
        Key Vault: <code>${data.key_vault_uri}</code> (${data.key_id}) ·
        Confidential Ledger Receipt: <code>${data.confidential_ledger_audit?.transaction_id}</code>
        (Ticket: ${data.confidential_ledger_audit?.ticket_id})
      </div>
    `;
  } else {
    panel.innerHTML = `
      <div><strong>[CS通常保護モード: ${data.protection_mode}]</strong></div>
      <div class="mono" style="margin-top:4px">
        会員仮名ID: <code>${data.member_pseudo_id}</code> ／
        氏名: <strong>${data.pii.display_name}</strong> ／
        メール: <strong>${data.pii.email}</strong> ／
        電話: <strong>${data.pii.phone}</strong> ／
        住所: ${data.pii.address}
      </div>
      <div style="margin-top:4px;font-size:12px;color:#48665c">
        ※ 台帳テーブルは <code>member_pseudo_id</code> のみ保持。CSロールには PostgreSQL Anonymizer 動的マスキングが適用されています。
      </div>
    `;
  }
}

async function loadWalletAndReviews() {
  const walletId = document.getElementById('inp-wallet-id').value.trim() || 'w-demo-01';
  const [wResp, rResp] = await Promise.all([
    fetch(`/v1/wallets/${encodeURIComponent(walletId)}`, {
      headers: { 'X-Tenant-Id': activeTenantId }
    }),
    fetch('/v1/reviews', {
      headers: { 'X-Tenant-Id': activeTenantId }
    })
  ]);

  const stampHdr = wResp.headers.get('x-routed-stamp-endpoint');
  const rlsHdr = wResp.headers.get('x-rls-context-tenant');
  const isoMode = wResp.headers.get('x-isolation-mode') || 'DeploymentStamp';

  document.getElementById('hdr-isolation-badge').textContent =
    `${isoMode} ${isoMode === 'DeploymentStamp' ? '[Default]' : '[Selectable]'}`;
  document.getElementById('hdr-routing-info').textContent = rlsHdr
    ? `X-RLS-Context-Tenant: ${rlsHdr} (SET LOCAL app.tenant_id)`
    : `X-Routed-Stamp-Endpoint: ${stampHdr || '-'}`;

  const pill = document.getElementById('ta-isolation-pill');
  pill.textContent = isoMode === 'DeploymentStamp'
    ? `専用Stamp接続 (${activeTenantId})`
    : `共有RLS接続 (app.tenant_id=${activeTenantId})`;
  pill.className = `badge ${isoMode === 'DeploymentStamp' ? 'stamp' : 'rls'}`;

  currentWalletView = await wResp.json();
  const revData = await rResp.json();
  currentReviews = revData.cases || [];

  renderWalletTables();
  renderReviews();
  renderInvariants();
  await loadPii();
}

function renderWalletTables() {
  if (!currentWalletView) return;
  const lotTbody = document.getElementById('ta-lot-tbody');
  lotTbody.innerHTML = '';

  const lots = currentWalletView.fefo_lots || currentWalletView.lots || [];
  for (const l of lots) {
    const tr = document.createElement('tr');
    tr.innerHTML = `
      <td><code>${l.lot_id}</code></td>
      <td><code>${l.source_tx_id || '-'}</code> ${l.campaign_id ? `<span class="badge">${l.campaign_id}</span>` : ''}</td>
      <td class="mono">${formatEpoch(l.earned_at)} (${l.earned_at})</td>
      <td class="mono">${formatEpoch(l.expires_at)} (${l.expires_at}) ${l.is_expired ? '<span class="badge warn">期限切</span>' : ''}</td>
      <td class="mono">${l.initial_points} pt</td>
      <td class="mono"><strong>${l.remaining_points} pt</strong></td>
      <td class="mono">${l.expired_points} pt</td>
      <td class="mono">${l.clawed_back_points || 0} pt</td>
    `;
    lotTbody.appendChild(tr);
  }

  const txTbody = document.getElementById('ta-tx-tbody');
  txTbody.innerHTML = '';
  for (const tx of currentWalletView.recent_transactions || []) {
    const tr = document.createElement('tr');
    const deltaStr = (tx.deltas || [])
      .map((d) => `<code>${d.lot_id}</code>: ${d.delta >= 0 ? '+' : ''}${d.delta} pt (${d.reason})`)
      .join(' ／ ');
    tr.innerHTML = `
      <td class="mono"><strong>#${tx.wallet_seq}</strong></td>
      <td><code>${tx.tx_id}</code></td>
      <td><span class="badge">${tx.tx_kind}</span></td>
      <td class="mono">${tx.net_points >= 0 ? '+' : ''}${tx.net_points} pt</td>
      <td class="mono">${formatEpoch(tx.tx_epoch)}</td>
      <td>${deltaStr || '-'}</td>
    `;
    txTbody.appendChild(tr);
  }
}

function renderReviews() {
  const openCases = currentReviews.filter((c) => c.status === 'OPEN');
  const badge = document.getElementById('review-count-badge');
  const box = document.getElementById('review-cases-container');
  const btn = document.getElementById('btn-resolve-review');

  if (openCases.length > 0) {
    const c = openCases[0];
    badge.textContent = `${openCases.length} 件 (OPEN)`;
    badge.className = 'badge warn';
    btn.disabled = false;
    btn.dataset.caseId = c.case_id;
    box.innerHTML = `
      <div><strong>案件ID: <code>${c.case_id}</code></strong> （ウォレット: <code>${c.wallet_id}</code> ／ 対象ロット: <code>${c.target_lot_id}</code>）</div>
      <div style="margin-top:4px">
        Clawback目標: <strong>${c.target_clawback_points} pt</strong> ＝
        未使用取消 ${c.cancel_unused_points} pt ＋
        既失効相殺 ${c.offset_expired_points} pt ＋
        <strong style="color:#8c2318">未回収要審査額 ${c.shortfall_points} pt</strong>
      </div>
      <div style="margin-top:4px;color:#174a42"><strong>AIリスク要約:</strong> ${c.ai_risk_summary}</div>
    `;
  } else {
    badge.textContent = '0 件 (OPEN)';
    badge.className = 'badge';
    btn.disabled = true;
    btn.dataset.caseId = '';
    const latestResolved = currentReviews[currentReviews.length - 1];
    if (latestResolved) {
      box.innerHTML = `
        <div>直近決裁済案件: <code>${latestResolved.case_id}</code> — ステータス: <span class="badge">${latestResolved.status}</span> (承認者: <code>${latestResolved.resolved_by}</code>)</div>
        <div style="margin-top:4px;color:#48665c">メモ: ${latestResolved.resolution_note || '-'}</div>
      `;
    } else {
      box.textContent = '現在、未回収ClawbackによるOPEN状態の review_case はありません。';
    }
  }
}

function renderInvariants() {
  const inv = currentWalletView?.invariants;
  const w = currentWalletView?.wallet;
  if (!inv || !w) return;
  document.getElementById('inv-1').textContent =
    `✔ ① ロット保存則: ∑lot = ${w.available_balance} pt (${inv.lot_conservation_and_nonneg ? '成立' : '違反'})`;
  document.getElementById('inv-2').textContent =
    `✔ ② FEFO/未失効全順序: ${inv.fefo_deterministic_and_unexpired ? '成立' : '違反'}`;
  document.getElementById('inv-3').textContent =
    `✔ ③ 返還上限＆期限後中立: ${inv.partial_refund_bounded_and_post_exp_neutral ? '成立' : '違反'}`;
  document.getElementById('inv-4').textContent =
    `✔ ④ Clawback会計恒等式: ${inv.clawback_accounting_identity ? '成立' : '違反'} (要審査負債: ${w.review_debt_total} pt)`;
  document.getElementById('inv-5').textContent =
    `✔ ⑤ 冪等キー再送保護: ${inv.idempotency ? '有効' : '違反'}`;
}

document.getElementById('sel-tenant').addEventListener('change', (e) => {
  activeTenantId = e.target.value;
  localStorage.setItem(STORAGE_TENANT_KEY, activeTenantId);
  loadWalletAndReviews();
});

document.getElementById('sel-actor-role').addEventListener('change', loadPii);
document.getElementById('btn-refresh-pii').addEventListener('click', loadPii);
document.getElementById('btn-load-wallet').addEventListener('click', loadWalletAndReviews);

document.getElementById('btn-ai-cs-draft').addEventListener('click', async () => {
  const walletId = document.getElementById('inp-wallet-id').value.trim() || 'w-demo-01';
  const inquiryText = document.getElementById('sel-ai-inquiry').value;
  const resp = await fetch('/v1/ai/cs-draft', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Tenant-Id': activeTenantId
    },
    body: JSON.stringify({
      wallet_id: walletId,
      inquiry_text: inquiryText
    })
  });
  const data = await resp.json();
  document.getElementById('ai-cs-draft-box').innerHTML =
    `<strong>${data.draft_response.replace(/\n/g, '<br>')}</strong>`;
  document.getElementById('ai-cs-citations').innerHTML = [
    `<div class="mono">DiskANN Query: <code>${data.diskann_query}</code></div>`,
    `<ul style="margin:4px 0 0;padding-left:18px">${(data.citations || [])
      .map((c) => `<li><code>${c.chunk_id}</code> ${c.doc_title} ${c.section_ref} (score=${c.similarity_score})</li>`)
      .join('')}</ul>`
  ].join('');
});

document.getElementById('btn-trigger-demo-clawback').addEventListener('click', async () => {
  const walletId = document.getElementById('inp-wallet-id').value.trim() || 'w-demo-01';
  await fetch('/v1/returns', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Tenant-Id': activeTenantId,
      'Idempotency-Key': `idem-ta-clawback-${Date.now()}`
    },
    body: JSON.stringify({
      wallet_id: walletId,
      tx_id: `tx-clawback-${Date.now()}`,
      mode: 'CLAWBACK',
      ref_tx_id: 'tx-seed-2',
      target_lot_id: 'LOT-B',
      points: 80
    })
  });
  await loadWalletAndReviews();
});

document.getElementById('btn-resolve-review').addEventListener('click', async (e) => {
  const caseId = e.currentTarget.dataset.caseId;
  if (!caseId) return;
  const resolution = document.getElementById('sel-review-resolution').value;
  const note = document.getElementById('inp-review-note').value.trim();

  await fetch(`/v1/reviews/${encodeURIComponent(caseId)}/resolve`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Tenant-Id': activeTenantId
    },
    body: JSON.stringify({
      resolution,
      resolved_by: 'mgr_approver_02',
      note
    })
  });
  await loadWalletAndReviews();
});

document.getElementById('btn-manual-adjust').addEventListener('click', async () => {
  const walletId = document.getElementById('inp-wallet-id').value.trim() || 'w-demo-01';
  const actorId = document.getElementById('inp-actor-id').value.trim();
  const approverId = document.getElementById('inp-approver-id').value.trim();
  const seq = (currentWalletView?.wallet?.wallet_seq || 0) + 1;

  const resp = await fetch('/v1/adjustments', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Tenant-Id': activeTenantId,
      'Idempotency-Key': `idem-adj-${Date.now()}`,
      'X-Actor-Id': actorId,
      'X-Approver-Id': approverId
    },
    body: JSON.stringify({
      wallet_id: walletId,
      tx_id: `tx-adj-${seq}`,
      lot_id: `LOT-ADJ-${seq}`,
      delta_points: 30,
      expires_epoch: 1793404800,
      reason: 'CS goodwill adjustment approved via dual control'
    })
  });
  const data = await resp.json();
  const outEl = document.getElementById('adjust-audit-result');
  if (resp.ok) {
    outEl.textContent = `✔ 調整完了: +30 pt (wallet_seq=#${data.wallet_seq}, Confidential Ledger: ${data.confidential_ledger_receipt?.transaction_id})`;
    await loadWalletAndReviews();
  } else {
    outEl.textContent = `✖ 拒否 (${resp.status}): ${data.error_code} — ${data.message}`;
  }
});

document.getElementById('btn-run-campaign-sim').addEventListener('click', async () => {
  const prompt = document.getElementById('inp-campaign-prompt').value.trim();
  const budget = Number(document.getElementById('inp-campaign-budget').value || 5000000);
  const resp = await fetch('/v1/ai/campaign-sim', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Tenant-Id': activeTenantId
    },
    body: JSON.stringify({
      natural_language_prompt: prompt,
      total_budget_points: budget
    })
  });
  const data = await resp.json();
  document.getElementById('campaign-dsl-box').textContent = JSON.stringify(data.generated_dsl, null, 2);
  const sim = data.fabric_onelake_simulation;
  const shards = data.shard_allocation;
  document.getElementById('campaign-sim-summary').innerHTML = `
    <div><strong>${sim.summary}</strong></div>
    <div class="mono" style="margin-top:6px;font-size:12px">
      シャード総数: <code>${shards.shard_count}</code> ／
      1シャードあたり予算: <code>${shards.per_shard_budget_points.toLocaleString()} pt</code> ／
      HorizonDB Writer負荷: <code>${sim.horizondb_writer_load_pct}%</code>
    </div>
  `;
});

await initTenants();
await loadWalletAndReviews();
