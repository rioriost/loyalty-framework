// =============================================================================
// Module: infra/bicep/modules/shared-rls.bicep
// Architecture: Shared Cluster + FORCE ROW LEVEL SECURITY (Selectable Mode)
// Description:
//   Onboards a tenant onto the shared HorizonDB pool (hdb-shared-pool-01):
//   - Dedicated per-tenant Key Vault CMK key (AEAD PII encryption + Crypto-shredding)
//   - Tenant-scoped User-Assigned Managed Identity with least-privilege RBAC on tenant CMK
//   - RLS tenant registration metadata (FORCE ROW LEVEL SECURITY, Fail-closed
//     current_setting('app.tenant_id', true), TenantTx wrapper binding)
//   - Shared Container Apps pool routing & OneLake Security RLS/CLS binding
// =============================================================================

targetScope = 'resourceGroup'

@description('Unique tenant identifier (lowercase alphanumeric and hyphens).')
param tenantId string

@description('Human-readable tenant / enterprise name.')
param tenantName string

@description('Tenant industry vertical.')
@allowed([
  'Retail'
  'Card'
  'Telecom'
  'Dining'
  'Entertainment'
])
param industry string

@description('Azure region for tenant identity and metadata resources.')
param location string = resourceGroup().location

@description('Shared pool stamp identifier.')
param sharedPoolStampId string = 'hdb-shared-pool-01'

@description('Existing shared HorizonDB Writer server name.')
param sharedHorizonWriterName string = 'hdb-shared-pool-01-writer'

@description('Existing shared Key Vault name hosting per-tenant CMK keys.')
param sharedKeyVaultName string = 'kv-loyalty-shared-pool'

@description('Existing shared App Configuration store name for RLS tenant registration.')
param sharedAppConfigName string = 'appcs-loyalty-shared-pool'

@description('Existing shared Container Apps Environment name.')
param sharedContainerAppsEnvName string = 'cae-loyalty-shared-pool'

@description('Enable Microsoft Fabric OneLake Mirroring with OneLake Security RLS/CLS.')
param enableFabricMirroring bool = true

@description('Shared OneLake Workspace GUID with OneLake Security RLS/CLS enabled.')
param onelakeWorkspaceId string = ''

// -----------------------------------------------------------------------------
// Derived Identifiers & Shared Pool Endpoints
// -----------------------------------------------------------------------------
var resolvedOnelakeWorkspaceId = empty(onelakeWorkspaceId)
  ? guid(resourceGroup().id, sharedPoolStampId, 'shared-onelake-workspace')
  : onelakeWorkspaceId

var writerFqdn = '${sharedHorizonWriterName}.postgres.database.azure.com'
var readerFqdn = '${sharedHorizonWriterName}-ro.postgres.database.azure.com'

var commonTags = {
  workload: 'loyalty-framework'
  isolationMode: 'SharedRls'
  stampId: sharedPoolStampId
  tenantId: tenantId
  tenantName: tenantName
  industry: industry
  rlsEnforcement: 'FORCE_ROW_LEVEL_SECURITY_FAIL_CLOSED'
}

// -----------------------------------------------------------------------------
// 1. Existing Shared Pool Infrastructure References
// -----------------------------------------------------------------------------
resource sharedKeyVault 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: sharedKeyVaultName
}

resource sharedAppConfig 'Microsoft.AppConfiguration/configurationStores@2023-03-01' existing = {
  name: sharedAppConfigName
}

resource sharedContainerAppsEnv 'Microsoft.App/managedEnvironments@2024-03-01' existing = {
  name: sharedContainerAppsEnvName
}

// -----------------------------------------------------------------------------
// 2. Tenant-Scoped User-Assigned Managed Identity
// -----------------------------------------------------------------------------
resource tenantIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-loyalty-rls-${tenantId}'
  location: location
  tags: commonTags
}

// -----------------------------------------------------------------------------
// 3. Dedicated Per-Tenant Key Vault CMK Key (AEAD PII + Crypto-Shredding)
//    Even in SharedRls mode, each tenant has its own cryptographic key boundary
//    so tenant withdrawal or member crypto-shredding never impacts other tenants.
// -----------------------------------------------------------------------------
resource tenantPiiCmk 'Microsoft.KeyVault/vaults/keys@2023-07-01' = {
  parent: sharedKeyVault
  name: 'tenant-${tenantId}-pii-aead-cmk'
  tags: commonTags
  properties: {
    kty: 'RSA-HSM'
    keySize: 3072
    keyOps: [
      'encrypt'
      'decrypt'
      'wrapKey'
      'unwrapKey'
    ]
    attributes: {
      enabled: true
    }
  }
}

// Scope Key Vault Crypto User role strictly to this tenant's CMK key (Least Privilege)
var keyVaultCryptoUserRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'e147488a-f6f5-4113-8e2d-b22465e65bf6'
)

resource tenantKeyCryptoRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(tenantPiiCmk.id, tenantIdentity.id, keyVaultCryptoUserRoleId)
  scope: tenantPiiCmk
  properties: {
    principalId: tenantIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: keyVaultCryptoUserRoleId
  }
}

// -----------------------------------------------------------------------------
// 4. RLS Tenant Registration Metadata & Shared Container Apps Pool Configuration
// -----------------------------------------------------------------------------
var rlsRegistrationPayload = {
  tenant_id: tenantId
  tenant_name: tenantName
  industry: industry
  isolation_mode: 'SharedRls'
  stamp_id: sharedPoolStampId
  writer_endpoint: writerFqdn
  reader_endpoint: readerFqdn
  key_vault_uri: '${sharedKeyVault.properties.vaultUri}keys/${tenantPiiCmk.name}'
  managed_identity_client_id: tenantIdentity.properties.clientId
  container_apps_pool_env_id: sharedContainerAppsEnv.id
  rls_contract: {
    force_row_level_security: true
    bypass_rls_allowed: false
    session_variable: 'app.tenant_id'
    resolver_function: 'loyalty.current_tenant_id()'
    fail_closed_expression: 'NULLIF(current_setting(\'app.tenant_id\', true), \'\')'
    rust_wrapper_type: 'TenantTx'
    worker_discovery_functions: [
      'loyalty.discover_expired_wallets(p_now_epoch BIGINT, p_limit INT)'
      'loyalty.discover_pending_outbox_tenants(p_limit INT)'
    ]
  }
  fabric_onelake_security: {
    mirroring_enabled: enableFabricMirroring
    onelake_workspace_id: resolvedOnelakeWorkspaceId
    pii_vault_excluded: true
    security_policy_name: 'sec.TenantIsolationPolicy'
    tenant_role_name: 'role_tenant_${replace(tenantId, '-', '_')}'
  }
}

resource tenantRlsRegistrationEntry 'Microsoft.AppConfiguration/configurationStores/keyValues@2023-03-01' = {
  parent: sharedAppConfig
  name: 'tenants:${tenantId}$SharedRls'
  properties: {
    contentType: 'application/json'
    value: string(rlsRegistrationPayload)
    tags: commonTags
  }
}

// -----------------------------------------------------------------------------
// Standard Control Plane Contract Outputs (contracts/openapi-cp-v1.yaml)
// -----------------------------------------------------------------------------
output isolationMode string = 'SharedRls'
output stampId string = sharedPoolStampId
output writerFqdn string = writerFqdn
output readerFqdn string = readerFqdn
output keyVaultUri string = '${sharedKeyVault.properties.vaultUri}keys/${tenantPiiCmk.name}'
output managedIdentityClientId string = tenantIdentity.properties.clientId
output onelakeWorkspaceId string = resolvedOnelakeWorkspaceId
output rlsRegistrationMetadata object = rlsRegistrationPayload
