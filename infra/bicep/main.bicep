// =============================================================================
// Entrypoint: infra/bicep/main.bicep
// Multi-Tenant Loyalty System on Azure HorizonDB
// Supports:
//   - DeploymentStamp (Default): Dedicated HorizonDB Cluster, Key Vault, MI, VNet, ACA
//   - SharedRls (Selectable): Shared HorizonDB Pool + FORCE RLS + Per-Tenant Key Vault CMK
// Emits the frozen Wave 0 Control Plane output contract (contracts/openapi-cp-v1.yaml).
// =============================================================================

targetScope = 'resourceGroup'

@description('Multi-tenant isolation architecture. DeploymentStamp is the default; SharedRls is selectable.')
@allowed([
  'DeploymentStamp'
  'SharedRls'
])
param isolationMode string = 'DeploymentStamp'

@description('Unique tenant identifier matching ^[a-z0-9-]+$.')
@minLength(3)
@maxLength(36)
param tenantId string

@description('Human-readable tenant / enterprise name.')
param tenantName string

@description('Tenant industry classification.')
@allowed([
  'Retail'
  'Card'
  'Telecom'
  'Dining'
  'Entertainment'
])
param industry string = 'Retail'

@description('Primary Azure region for deployment.')
param region string = 'japaneast'

@description('Number of HorizonDB Read Replicas (1..15) with local NVMe SSD cache.')
@minValue(1)
@maxValue(15)
param readerReplicas int = 2

@description('HorizonDB Writer vCore count (up to 192 vCores).')
@allowed([
  4
  8
  16
  32
  64
  128
  192
])
param writerVCores int = 16

@description('Enable Microsoft Fabric OneLake Database Mirroring for non-PII ledger tables.')
param enableFabricMirroring bool = true

@description('Optional OneLake Workspace GUID.')
param onelakeWorkspaceId string = ''

@description('Shared pool stamp ID when isolationMode == SharedRls.')
param sharedPoolStampId string = 'hdb-shared-pool-01'

@description('Shared HorizonDB Writer server name when isolationMode == SharedRls.')
param sharedHorizonWriterName string = 'hdb-shared-pool-01-writer'

@description('Shared Key Vault name when isolationMode == SharedRls.')
param sharedKeyVaultName string = 'kv-loyalty-shared-pool'

@description('Shared App Configuration store name when isolationMode == SharedRls.')
param sharedAppConfigName string = 'appcs-loyalty-shared-pool'

@description('Shared Container Apps Environment name when isolationMode == SharedRls.')
param sharedContainerAppsEnvName string = 'cae-loyalty-shared-pool'

// -----------------------------------------------------------------------------
// Conditional Module A (Default): Dedicated Deployment Stamp
// -----------------------------------------------------------------------------
module deploymentStamp 'modules/deployment-stamp.bicep' = if (isolationMode == 'DeploymentStamp') {
  name: 'deploy-stamp-${tenantId}'
  params: {
    tenantId: tenantId
    tenantName: tenantName
    industry: industry
    location: region
    readerReplicas: readerReplicas
    writerVCores: writerVCores
    enableFabricMirroring: enableFabricMirroring
    onelakeWorkspaceId: onelakeWorkspaceId
  }
}

// -----------------------------------------------------------------------------
// Conditional Module B (Selectable): Shared Cluster + FORCE RLS Onboarding
// -----------------------------------------------------------------------------
module sharedRls 'modules/shared-rls.bicep' = if (isolationMode == 'SharedRls') {
  name: 'deploy-shared-rls-${tenantId}'
  params: {
    tenantId: tenantId
    tenantName: tenantName
    industry: industry
    location: region
    sharedPoolStampId: sharedPoolStampId
    sharedHorizonWriterName: sharedHorizonWriterName
    sharedKeyVaultName: sharedKeyVaultName
    sharedAppConfigName: sharedAppConfigName
    sharedContainerAppsEnvName: sharedContainerAppsEnvName
    enableFabricMirroring: enableFabricMirroring
    onelakeWorkspaceId: onelakeWorkspaceId
  }
}

// -----------------------------------------------------------------------------
// Frozen Control Plane Output Contract (contracts/openapi-cp-v1.yaml)
// Required properties:
//   isolationMode, stampId, writerFqdn, readerFqdn,
//   keyVaultUri, managedIdentityClientId, onelakeWorkspaceId
// -----------------------------------------------------------------------------
output isolationMode string = isolationMode

output stampId string = isolationMode == 'DeploymentStamp'
  ? deploymentStamp!.outputs.stampId
  : sharedRls!.outputs.stampId

output writerFqdn string = isolationMode == 'DeploymentStamp'
  ? deploymentStamp!.outputs.writerFqdn
  : sharedRls!.outputs.writerFqdn

output readerFqdn string = isolationMode == 'DeploymentStamp'
  ? deploymentStamp!.outputs.readerFqdn
  : sharedRls!.outputs.readerFqdn

output keyVaultUri string = isolationMode == 'DeploymentStamp'
  ? deploymentStamp!.outputs.keyVaultUri
  : sharedRls!.outputs.keyVaultUri

output managedIdentityClientId string = isolationMode == 'DeploymentStamp'
  ? deploymentStamp!.outputs.managedIdentityClientId
  : sharedRls!.outputs.managedIdentityClientId

output onelakeWorkspaceId string = isolationMode == 'DeploymentStamp'
  ? deploymentStamp!.outputs.onelakeWorkspaceId
  : sharedRls!.outputs.onelakeWorkspaceId
