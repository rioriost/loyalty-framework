@export()
func stagingNames(groupId string) object => {
  registry: 'crstg${uniqueString(groupId)}'
  vault: 'kv-stg-${uniqueString(groupId)}'
  storage: 'stloyalty${uniqueString(groupId)}'
  cluster: 'hdb-stg-${uniqueString(groupId)}'
  environment: 'loyalty-staging'
}

@export()
var workloadNames = [
  'api'
  'web'
  'relay'
  'receiver'
  'bootstrap'
  'verify'
  'load'
]

@export()
var stagingGroup = 'rg-loyalty-hdb-release-stg'

@export()
var stagingTags = {
  'azd-env-name': 'hdb-release-stg'
  environment: 'staging'
  workload: 'loyalty-framework'
  data: 'synthetic-only'
}

@export()
var receipts = 'outboxreceipts'

@export()
var journal = 'requestjournal'

@export()
var database = 'loyalty_stage'

@export()
var secretNames = {
  adminUser: 'bootstrap-admin-user'
  adminPassword: 'bootstrap-admin-password'
  appPassword: 'bootstrap-app-password'
  relayPassword: 'bootstrap-outbox-password'
  verifyPassword: 'bootstrap-verify-password'
  appDsn: 'api-dsn'
  relayDsn: 'relay-dsn'
  verifyDsn: 'verify-dsn'
  issuerKey: 'api-hs256-key'
  deliveryToken: 'outbox-delivery-token'
}

@export()
var keyVaultSecretsUser = '4633458b-17de-408a-b874-0445c86b69e6'
