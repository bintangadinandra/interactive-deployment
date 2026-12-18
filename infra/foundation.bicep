targetScope = 'resourceGroup'

@description('Azure region for the foundation resources.')
param location string

@description('1-8 lowercase letters/digits, starting with a letter. Validated by the interactive entry point.')
@minLength(1)
@maxLength(8)
param resourcePrefix string

var tags = {
  Workload: 'ArcMonitor'
  Environment: 'Lab'
  purpose: 'hv-hyperv-arc-demo'
  managedBy: 'interactive-deployment'
  labPrefix: resourcePrefix
}

resource natIp 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: 'pip-${resourcePrefix}-nat'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}

resource nat 'Microsoft.Network/natGateways@2024-05-01' = {
  name: 'nat-${resourcePrefix}'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: {
    idleTimeoutInMinutes: 10
    publicIpAddresses: [{ id: natIp.id }]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-${resourcePrefix}'
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: ['10.50.0.0/16'] }
    subnets: [
      {
        name: 'snet-${resourcePrefix}'
        properties: {
          addressPrefix: '10.50.1.0/24'
          defaultOutboundAccess: false
          natGateway: { id: nat.id }
        }
      }
      {
        name: 'AzureBastionSubnet'
        properties: { addressPrefix: '10.50.250.0/26' }
      }
    ]
  }
}

resource bastionIp 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: 'pip-${resourcePrefix}-bastion'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}

resource bastion 'Microsoft.Network/bastionHosts@2024-05-01' = {
  name: 'bas-${resourcePrefix}'
  location: location
  tags: tags
  sku: { name: 'Basic' }
  properties: {
    ipConfigurations: [
      {
        name: 'default'
        properties: {
          subnet: { id: '${vnet.id}/subnets/AzureBastionSubnet' }
          publicIPAddress: { id: bastionIp.id }
        }
      }
    ]
  }
}

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'law-${resourcePrefix}'
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

output vnetId string = vnet.id
output labSubnetId string = '${vnet.id}/subnets/snet-${resourcePrefix}'
output natGatewayId string = nat.id
output bastionId string = bastion.id
output workspaceResourceId string = workspace.id
output workspaceId string = workspace.properties.customerId
