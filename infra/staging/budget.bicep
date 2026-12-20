targetScope = 'subscription'

param groupNames string[]
@minLength(3)
param email string
@minLength(10)
@maxLength(10)
param startDate string
@minLength(10)
@maxLength(10)
param endDate string

resource budget 'Microsoft.Consumption/budgets@2024-08-01' = {
  name: 'loyalty-hdb-release-staging-200'
  properties: {
    amount: 200
    category: 'Cost'
    timeGrain: 'Monthly'
    timePeriod: {
      startDate: startDate
      endDate: endDate
    }
    filter: {
      dimensions: {
        name: 'ResourceGroupName'
        operator: 'In'
        values: groupNames
      }
    }
    notifications: {
      actual80: {
        enabled: true
        threshold: 80
        thresholdType: 'Actual'
        operator: 'GreaterThanOrEqualTo'
        contactEmails: [email]
      }
    }
  }
}
