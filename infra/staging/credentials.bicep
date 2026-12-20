import { stagingNames, database, secretNames, keyVaultSecretsUser, workloadNames } from './layout.bicep'

@secure()
@minLength(3)
param adminLogin string
@secure()
@minLength(16)
@maxLength(128)
param adminPassword string
@secure()
@minLength(32)
param appPassword string
@secure()
@minLength(32)
param outboxPassword string
@secure()
@minLength(32)
param verifyPassword string
@secure()
@minLength(32)
param hs256Key string
@secure()
@minLength(32)
param deliveryToken string

var names = stagingNames(resourceGroup().id)
var secretsUser = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', keyVaultSecretsUser)

resource cluster 'Microsoft.HorizonDb/clusters@2026-10-01-preview' existing = {
  name: names.cluster
}

resource writer 'Microsoft.HorizonDb/clusters/endpoints@2026-10-01-preview' existing = {
  parent: cluster
  name: cluster.name
}

resource passwordAuth 'Microsoft.HorizonDb/clusters/authentications@2026-10-01-preview' = {
  parent: cluster
  name: 'passwordMethod'
  properties: {
    state: 'Enabled'
    administratorLogin: adminLogin
    administratorLoginPassword: adminPassword
  }
}

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: names.vault
}

var writerHost = writer.properties.fullyQualifiedDomainName
var psqlTls = 'sslmode=verify-full&sslrootcert=system'
var secretValues = {
  '${secretNames.adminUser}': adminLogin
  '${secretNames.adminPassword}': adminPassword
  '${secretNames.appPassword}': appPassword
  '${secretNames.relayPassword}': outboxPassword
  '${secretNames.verifyPassword}': verifyPassword
  '${secretNames.appDsn}': 'postgresql://loyalty_stage_api:${uriComponent(appPassword)}@${writerHost}:5432/${database}?sslmode=require'
  '${secretNames.relayDsn}': 'postgresql://loyalty_stage_relay:${uriComponent(outboxPassword)}@${writerHost}:5432/${database}?sslmode=require'
  '${secretNames.verifyDsn}': 'postgresql://loyalty_stage_verify:${uriComponent(verifyPassword)}@${writerHost}:5432/${database}?${psqlTls}'
  '${secretNames.issuerKey}': hs256Key
  '${secretNames.deliveryToken}': deliveryToken
}

var grants = [
  { workload: 'bootstrap', secret: secretNames.adminUser }
  { workload: 'bootstrap', secret: secretNames.adminPassword }
  { workload: 'bootstrap', secret: secretNames.appPassword }
  { workload: 'bootstrap', secret: secretNames.relayPassword }
  { workload: 'bootstrap', secret: secretNames.verifyPassword }
  { workload: 'api', secret: secretNames.appDsn }
  { workload: 'api', secret: secretNames.issuerKey }
  { workload: 'relay', secret: secretNames.relayDsn }
  { workload: 'relay', secret: secretNames.deliveryToken }
  { workload: 'receiver', secret: secretNames.deliveryToken }
  { workload: 'verify', secret: secretNames.verifyDsn }
]

var secretList = [
  secretNames.adminUser
  secretNames.adminPassword
  secretNames.appPassword
  secretNames.relayPassword
  secretNames.verifyPassword
  secretNames.appDsn
  secretNames.relayDsn
  secretNames.verifyDsn
  secretNames.issuerKey
  secretNames.deliveryToken
]

resource secrets 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = [for name in secretList: {
  parent: vault
  name: name
  properties: {
    value: secretValues[name]
  }
}]

var secretIndexes = toObject(range(0, length(secretList)), i => secretList[i], i => i)
var identityIndexes = toObject(range(0, length(workloadNames)), i => workloadNames[i], i => i)

resource identities 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = [for workload in workloadNames: {
  name: 'id-loyalty-${workload}'
}]

resource assignments 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for grant in grants: {
  name: guid(secrets[secretIndexes[grant.secret]].id, identities[identityIndexes[grant.workload]].id, secretsUser)
  scope: secrets[secretIndexes[grant.secret]]
  properties: {
    principalId: identities[identityIndexes[grant.workload]].properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: secretsUser
  }
}]
