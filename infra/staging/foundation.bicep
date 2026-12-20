import { stagingNames, workloadNames, receipts, journal } from './layout.bicep'

param tags object
var location = resourceGroup().location
var names = stagingNames(resourceGroup().id)
var acrPull = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')
var tableContributor = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3')
var tableReader = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '76199698-9eea-4c19-bc75-cec21354c6b6')

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-loyalty-staging'
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: ['10.71.0.0/22']
    }
    subnets: [
      {
        name: 'aca'
        properties: {
          addressPrefix: '10.71.0.0/26'
          delegations: [
            {
              name: 'container-apps'
              properties: {
                serviceName: 'Microsoft.App/environments'
              }
            }
          ]
        }
      }
      {
        name: 'private-endpoints'
        properties: {
          addressPrefix: '10.71.0.64/26'
          privateEndpointNetworkPolicies: 'Disabled'
        }
      }
    ]
  }
}

module database './database.bicep' = {
  name: 'loyalty-staging-database'
  params: {
    tags: tags
  }
}

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: names.vault
  location: location
  tags: tags
  properties: {
    tenantId: subscription().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    enablePurgeProtection: true
    softDeleteRetentionInDays: 7
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'None'
    }
  }
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: names.storage
  location: location
  kind: 'StorageV2'
  sku: {
    name: 'Standard_LRS'
  }
  tags: tags
  properties: {
    supportsHttpsTrafficOnly: true
    minimumTlsVersion: 'TLS1_2'
    allowSharedKeyAccess: false
    allowBlobPublicAccess: false
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'None'
    }
  }
}

resource tableService 'Microsoft.Storage/storageAccounts/tableServices@2023-05-01' existing = {
  parent: storage
  name: 'default'
}

resource receiptTable 'Microsoft.Storage/storageAccounts/tableServices/tables@2023-05-01' = {
  parent: tableService
  name: receipts
}

resource journalTable 'Microsoft.Storage/storageAccounts/tableServices/tables@2023-05-01' = {
  parent: tableService
  name: journal
}

resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' = {
  name: names.registry
  location: location
  tags: tags
  sku: {
    name: 'Basic'
  }
  properties: {
    adminUserEnabled: false
    anonymousPullEnabled: false
    roleAssignmentMode: 'LegacyRegistryPermissions'
    policies: {
      azureADAuthenticationAsArmPolicy: {
        status: 'enabled'
      }
    }
  }
}

resource identities 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = [for workload in workloadNames: {
  name: 'id-loyalty-${workload}'
  location: location
  tags: tags
}]

resource registryPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for (workload, i) in workloadNames: {
  name: guid(registry.id, workload, acrPull)
  scope: registry
  properties: {
    principalId: identities[i].properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: acrPull
  }
}]

var receiptRoles = {
  receiver: tableContributor
  verify: tableReader
}

resource receiptAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for (workload, i) in workloadNames: if (contains(receiptRoles, workload)) {
  name: guid(receiptTable.id, identities[i].id, receiptRoles[workload])
  scope: receiptTable
  properties: {
    principalId: identities[i].properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: receiptRoles[workload]
  }
}]

// The module outputs are available only after the pool is active.
module writerEndpoint './private-endpoint.bicep' = {
  name: 'private-writer'
  params: {
    name: 'writer'
    target: database.outputs.clusterId
    groupId: database.outputs.clusterName
    zone: 'privatelink.horizondb.azure.com'
    vnetId: vnet.id
    subnetId: '${vnet.id}/subnets/private-endpoints'
    tags: tags
  }
}

var privateLinks = [
  {
    name: 'vault'
    target: vault.id
    groupId: 'vault'
    zone: 'privatelink.vaultcore.azure.net'
  }
  {
    name: 'table'
    target: storage.id
    groupId: 'table'
    zone: 'privatelink.table.${environment().suffixes.storage}'
  }
]

module privateEndpoints './private-endpoint.bicep' = [for link in privateLinks: {
  name: 'private-${link.name}'
  params: {
    name: link.name
    target: link.target
    groupId: link.groupId
    zone: link.zone
    vnetId: vnet.id
    subnetId: '${vnet.id}/subnets/private-endpoints'
    tags: tags
  }
}]

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-loyalty-staging'
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
    workspaceCapping: {
      dailyQuotaGb: json('1.5')
    }
  }
}

resource aca 'Microsoft.App/managedEnvironments@2025-07-01' = {
  name: names.environment
  location: location
  tags: tags
  properties: {
    publicNetworkAccess: 'Disabled'
    vnetConfiguration: {
      internal: true
      infrastructureSubnetId: '${vnet.id}/subnets/aca'
    }
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ]
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logs.properties.customerId
        sharedKey: logs.listKeys().primarySharedKey
      }
    }
  }
}

output registryLoginServer string = registry.properties.loginServer
