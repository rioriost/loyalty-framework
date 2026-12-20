import { stagingNames } from './layout.bicep'

param workload 'api' | 'web' | 'relay' | 'receiver'
@minLength(64)
@maxLength(64)
param digest string
param tags object
param settings array
param secretSettings array
param minReplicas int
param maxReplicas int

var names = stagingNames(resourceGroup().id)
var vaultHost = 'https://${names.vault}${environment().suffixes.keyvaultDns}'

resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' existing = {
  name: names.registry
}

var registryHost = registry.properties.loginServer

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: 'id-loyalty-${workload}'
}

resource managedEnvironment 'Microsoft.App/managedEnvironments@2025-01-01' existing = {
  name: names.environment
}

var ingress = {
  external: false
  targetPort: 8080
  transport: 'auto'
  allowInsecure: false
}
var vaultRefs = [for s in secretSettings: {
  name: s.ref
  keyVaultUrl: '${vaultHost}/secrets/${s.secret}'
  identity: identity.id
}]
var secretEnv = [for s in secretSettings: {
  name: s.env
  secretRef: s.ref
}]

resource app 'Microsoft.App/containerApps@2025-01-01' = {
  name: 'loyalty-${workload}'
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
    configuration: union({
      activeRevisionsMode: 'Single'
      registries: [
        {
          server: registryHost
          identity: identity.id
        }
      ]
      secrets: vaultRefs
    }, workload == 'relay' ? {} : { ingress: ingress })
    template: {
      containers: [
        {
          name: workload
          image: '${registryHost}/loyalty-${workload}@sha256:${digest}'
          resources: {
            cpu: workload == 'api' ? json('1.0') : json('0.5')
            memory: workload == 'api' ? '2Gi' : '1Gi'
          }
          env: concat(settings, [{ name: 'AZURE_CLIENT_ID', value: identity.properties.clientId }], secretEnv)
          probes: workload == 'relay' ? [] : [
            {
              type: 'Readiness'
              httpGet: {
                path: '/healthz'
                port: 8080
              }
              periodSeconds: 10
              failureThreshold: 3
            }
          ]
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: maxReplicas
      }
    }
  }
}

output fqdn string = workload == 'relay' ? '' : app.properties.configuration.ingress.fqdn
