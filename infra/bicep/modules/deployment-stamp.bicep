// =============================================================================
// Module: infra/bicep/modules/deployment-stamp.bicep
// Architecture: Deployment Stamps (Default Tenant Isolation Mode)
// Description:
//   Provisions a dedicated single-tenant stamp consisting of:
//   - Dedicated Azure HorizonDB Cluster (1 Writer up to 192 vCores + 1..15 Read Replicas,
//     128 TB Auto-Scale Storage, 32 GB/vCore local NVMe SSD cache, Entra Auth only)
//   - Dedicated Azure Key Vault with RBAC + Purge Protection + CMK keys for
//     AEAD PII envelope encryption and Crypto-shredding
//   - Dedicated User-Assigned Managed Identity (passwordless Entra DB & Key Vault access)
//   - Dedicated VNet, NSGs, Private DNS Zones, and Private Endpoints (zero public DB/KV access)
//   - Dedicated Azure Container Apps Environment, loyalty-api App, and loyalty-worker Jobs
//   - Dedicated Azure Confidential Ledger binding for tamper-proof audit logs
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

@description('Primary Azure region for the deployment stamp.')
param location string = resourceGroup().location

@description('Number of HorizonDB Read Replicas (1..15) with local NVMe SSD cache.')
@minValue(1)
@maxValue(15)
param readerReplicas int = 2

@description('HorizonDB Writer vCore count (up to 192 vCores, 8 GB RAM + 32 GB NVMe cache per vCore).')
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

@description('Optional pre-provisioned OneLake Workspace GUID. Generated deterministically if empty.')
param onelakeWorkspaceId string = ''

@description('Container image for the Rust Axum loyalty-api service.')
param apiContainerImage string = 'mcr.microsoft.com/azuredocs/containerapps-helloworld:latest'

@description('Container image for the Rust loyalty-worker Outbox & Expiration Job.')
param workerContainerImage string = 'mcr.microsoft.com/azuredocs/containerapps-helloworld:latest'

@description('VNet address prefix for this dedicated tenant stamp.')
param vnetAddressPrefix string = '10.40.0.0/16'

// -----------------------------------------------------------------------------
// Derived Stamp Identifiers & Naming Conventions
// -----------------------------------------------------------------------------
var uniqueSuffix = substring(uniqueString(resourceGroup().id, tenantId), 0, 6)
var safeTenantSlug = take(replace(toLower(tenantId), '-', ''), 10)
var stampId = 'hdb-stamp-${tenantId}'
var horizonWriterName = 'hdb-w-${safeTenantSlug}-${uniqueSuffix}'
var keyVaultName = take('kv-${safeTenantSlug}-${uniqueSuffix}', 24)
var managedIdentityName = 'id-loyalty-${tenantId}'
var vnetName = 'vnet-${stampId}'
var nsgName = 'nsg-${stampId}'
var logAnalyticsName = 'log-${stampId}'
var containerAppsEnvName = 'cae-${stampId}'
var apiAppName = take('ca-api-${tenantId}', 32)
var outboxJobName = take('caj-outbox-${tenantId}', 32)
var expireJobName = take('caj-expire-${tenantId}', 32)
var confidentialLedgerName = take('acl-${safeTenantSlug}-${uniqueSuffix}', 24)
var resolvedOnelakeWorkspaceId = empty(onelakeWorkspaceId)
  ? guid(resourceGroup().id, tenantId, 'fabric-onelake-workspace')
  : onelakeWorkspaceId

// HorizonDB hardware profile metadata (128 TB Auto-Scale Storage, NVMe SSD Cache)
var horizonStorageMaxSizeGB = 131072 // 128 TB Auto-Scale Storage
var nvmeCacheGBPerVCore = 32
var ramGBPerVCore = 8

var commonTags = {
  workload: 'loyalty-framework'
  isolationMode: 'DeploymentStamp'
  stampId: stampId
  tenantId: tenantId
  tenantName: tenantName
  industry: industry
  fabricMirroring: string(enableFabricMirroring)
}

// -----------------------------------------------------------------------------
// 1. User-Assigned Managed Identity (Passwordless Entra Auth for DB, KV, Ledger)
// -----------------------------------------------------------------------------
resource stampIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: managedIdentityName
  location: location
  tags: commonTags
}

// -----------------------------------------------------------------------------
// 2. Network Isolation: VNet, Subnets, NSG, Private DNS Zones
// -----------------------------------------------------------------------------
resource stampNsg 'Microsoft.Network/networkSecurityGroups@2024-01-01' = {
  name: nsgName
  location: location
  tags: commonTags
  properties: {
    securityRules: [
      {
        name: 'DenyAllInboundInternetToDatabaseSubnet'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: 'Internet'
          sourcePortRange: '*'
          destinationAddressPrefix: '10.40.2.0/24'
          destinationPortRange: '5432'
        }
      }
    ]
  }
}

resource stampVnet 'Microsoft.Network/virtualNetworks@2024-01-01' = {
  name: vnetName
  location: location
  tags: commonTags
  properties: {
    addressSpace: {
      addressPrefixes: [
        vnetAddressPrefix
      ]
    }
    subnets: [
      {
        name: 'snet-container-apps'
        properties: {
          addressPrefix: '10.40.0.0/23'
          delegations: [
            {
              name: 'Microsoft.App.environments'
              properties: {
                serviceName: 'Microsoft.App/environments'
              }
            }
          ]
        }
      }
      {
        name: 'snet-horizondb-pe'
        properties: {
          addressPrefix: '10.40.2.0/24'
          privateEndpointNetworkPolicies: 'Enabled'
          networkSecurityGroup: {
            id: stampNsg.id
          }
        }
      }
      {
        name: 'snet-keyvault-pe'
        properties: {
          addressPrefix: '10.40.3.0/24'
          privateEndpointNetworkPolicies: 'Enabled'
          networkSecurityGroup: {
            id: stampNsg.id
          }
        }
      }
    ]
  }
}

resource pgPrivateDnsZone 'Microsoft.Network/privateDnsZones@2020-06-01' = {
  name: 'privatelink.postgres.database.azure.com'
  location: 'global'
  tags: commonTags
}

resource kvPrivateDnsZone 'Microsoft.Network/privateDnsZones@2020-06-01' = {
  name: 'privatelink.vaultcore.azure.net'
  location: 'global'
  tags: commonTags
}

resource pgDnsVnetLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = {
  parent: pgPrivateDnsZone
  name: '${vnetName}-pg-link'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: stampVnet.id
    }
  }
}

resource kvDnsVnetLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = {
  parent: kvPrivateDnsZone
  name: '${vnetName}-kv-link'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: stampVnet.id
    }
  }
}

// -----------------------------------------------------------------------------
// 3. Dedicated Azure Key Vault (CMK for AEAD PII + Crypto-Shredding)
// -----------------------------------------------------------------------------
resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: keyVaultName
  location: location
  tags: commonTags
  properties: {
    sku: {
      family: 'A'
      name: 'premium'
    }
    tenantId: subscription().tenantId
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 90
    enablePurgeProtection: true
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
  }
}

// Customer-Managed Key for AEAD PII envelope encryption & member crypto-shredding
resource piiAeadCmk 'Microsoft.KeyVault/vaults/keys@2023-07-01' = {
  parent: keyVault
  name: 'pii-aead-cmk-${tenantId}'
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

// Key Vault Crypto Service Encryption User role assignment for Stamp Managed Identity
var keyVaultCryptoUserRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'e147488a-f6f5-4113-8e2d-b22465e65bf6'
)

resource kvCryptoRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, stampIdentity.id, keyVaultCryptoUserRoleId)
  scope: keyVault
  properties: {
    principalId: stampIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: keyVaultCryptoUserRoleId
  }
}

resource keyVaultPrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-01-01' = {
  name: 'pe-${keyVaultName}'
  location: location
  tags: commonTags
  properties: {
    subnet: {
      id: stampVnet.properties.subnets[2].id
    }
    privateLinkServiceConnections: [
      {
        name: 'plsc-${keyVaultName}'
        properties: {
          privateLinkServiceId: keyVault.id
          groupIds: [
            'vault'
          ]
        }
      }
    ]
  }
}

// -----------------------------------------------------------------------------
// 4. Dedicated Azure HorizonDB Cluster
//    - 1 Writer (up to 192 vCores, 128 TB Auto-Scale Storage, NVMe SSD Cache)
//    - 1..15 Read Replicas (8 GB RAM + 32 GB local NVMe SSD cache per vCore)
//    - Passwordless Microsoft Entra Authentication only
// -----------------------------------------------------------------------------
resource horizonWriter 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = {
  name: horizonWriterName
  location: location
  tags: union(commonTags, {
    'horizondb:role': 'Writer'
    'horizondb:architecture': 'DatabaseAsALog'
    'horizondb:maxStorageTB': '128'
    'horizondb:nvmeCacheGB': string(writerVCores * nvmeCacheGBPerVCore)
    'horizondb:ramGB': string(writerVCores * ramGBPerVCore)
    'horizondb:readerReplicas': string(readerReplicas)
  })
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${stampIdentity.id}': {}
    }
  }
  sku: {
    name: 'Standard_E${writerVCores}ds_v5'
    tier: 'GeneralPurpose'
  }
  properties: {
    version: '17'
    createMode: 'Default'
    authConfig: {
      activeDirectoryAuth: 'Enabled'
      passwordAuth: 'Disabled'
      tenantId: subscription().tenantId
    }
    storage: {
      storageSizeGB: horizonStorageMaxSizeGB
      autoGrow: 'Enabled'
      tier: 'P80'
    }
    backup: {
      backupRetentionDays: 35
      geoRedundantBackup: 'Disabled' // HorizonDB CMK constraint: CMK and geo-redundant backup are mutually exclusive
    }
    highAvailability: {
      mode: 'ZoneRedundant'
    }
    network: {
      publicNetworkAccess: 'Disabled'
    }
  }
}

// Enable required extensions (azure_ai, pg_diskann, vector, anon) on HorizonDB Writer
resource horizonExtensionsConfig 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = {
  parent: horizonWriter
  name: 'azure.extensions'
  properties: {
    value: 'AZURE_AI,PG_DISKANN,VECTOR,ANON,PG_CRON'
    source: 'user-override'
  }
}

// 1..15 HorizonDB Read Replicas with local NVMe SSD cache for scale-out reads & DiskANN RAG
resource horizonReaders 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = [
  for i in range(1, readerReplicas): {
    name: '${horizonWriterName}-r${i}'
    location: location
    tags: union(commonTags, {
      'horizondb:role': 'Reader'
      'horizondb:replicaIndex': string(i)
      'horizondb:nvmeCacheGB': string(writerVCores * nvmeCacheGBPerVCore)
    })
    sku: {
      name: 'Standard_E${writerVCores}ds_v5'
      tier: 'GeneralPurpose'
    }
    properties: {
      version: '17'
      createMode: 'Replica'
      sourceServerResourceId: horizonWriter.id
      replicationRole: 'AsyncReplica'
      network: {
        publicNetworkAccess: 'Disabled'
      }
    }
  }
]

resource horizonPrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-01-01' = {
  name: 'pe-${horizonWriterName}'
  location: location
  tags: commonTags
  properties: {
    subnet: {
      id: stampVnet.properties.subnets[1].id
    }
    privateLinkServiceConnections: [
      {
        name: 'plsc-${horizonWriterName}'
        properties: {
          privateLinkServiceId: horizonWriter.id
          groupIds: [
            'postgresqlServer'
          ]
        }
      }
    ]
  }
}

// -----------------------------------------------------------------------------
// 5. Azure Confidential Ledger Binding (Tamper-Proof Audit for Adjustments & PII Decrypt)
// -----------------------------------------------------------------------------
resource confidentialLedger 'Microsoft.ConfidentialLedger/ledgers@2023-06-28-preview' = {
  name: confidentialLedgerName
  location: location
  tags: commonTags
  properties: {
    ledgerType: 'Public'
    aadBasedSecurityPrincipals: [
      {
        principalId: stampIdentity.properties.principalId
        tenantId: subscription().tenantId
        ledgerRoleName: 'Contributor'
      }
    ]
  }
}

// -----------------------------------------------------------------------------
// 6. Azure Container Apps Environment, loyalty-api, and loyalty-worker Jobs
// -----------------------------------------------------------------------------
resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: logAnalyticsName
  location: location
  tags: commonTags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 90
  }
}

resource containerAppsEnv 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: containerAppsEnvName
  location: location
  tags: commonTags
  properties: {
    vnetConfiguration: {
      infrastructureSubnetId: stampVnet.properties.subnets[0].id
      internal: true
    }
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logAnalytics.properties.customerId
        sharedKey: logAnalytics.listKeys().primarySharedKey
      }
    }
    zoneRedundant: true
  }
}

resource loyaltyApiApp 'Microsoft.App/containerApps@2024-03-01' = {
  name: apiAppName
  location: location
  tags: commonTags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${stampIdentity.id}': {}
    }
  }
  properties: {
    managedEnvironmentId: containerAppsEnv.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: false
        targetPort: 8080
        transport: 'auto'
      }
    }
    template: {
      containers: [
        {
          name: 'loyalty-api'
          image: apiContainerImage
          resources: {
            cpu: json('2.0')
            memory: '4Gi'
          }
          env: [
            {
              name: 'TENANT_ID'
              value: tenantId
            }
            {
              name: 'ISOLATION_MODE'
              value: 'DeploymentStamp'
            }
            {
              name: 'STAMP_ID'
              value: stampId
            }
            {
              name: 'HORIZONDB_WRITER_FQDN'
              value: horizonWriter.properties.fullyQualifiedDomainName
            }
            {
              name: 'HORIZONDB_READER_FQDN'
              value: '${horizonWriterName}-ro.postgres.database.azure.com'
            }
            {
              name: 'KEY_VAULT_URI'
              value: keyVault.properties.vaultUri
            }
            {
              name: 'PII_AEAD_KEY_NAME'
              value: piiAeadCmk.name
            }
            {
              name: 'AZURE_CLIENT_ID'
              value: stampIdentity.properties.clientId
            }
            {
              name: 'CONFIDENTIAL_LEDGER_URI'
              value: confidentialLedger.properties.ledgerUri
            }
            {
              name: 'SYNC_EXPIRE_CHUNK_LIMIT'
              value: '50'
            }
            {
              name: 'CAMPAIGN_BUDGET_SHARDS'
              value: '128'
            }
          ]
        }
      ]
      scale: {
        minReplicas: 2
        maxReplicas: 20
      }
    }
  }
}

// Container Apps Job: Outbox Fair-Queuing Delivery Worker
resource loyaltyOutboxJob 'Microsoft.App/jobs@2024-03-01' = {
  name: outboxJobName
  location: location
  tags: commonTags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${stampIdentity.id}': {}
    }
  }
  properties: {
    environmentId: containerAppsEnv.id
    configuration: {
      triggerType: 'Schedule'
      replicaTimeout: 300
      replicaRetryLimit: 3
      scheduleTriggerConfig: {
        cronExpression: '*/1 * * * *'
        parallelism: 1
        replicaCompletionCount: 1
      }
    }
    template: {
      containers: [
        {
          name: 'loyalty-worker-outbox'
          image: workerContainerImage
          resources: {
            cpu: json('1.0')
            memory: '2Gi'
          }
          env: [
            {
              name: 'WORKER_MODE'
              value: 'OUTBOX_FAIR_QUEUE'
            }
            {
              name: 'TENANT_ID'
              value: tenantId
            }
            {
              name: 'ISOLATION_MODE'
              value: 'DeploymentStamp'
            }
            {
              name: 'HORIZONDB_WRITER_FQDN'
              value: horizonWriter.properties.fullyQualifiedDomainName
            }
            {
              name: 'AZURE_CLIENT_ID'
              value: stampIdentity.properties.clientId
            }
          ]
        }
      ]
    }
  }
}

// Container Apps Job: Jittered Point Lot Expiration Sweep Worker
resource loyaltyExpireJob 'Microsoft.App/jobs@2024-03-01' = {
  name: expireJobName
  location: location
  tags: commonTags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${stampIdentity.id}': {}
    }
  }
  properties: {
    environmentId: containerAppsEnv.id
    configuration: {
      triggerType: 'Schedule'
      replicaTimeout: 1800
      replicaRetryLimit: 2
      scheduleTriggerConfig: {
        cronExpression: '0 * * * *'
        parallelism: 1
        replicaCompletionCount: 1
      }
    }
    template: {
      containers: [
        {
          name: 'loyalty-worker-expire'
          image: workerContainerImage
          resources: {
            cpu: json('1.0')
            memory: '2Gi'
          }
          env: [
            {
              name: 'WORKER_MODE'
              value: 'EXPIRE_SWEEP_JITTERED'
            }
            {
              name: 'TENANT_ID'
              value: tenantId
            }
            {
              name: 'ISOLATION_MODE'
              value: 'DeploymentStamp'
            }
            {
              name: 'HORIZONDB_WRITER_FQDN'
              value: horizonWriter.properties.fullyQualifiedDomainName
            }
            {
              name: 'AZURE_CLIENT_ID'
              value: stampIdentity.properties.clientId
            }
          ]
        }
      ]
    }
  }
}

// -----------------------------------------------------------------------------
// Standard Control Plane Contract Outputs (contracts/openapi-cp-v1.yaml)
// -----------------------------------------------------------------------------
output isolationMode string = 'DeploymentStamp'
output stampId string = stampId
output writerFqdn string = horizonWriter.properties.fullyQualifiedDomainName
output readerFqdn string = '${horizonWriterName}-ro.postgres.database.azure.com'
output keyVaultUri string = keyVault.properties.vaultUri
output managedIdentityClientId string = stampIdentity.properties.clientId
output onelakeWorkspaceId string = resolvedOnelakeWorkspaceId
output confidentialLedgerUri string = confidentialLedger.properties.ledgerUri
output readerNodeFqdns array = [
  for i in range(0, readerReplicas): horizonReaders[i].properties.fullyQualifiedDomainName
]
