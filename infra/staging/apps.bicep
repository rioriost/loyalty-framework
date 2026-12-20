import { stagingNames, receipts, secretNames } from './layout.bicep'

@minLength(64)
@maxLength(64)
param apiDigest string
@minLength(64)
@maxLength(64)
param webDigest string
@minLength(64)
@maxLength(64)
param relayDigest string
@minLength(64)
@maxLength(64)
param receiverDigest string
@minLength(64)
@maxLength(64)
param verifierDigest string
@minLength(1)
param tenantId string
@minLength(1)
param issuer string
@minLength(1)
param audience string
param tags object

var names = stagingNames(resourceGroup().id)
var tableUrl = 'https://${names.storage}.table.${environment().suffixes.storage}/${receipts}'
var stamp = [
  { name: 'ISOLATION_MODE', value: 'DeploymentStamp' }
  { name: 'TENANT_ID', value: tenantId }
]
var http = [
  { name: 'PORT', value: '8080' }
  { name: 'HOST', value: '0.0.0.0' }
]

module api './app.bicep' = {
  name: 'api'
  params: {
    workload: 'api'
    digest: apiDigest
    tags: tags
    minReplicas: 2
    maxReplicas: 4
    settings: concat(http, stamp, [
      { name: 'LOYALTY_API_MODE', value: 'production' }
      { name: 'LOYALTY_AUTH_ISSUER', value: issuer }
      { name: 'LOYALTY_AUTH_AUDIENCE', value: audience }
    ])
    secretSettings: [
      { env: 'PG_DSN', ref: 'api-dsn', secret: secretNames.appDsn }
      { env: 'LOYALTY_AUTH_HS256_KEY', ref: 'api-hs256-key', secret: secretNames.issuerKey }
    ]
  }
}

module web './app.bicep' = {
  name: 'web'
  params: {
    workload: 'web'
    digest: webDigest
    tags: tags
    minReplicas: 1
    maxReplicas: 2
    settings: concat(http, [{ name: 'RUST_API_URL', value: 'https://${api.outputs.fqdn}' }])
    secretSettings: []
  }
}

module receiver './app.bicep' = {
  name: 'receiver'
  params: {
    workload: 'receiver'
    digest: receiverDigest
    tags: tags
    minReplicas: 1
    maxReplicas: 2
    settings: concat(http, [{ name: 'RECEIPT_TABLE_URL', value: tableUrl }])
    secretSettings: [{ env: 'OUTBOX_DELIVERY_TOKEN', ref: 'delivery-token', secret: secretNames.deliveryToken }]
  }
}

module relay './app.bicep' = {
  name: 'relay'
  params: {
    workload: 'relay'
    digest: relayDigest
    tags: tags
    minReplicas: 1
    maxReplicas: 1
    settings: concat(stamp, [
      { name: 'LOYALTY_WORKER_MODE', value: 'outbox' }
      { name: 'OUTBOX_DELIVERY_URL', value: 'https://${receiver.outputs.fqdn}/outbox' }
    ])
    secretSettings: [
      { env: 'PG_DSN', ref: 'relay-dsn', secret: secretNames.relayDsn }
      { env: 'OUTBOX_DELIVERY_TOKEN', ref: 'delivery-token', secret: secretNames.deliveryToken }
    ]
  }
}

module verifier './job.bicep' = {
  name: 'verify'
  params: {
    job: 'verify'
    digest: verifierDigest
    tenantId: tenantId
    tags: tags
    settings: [{ name: 'RECEIPT_TABLE_URL', value: tableUrl }]
  }
}

module httpLoad './job.bicep' = {
  name: 'load'
  params: {
    job: 'load'
    digest: verifierDigest
    tenantId: tenantId
    tags: tags
  }
}
