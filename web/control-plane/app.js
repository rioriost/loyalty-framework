const STORAGE_TENANT_KEY = 'loyalty_active_tenant_id';

let tenants = [];
let activeTenantId = localStorage.getItem(STORAGE_TENANT_KEY) || 'tenant-retail-a';

function getActiveTenant() {
  return tenants.find((t) => t.tenant_id === activeTenantId) || tenants[0] || null;
}

function setActiveTenant(tenantId) {
  activeTenantId = tenantId;
  localStorage.setItem(STORAGE_TENANT_KEY, tenantId);
  render();
}

function buildLocalPreview() {
  const tenantId = document.getElementById('inp-tenant-id').value.trim() || 'tenant-new';
  const mode = document.getElementById('inp-isolation-mode').value || 'DeploymentStamp';
  const region = document.getElementById('inp-region').value || 'japaneast';
  const readers = Number(document.getElementById('inp-readers').value || 2);
  const isStamp = mode === 'DeploymentStamp';

  const bicepPreview = {
    isolationMode: mode,
    stampId: isStamp ? `stamp-${region}-${tenantId}` : `shared-rls-pool-${region}-01`,
    writerFqdn: isStamp
      ? `hdb-${tenantId}-writer.${region}.horizondb.postgres.database.azure.com`
      : `hdb-shared-pool-01-writer.${region}.horizondb.postgres.database.azure.com`,
    readerFqdn: isStamp
      ? `hdb-${tenantId}-reader-${readers}x.${region}.horizondb.postgres.database.azure.com`
      : `hdb-shared-pool-01-reader.${region}.horizondb.postgres.database.azure.com`,
    keyVaultUri: isStamp
      ? `https://kv-stamp-${tenantId}.vault.azure.net/`
      : `https://kv-shared-rls-${region}.vault.azure.net/`,
    managedIdentityClientId: `mi-${tenantId}-uami`,
    onelakeWorkspaceId: isStamp
      ? `ws-onelake-stamp-${tenantId}`
      : `ws-onelake-shared-rls-${region}`
  };

  const rlsPreview = isStamp
    ? [
        `// Bicep Deployment Stamp Module (Default Isolation)`,
        `module stamp 'infra/bicep/modules/deployment-stamp.bicep' = {`,
        `  name: 'stamp-${tenantId}'`,
        `  params: {`,
        `    tenantId: '${tenantId}'`,
        `    isolationMode: 'DeploymentStamp'`,
        `    region: '${region}'`,
        `    readerReplicas: ${readers}`,
        `    enableOneLakeMirroring: true`,
        `  }`,
        `}`
      ].join('\n')
    : [
        `-- Shared Cluster + Fail-Closed FORCE ROW LEVEL SECURITY (Selectable Isolation)`,
        `ALTER TABLE loyalty.wallet ENABLE ROW LEVEL SECURITY;`,
        `ALTER TABLE loyalty.wallet FORCE ROW LEVEL SECURITY;`,
        `CREATE POLICY tenant_isolation_policy ON loyalty.wallet`,
        `  USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), ''))`,
        `  WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), ''));`,
        `-- BFF/Rust TenantTx: SET LOCAL app.tenant_id = '${tenantId}';`
      ].join('\n');

  document.getElementById('bicep-output-preview').textContent = JSON.stringify(bicepPreview, null, 2);
  document.getElementById('rls-policy-preview').textContent = rlsPreview;
}

async function fetchTenants() {
  const resp = await fetch('/control-plane/v1/tenants', {
    headers: { 'X-Tenant-Id': activeTenantId }
  });
  const data = await resp.json();
  tenants = data.tenants || [];
  if (!tenants.some((t) => t.tenant_id === activeTenantId) && tenants.length > 0) {
    activeTenantId = tenants[0].tenant_id;
    localStorage.setItem(STORAGE_TENANT_KEY, activeTenantId);
  }
  render();
}

async function runIsolationVerification(tenantId) {
  const statusEl = document.getElementById('isolation-probe-status');
  const detailEl = document.getElementById('isolation-probe-detail');
  statusEl.textContent = `検証実行中 (${tenantId})...`;
  const resp = await fetch(`/control-plane/v1/tenants/${encodeURIComponent(tenantId)}/verify-isolation`, {
    method: 'POST',
    headers: { 'X-Tenant-Id': tenantId }
  });
  const report = await resp.json();
  const stampHdr = resp.headers.get('x-routed-stamp-endpoint');
  const rlsHdr = resp.headers.get('x-rls-context-tenant');

  statusEl.textContent = report.summary;
  detailEl.hidden = false;
  detailEl.innerHTML = [
    `<strong>検証結果 (${report.isolation_mode}):</strong> ${report.summary}`,
    `<div>BFF Routing Headers: <code>X-Routed-Stamp-Endpoint=${stampHdr || '-'}</code> ／ <code>X-RLS-Context-Tenant=${rlsHdr || '-'}</code></div>`,
    `<ul style="margin:6px 0 0;padding-left:18px">${(report.checks || [])
      .map((c) => `<li><code>${c.check}</code>: ${c.passed ? 'PASS' : 'FAIL'} — ${c.detail}</li>`)
      .join('')}</ul>`
  ].join('');
}

function render() {
  const active = getActiveTenant();
  if (active) {
    const isStamp = active.isolation_mode === 'DeploymentStamp';
    document.getElementById('hdr-active-tenant').textContent =
      `選択テナント: ${active.tenant_name} (${active.tenant_id})`;
    document.getElementById('hdr-isolation-mode').textContent =
      `分離方式: ${active.isolation_mode} ${isStamp ? '[Default]' : '[Selectable]'}`;
    document.getElementById('hdr-routing-header').textContent = isStamp
      ? `X-Routed-Stamp-Endpoint: https://${active.writer_endpoint}`
      : `X-RLS-Context-Tenant: ${active.tenant_id} (SET LOCAL app.tenant_id)`;
  }

  const stampCount = tenants.filter((t) => t.isolation_mode === 'DeploymentStamp').length;
  const rlsCount = tenants.length - stampCount;
  document.getElementById('kpi-total-tenants').textContent = `${tenants.length} 社`;
  document.getElementById('kpi-mode-breakdown').textContent = `${stampCount} Stamp / ${rlsCount} SharedRls`;

  const tbody = document.getElementById('tenant-tbody');
  tbody.innerHTML = '';
  for (const t of tenants) {
    const isStamp = t.isolation_mode === 'DeploymentStamp';
    const isSelected = t.tenant_id === activeTenantId;
    const tr = document.createElement('tr');
    if (isSelected) tr.style.background = '#edf6f0';

    tr.innerHTML = `
      <td>
        <strong>${t.tenant_name}</strong><br>
        <code>${t.tenant_id}</code> · <span class="badge">${t.industry}</span>
      </td>
      <td>
        <span class="badge ${isStamp ? 'stamp' : 'rls'}">
          ${t.isolation_mode} ${isStamp ? '(Default)' : '(Selectable)'}
        </span><br>
        <small class="mono">${t.stamp_id || 'shared-rls-pool'}</small>
      </td>
      <td class="mono" style="font-size:12px">
        <div><strong>W:</strong> ${t.writer_endpoint}</div>
        <div><strong>R:</strong> ${t.reader_endpoint}</div>
      </td>
      <td class="mono" style="font-size:12px">
        <div>${t.key_vault_uri}</div>
        <div style="color:#48665c">MI: ${t.managed_identity_client_id}</div>
      </td>
      <td>
        <span class="badge">${t.onelake_mirror_status}</span><br>
        <small class="mono">WS: ${t.bicep_outputs?.onelakeWorkspaceId || '-'}</small>
      </td>
      <td>
        <div style="display:flex;gap:6px;flex-wrap:wrap">
          <button type="button" class="btn ${isSelected ? '' : 'sec'}" data-select-tenant="${t.tenant_id}">
            ${isSelected ? '選択中' : '切替'}
          </button>
          <button type="button" class="btn sec" data-verify-tenant="${t.tenant_id}">
            分離検証
          </button>
        </div>
      </td>
    `;
    tbody.appendChild(tr);
  }

  tbody.querySelectorAll('[data-select-tenant]').forEach((btn) => {
    btn.addEventListener('click', () => {
      setActiveTenant(btn.getAttribute('data-select-tenant'));
    });
  });

  tbody.querySelectorAll('[data-verify-tenant]').forEach((btn) => {
    btn.addEventListener('click', () => {
      const tid = btn.getAttribute('data-verify-tenant');
      setActiveTenant(tid);
      runIsolationVerification(tid);
    });
  });
}

document.getElementById('btn-verify-active-isolation').addEventListener('click', () => {
  runIsolationVerification(activeTenantId);
});

['inp-tenant-id', 'inp-isolation-mode', 'inp-region', 'inp-readers'].forEach((id) => {
  document.getElementById(id).addEventListener('input', buildLocalPreview);
  document.getElementById(id).addEventListener('change', buildLocalPreview);
});

document.getElementById('provision-form').addEventListener('submit', async (e) => {
  e.preventDefault();
  const payload = {
    tenant_id: document.getElementById('inp-tenant-id').value.trim(),
    tenant_name: document.getElementById('inp-tenant-name').value.trim(),
    industry: document.getElementById('inp-industry').value,
    isolation_mode: document.getElementById('inp-isolation-mode').value,
    region: document.getElementById('inp-region').value,
    reader_replicas: Number(document.getElementById('inp-readers').value || 2)
  };

  const resp = await fetch('/control-plane/v1/tenants', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(payload)
  });

  if (resp.ok) {
    const created = await resp.json();
    activeTenantId = created.tenant_id;
    localStorage.setItem(STORAGE_TENANT_KEY, activeTenantId);
    document.getElementById('bicep-output-preview').textContent = JSON.stringify(created.bicep_outputs, null, 2);
    document.getElementById('rls-policy-preview').textContent = created.rls_policy_preview || '';
    await fetchTenants();
    await runIsolationVerification(created.tenant_id);
  }
});

buildLocalPreview();
fetchTenants();
