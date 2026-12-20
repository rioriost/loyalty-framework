import { stagingNames, secretNames } from './layout.bicep'

param job 'bootstrap' | 'verify' | 'load'
@minLength(64)
@maxLength(64)
param digest string
@minLength(1)
@maxLength(128)
param tenantId string
@maxLength(40)
param fixtureId string = ''
param tags object
param settings array = []

var names = stagingNames(resourceGroup().id)
var vaultHost = 'https://${names.vault}${environment().suffixes.keyvaultDns}'
var evidenceStorageName = 'loyalty-evidence'
var evidenceVolumeName = 'release-evidence'
var evidenceMountPath = '/mnt/loyalty-evidence'
var secretSettings = job == 'bootstrap' ? [
  { env: 'PGUSER', ref: 'pg-admin-user', secret: secretNames.adminUser }
  { env: 'PGPASSWORD', ref: 'pg-admin-password', secret: secretNames.adminPassword }
  { env: 'PG_APP_PASSWORD', ref: 'pg-app-password', secret: secretNames.appPassword }
  { env: 'PG_OUTBOX_PASSWORD', ref: 'pg-outbox-password', secret: secretNames.relayPassword }
  { env: 'PG_VERIFY_PASSWORD', ref: 'pg-verify-password', secret: secretNames.verifyPassword }
] : job == 'verify' ? [
  { env: 'PG_VERIFY_DSN', ref: 'verify-dsn', secret: secretNames.verifyDsn }
] : []
var secretEnv = [for s in secretSettings: {
  name: s.env
  secretRef: s.ref
}]
var vaultSecrets = [for s in secretSettings: {
  name: s.ref
  keyVaultUrl: '${vaultHost}/secrets/${s.secret}'
  identity: identity.id
}]
var commonSettings = [
  { name: 'TENANT_ID', value: tenantId }
]

resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' existing = {
  name: names.registry
}

var registryHost = registry.properties.loginServer

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: 'id-loyalty-${job}'
}

resource managedEnvironment 'Microsoft.App/managedEnvironments@2025-01-01' existing = {
  name: names.environment
}

resource evidenceStorage 'Microsoft.App/managedEnvironments/storages@2025-01-01' existing = {
  parent: managedEnvironment
  name: evidenceStorageName
}

resource cluster 'Microsoft.HorizonDb/clusters@2026-10-01-preview' existing = {
  name: names.cluster
}

resource writer 'Microsoft.HorizonDb/clusters/endpoints@2026-10-01-preview' existing = {
  parent: cluster
  name: cluster.name
}

var bootstrapSettings = [
  { name: 'PGHOST', value: writer.properties.fullyQualifiedDomainName }
]

resource manualJob 'Microsoft.App/jobs@2025-01-01' = {
  name: 'loyalty-${job}'
  location: resourceGroup().location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identity.id}': {}
    }
  }
  properties: {
    environmentId: managedEnvironment.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Manual'
      replicaTimeout: 3600
      replicaRetryLimit: 0
      manualTriggerConfig: {
        parallelism: 1
        replicaCompletionCount: 1
      }
      registries: [
        {
          server: registryHost
          identity: identity.id
        }
      ]
      ...(job == 'load' ? {
        identitySettings: [
          { identity: identity.id, lifecycle: 'None' }
        ]
      } : {})
      secrets: vaultSecrets
    }
    template: {
      ...(job == 'verify' ? {
        volumes: [
          {
            name: evidenceVolumeName
            // A symbolic .name is constant; resolve only the name at runtime to require the binding.
            #disable-next-line use-resource-symbol-reference
            storageName: reference(evidenceStorage.id, evidenceStorage.apiVersion, 'Full').name
            storageType: 'AzureFile'
            mountOptions: 'uid=10001,gid=10001,dir_mode=0700,file_mode=0600'
          }
        ]
      } : {})
      containers: [
        {
          name: job
          image: '${registryHost}/loyalty-${job == 'bootstrap' ? 'bootstrap' : 'verify'}@sha256:${digest}'
          resources: {
            cpu: json('4.0')
            memory: '8Gi'
          }
          ...(job == 'verify' ? {
            volumeMounts: [{ volumeName: evidenceVolumeName, mountPath: evidenceMountPath }]
          } : {})
          ...(job == 'load' ? { args: ['smoke'] } : {})
          env: concat(commonSettings, settings, secretEnv, job == 'verify' ? [
            { name: 'AZURE_CLIENT_ID', value: identity.properties.clientId }
            { name: 'LOYALTY_EVIDENCE_MOUNT', value: evidenceMountPath }
          ] : job == 'bootstrap'
            ? concat(bootstrapSettings, empty(fixtureId) ? [] : [{ name: 'LOAD_FIXTURE_ID', value: fixtureId }])
            : [])
        }
      ]
    }
  }
}
