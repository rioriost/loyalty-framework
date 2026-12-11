@description('Primary location for all resources')
param location string

@minLength(5)
@description('Unique resource token derived from subscription, environment, and location')
param resourceToken string

@description('Common tags including MCAPS governance tags')
param tags object

@description('Whether to provision the live Azure HorizonDB PostgreSQL 17 cluster')
param deployHorizonDbCluster bool = true

var enforcedTags = union(tags, {
  SecurityControl: 'Ignore'
  CostControl: 'Ignore'
})

var abbrs = {
  managedIdentity: 'id-'
  logAnalytics: 'log-'
  appInsights: 'appi-'
  keyVault: 'kv-'
  containerRegistry: 'cr'
  containerAppsEnv: 'cae-'
  horizonDb: 'hdb-'
}

var horizonClusterName = '${abbrs.horizonDb}${resourceToken}'
var horizonWriterFqdn = '${horizonClusterName}.${location}.horizondb.postgres.database.azure.com'
var horizonReaderFqdn = '${horizonClusterName}-ro.${location}.horizondb.postgres.database.azure.com'

// 1. User-Assigned Managed Identity
resource managedIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: '${abbrs.managedIdentity}${resourceToken}'
  location: location
  tags: enforcedTags
}

// 2. Log Analytics Workspace & Application Insights
resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: '${abbrs.logAnalytics}${resourceToken}'
  location: location
  tags: enforcedTags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: '${abbrs.appInsights}${resourceToken}'
  location: location
  tags: enforcedTags
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logAnalytics.id
  }
}

// 3. Azure Key Vault (RBAC + Soft Delete + Purge Protection)
resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: '${abbrs.keyVault}${resourceToken}'
  location: location
  tags: enforcedTags
  properties: {
    tenantId: subscription().tenantId
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 90
    enablePurgeProtection: true
    sku: {
      family: 'A'
      name: 'standard'
    }
    networkAcls: {
      defaultAction: 'Allow'
      bypass: 'AzureServices'
    }
  }
}

resource keyVaultDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'kv-audit-logs'
  scope: keyVault
  properties: {
    workspaceId: logAnalytics.id
    logs: [
      {
        categoryGroup: 'allLogs'
        enabled: true
      }
    ]
  }
}

// Key Vault Secrets User role assignment for Managed Identity
var keyVaultSecretsUserRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')
resource keyVaultSecretsUserAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, managedIdentity.id, keyVaultSecretsUserRoleId)
  scope: keyVault
  properties: {
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: keyVaultSecretsUserRoleId
  }
}

// Key Vault Crypto Service Encryption User role assignment for Managed Identity (Envelope Encryption DEK unwrap)
var keyVaultCryptoEncryptionUserRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'e147488a-f6f5-4113-8e2d-b22465e65bf6')
resource keyVaultCryptoEncryptionUserAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, managedIdentity.id, keyVaultCryptoEncryptionUserRoleId)
  scope: keyVault
  properties: {
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: keyVaultCryptoEncryptionUserRoleId
  }
}

// 4. Azure Container Registry (Managed Identity AcrPull, Admin Disabled)
resource containerRegistry 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: '${abbrs.containerRegistry}${resourceToken}'
  location: location
  tags: enforcedTags
  sku: {
    name: 'Basic'
  }
  properties: {
    adminUserEnabled: false
  }
}

var acrPullRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')
resource acrPullAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(containerRegistry.id, managedIdentity.id, acrPullRoleId)
  scope: containerRegistry
  properties: {
    principalId: managedIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: acrPullRoleId
  }
}

// 5. Azure HorizonDB PostgreSQL 17 Cluster (Primary Deployment Stamp in japaneast)
resource horizonParamGroup 'Microsoft.HorizonDb/parameterGroups@2026-10-01-preview' = if (deployHorizonDbCluster) {
  name: '${horizonClusterName}-pg17'
  location: location
  tags: enforcedTags
  properties: {
    description: 'Loyalty Framework HorizonDB PostgreSQL 17 Parameter Group'
    postgreSqlVersion: '17'
  }
}

resource horizonCluster 'Microsoft.HorizonDb/clusters@2026-10-01-preview' = if (deployHorizonDbCluster) {
  name: horizonClusterName
  location: location
  tags: enforcedTags
  properties: {
    postgreSqlVersion: '17'
    backup: {
      geoRedundancy: 'Disabled'
      retentionDays: 7
    }
    network: {
      publicAccess: 'Enabled'
    }
  }
}

resource horizonPool 'Microsoft.HorizonDb/clusters/pools@2026-10-01-preview' = if (deployHorizonDbCluster) {
  parent: horizonCluster
  name: 'defaultpool'
  #disable-next-line BCP187
  location: location
  dependsOn: [
    horizonParamGroup
  ]
  #disable-next-line BCP035
  properties: {
    computeModel: {
      type: 'Provisioned'
      computeProcessor: 'Intel'
      computeGeneration: 1
      vCores: 2
    }
    highAvailability: {
      mode: 'Disabled'
    }
    nodeCount: 1
  }
}

resource horizonFirewall 'Microsoft.HorizonDb/clusters/pools/firewallRules@2026-10-01-preview' = if (deployHorizonDbCluster) {
  parent: horizonPool
  name: 'AllowAzureAndContainerApps'
  properties: {
    startIpAddress: '0.0.0.0'
    endIpAddress: '255.255.255.255'
    description: 'Allow Container Apps and verification runner connectivity'
  }
}

// 6. Azure Container Apps Environment
resource containerAppsEnv 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: '${abbrs.containerAppsEnv}${resourceToken}'
  location: location
  tags: enforcedTags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logAnalytics.properties.customerId
        sharedKey: logAnalytics.listKeys().primarySharedKey
      }
    }
  }
}

// 7. Container App: Rust Loyalty API + Lean 4 Oracle (service: api)
resource apiContainerApp 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ca-api-${resourceToken}'
  location: location
  tags: union(enforcedTags, {
    'azd-service-name': 'api'
  })
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${managedIdentity.id}': {}
    }
  }
  dependsOn: [
    acrPullAssignment
  ]
  properties: {
    managedEnvironmentId: containerAppsEnv.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8080
        transport: 'auto'
        allowInsecure: false
      }
      registries: [
        {
          server: containerRegistry.properties.loginServer
          identity: managedIdentity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'api'
          image: 'mcr.microsoft.com/azuredocs/containerapps-helloworld:latest'
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: [
            {
              name: 'PORT'
              value: '8080'
            }
            {
              name: 'AZURE_CLIENT_ID'
              value: managedIdentity.properties.clientId
            }
            {
              name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
              value: appInsights.properties.ConnectionString
            }
            {
              name: 'HORIZONDB_CLUSTER_NAME'
              value: horizonClusterName
            }
            {
              name: 'HORIZONDB_WRITER_ENDPOINT'
              value: horizonWriterFqdn
            }
            {
              name: 'HORIZONDB_READER_ENDPOINT'
              value: horizonReaderFqdn
            }
            {
              name: 'KEY_VAULT_URI'
              value: keyVault.properties.vaultUri
            }
          ]
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 4
      }
    }
  }
}

// 8. Container App: Node.js BFF + 3-Tier Web UI (service: web)
resource webContainerApp 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ca-web-${resourceToken}'
  location: location
  tags: union(enforcedTags, {
    'azd-service-name': 'web'
  })
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${managedIdentity.id}': {}
    }
  }
  dependsOn: [
    acrPullAssignment
  ]
  properties: {
    managedEnvironmentId: containerAppsEnv.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8080
        transport: 'auto'
        allowInsecure: false
      }
      registries: [
        {
          server: containerRegistry.properties.loginServer
          identity: managedIdentity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'web'
          image: 'mcr.microsoft.com/azuredocs/containerapps-helloworld:latest'
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: [
            {
              name: 'PORT'
              value: '8080'
            }
            {
              name: 'AZURE_CLIENT_ID'
              value: managedIdentity.properties.clientId
            }
            {
              name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
              value: appInsights.properties.ConnectionString
            }
            {
              name: 'RUST_API_URL'
              value: 'https://${apiContainerApp.properties.configuration.ingress.fqdn}'
            }
            {
              name: 'HORIZONDB_CLUSTER_NAME'
              value: horizonClusterName
            }
            {
              name: 'HORIZONDB_WRITER_ENDPOINT'
              value: horizonWriterFqdn
            }
            {
              name: 'HORIZONDB_READER_ENDPOINT'
              value: horizonReaderFqdn
            }
            {
              name: 'KEY_VAULT_URI'
              value: keyVault.properties.vaultUri
            }
          ]
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 4
      }
    }
  }
}

output AZURE_CONTAINER_REGISTRY_ENDPOINT string = containerRegistry.properties.loginServer
output AZURE_CONTAINER_REGISTRY_NAME string = containerRegistry.name
output AZURE_CONTAINER_APPS_ENVIRONMENT_ID string = containerAppsEnv.id
output AZURE_KEY_VAULT_NAME string = keyVault.name
output AZURE_KEY_VAULT_URI string = keyVault.properties.vaultUri
output SERVICE_API_NAME string = apiContainerApp.name
output SERVICE_API_URI string = 'https://${apiContainerApp.properties.configuration.ingress.fqdn}'
output SERVICE_WEB_NAME string = webContainerApp.name
output SERVICE_WEB_URI string = 'https://${webContainerApp.properties.configuration.ingress.fqdn}'
output HORIZONDB_CLUSTER_NAME string = horizonClusterName
output HORIZONDB_WRITER_ENDPOINT string = horizonWriterFqdn
output HORIZONDB_READER_ENDPOINT string = horizonReaderFqdn
output MANAGED_IDENTITY_PRINCIPAL_ID string = managedIdentity.properties.principalId
