targetScope = 'subscription'

param environmentName 'hdb-release-stg' = 'hdb-release-stg'
param location 'japaneast' = 'japaneast'
param phase 'foundation' | 'bootstrap' | 'apps' = 'foundation'
param budgetEmail string = ''
param budgetStartDate string = ''
param budgetEndDate string = ''
param bootstrapDigest string = ''
param apiDigest string = ''
param webDigest string = ''
param relayDigest string = ''
param receiverDigest string = ''
param verifierDigest string = ''
param tenantId string = ''
param fixtureId string = ''
param issuer string = ''
param audience string = ''

import { stagingNames, stagingGroup, stagingTags } from './layout.bicep'

var restoreGroup = 'rg-loyalty-hdb-release-restore'
var tags = union(stagingTags, {
  'azd-env-name': environmentName
})

resource resourceGroup 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: stagingGroup
  location: location
  tags: tags
}

module budget './budget.bicep' = if (phase == 'foundation') {
  name: 'loyalty-staging-budget'
  params: {
    groupNames: [stagingGroup, restoreGroup]
    email: budgetEmail
    startDate: budgetStartDate
    endDate: budgetEndDate
  }
}

module foundation './foundation.bicep' = if (phase == 'foundation') {
  name: 'loyalty-staging-foundation'
  scope: resourceGroup
  params: {
    tags: tags
  }
  dependsOn: [budget]
}

module bootstrap './job.bicep' = if (phase == 'bootstrap') {
  name: 'loyalty-staging-bootstrap'
  scope: resourceGroup
  params: {
    job: 'bootstrap'
    digest: bootstrapDigest
    tenantId: tenantId
    fixtureId: fixtureId
    tags: tags
  }
}

module apps './apps.bicep' = if (phase == 'apps') {
  name: 'loyalty-staging-apps'
  scope: resourceGroup
  params: {
    apiDigest: apiDigest
    webDigest: webDigest
    relayDigest: relayDigest
    receiverDigest: receiverDigest
    verifierDigest: verifierDigest
    tenantId: tenantId
    issuer: issuer
    audience: audience
    tags: tags
  }
}

var names = stagingNames(resourceGroup.id)
resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' existing = {
  name: names.registry
  scope: resourceGroup
}

output AZURE_RESOURCE_GROUP string = resourceGroup.name
output AZURE_CONTAINER_REGISTRY_NAME string = registry.name
output AZURE_CONTAINER_REGISTRY_ENDPOINT string = phase == 'foundation' ? foundation!.outputs.registryLoginServer : registry.properties.loginServer
output AZURE_CONTAINER_APPS_ENVIRONMENT_NAME string = names.environment
output AZURE_KEY_VAULT_NAME string = names.vault
output HORIZONDB_CLUSTER_NAME string = names.cluster
output STAGING_STORAGE_ACCOUNT string = names.storage
