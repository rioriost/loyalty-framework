import { stagingNames } from './layout.bicep'

param tags object
var names = stagingNames(resourceGroup().id)
var location = 'japaneast'

resource cluster 'Microsoft.HorizonDb/clusters@2026-10-01-preview' = {
  name: names.cluster
  location: location
  tags: tags
  properties: {
    postgreSqlVersion: '17'
    aiModelManagement: 'Disabled'
    network: {
      publicAccess: 'Disabled'
    }
    backup: {
      retentionDays: 7
      geoRedundancy: 'Disabled'
    }
  }
}

resource pool 'Microsoft.HorizonDb/clusters/pools@2026-10-01-preview' = {
  parent: cluster
  name: 'defaultpool'
  properties: {
    computeModel: {
      type: 'Provisioned'
      computeProcessor: 'Intel'
      computeGeneration: 1
      vCores: 4
    }
    highAvailability: {
      mode: 'ZoneRedundant'
    }
    nodeCount: 2
    parameterGroup: {
      parameterGroupResourceId: subscriptionResourceId('Microsoft.HorizonDb/locations/parameterGroups', location, 'default_pg17')
      applyMethod: 'Immediate'
    }
  }
}

output clusterId string = cluster.id
output clusterName string = cluster.name
