targetScope = 'resourceGroup'

param location string
@minLength(1)
@maxLength(8)
param resourcePrefix string
@minLength(3)
@maxLength(24)
param accountName string
param tenantId string
param operatorPrincipalId string
param hostPrincipalId string

var tags = {
  Workload: 'ArcMonitor'
  Environment: 'Lab'
  managedBy: 'interactive-deployment'
  labPrefix: resourcePrefix
  bundleTransfer: 'v1'
  tenantId: tenantId
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: accountName
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    defaultToOAuthAuthentication: true
  }
}

resource blobs 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: storage
  name: 'default'
}

resource containers 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = [for name in ['bundles', 'receipts']: {
  parent: blobs
  name: name
  properties: { publicAccess: 'None' }
}]

// Each interactive identity gets only the data-plane access needed in each direction.
var grants = [
  { container: 0, principal: operatorPrincipalId, role: 'ba92f5b4-2d11-453d-a403-e96b0029c9fe' }
  { container: 1, principal: operatorPrincipalId, role: '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1' }
  { container: 0, principal: hostPrincipalId, role: '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1' }
  { container: 1, principal: hostPrincipalId, role: 'ba92f5b4-2d11-453d-a403-e96b0029c9fe' }
]

resource roles 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for grant in grants: {
  name: guid(containers[grant.container].id, grant.principal, grant.role)
  scope: containers[grant.container]
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', grant.role)
    principalId: grant.principal
    principalType: 'User'
  }
}]

output accountName string = storage.name
output accountId string = storage.id
