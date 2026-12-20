targetScope = 'subscription'

import { stagingTags, stagingGroup } from './layout.bicep'

// Use with `az deployment sub validate --validation-level Provider`, not `create`.
resource group 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: stagingGroup
  location: 'japaneast'
  tags: stagingTags
}

module database './database.bicep' = {
  name: 'loyalty-staging-database'
  scope: group
  params: {
    tags: stagingTags
  }
}
