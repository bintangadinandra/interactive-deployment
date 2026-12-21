targetScope = 'resourceGroup'

param location string

@minLength(1)
@maxLength(8)
param resourcePrefix string

@description('Exact marketplace image version resolved during preflight.')
param imageVersion string

@allowed([
  'Standard_E8s_v6'
  'Standard_E8s_v7'
  'Standard_D16s_v6'
])
param vmSize string = 'Standard_E8s_v6'

param adminUsername string = 'labadmin'

@secure()
param adminPassword string

var vmName = 'vm-${resourcePrefix}'
var osDiskName = 'disk-${resourcePrefix}-os'
var tags = {
  Workload: 'ArcMonitor'
  Environment: 'Lab'
  purpose: 'hv-hyperv-arc-demo'
  managedBy: 'interactive-deployment'
  labPrefix: resourcePrefix
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' existing = {
  name: 'vnet-${resourcePrefix}'
}

resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: 'nic-${resourcePrefix}'
  location: location
  tags: tags
  properties: {
    enableAcceleratedNetworking: true
    ipConfigurations: [
      {
        name: 'primary'
        properties: {
          primary: true
          privateIPAllocationMethod: 'Dynamic'
          subnet: { id: '${vnet.id}/subnets/snet-${resourcePrefix}' }
        }
      }
    ]
  }
}

resource dataDisk 'Microsoft.Compute/disks@2024-03-02' = {
  name: 'disk-${resourcePrefix}-data'
  location: location
  tags: tags
  sku: { name: 'Premium_LRS' }
  properties: {
    diskSizeGB: 512
    creationData: { createOption: 'Empty' }
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: vmName
  location: location
  tags: tags
  properties: {
    hardwareProfile: { vmSize: vmSize }
    securityProfile: { securityType: 'Standard' }
    osProfile: {
      computerName: vmName
      adminUsername: adminUsername
      adminPassword: adminPassword
      windowsConfiguration: {
        provisionVMAgent: true
        enableAutomaticUpdates: false
        patchSettings: { patchMode: 'Manual' }
      }
    }
    storageProfile: {
      imageReference: {
        publisher: 'MicrosoftWindowsServer'
        offer: 'WindowsServer'
        sku: '2025-datacenter-g2'
        version: imageVersion
      }
      osDisk: {
        name: osDiskName
        createOption: 'FromImage'
        diskSizeGB: 128
        caching: 'ReadWrite'
        managedDisk: { storageAccountType: 'Premium_LRS' }
        deleteOption: 'Detach'
      }
      dataDisks: [
        {
          lun: 0
          name: dataDisk.name
          createOption: 'Attach'
          caching: 'ReadWrite'
          managedDisk: { id: dataDisk.id }
          deleteOption: 'Detach'
        }
      ]
    }
    networkProfile: {
      networkInterfaces: [{ id: nic.id, properties: { primary: true, deleteOption: 'Detach' } }]
    }
    diagnosticsProfile: { bootDiagnostics: { enabled: true } }
  }
}

resource osDisk 'Microsoft.Compute/disks@2024-03-02' existing = {
  name: osDiskName
}

// The VM creates its OS disk; tag that disk only after VM provisioning.
resource osDiskTags 'Microsoft.Resources/tags@2021-04-01' = {
  name: 'default'
  scope: osDisk
  properties: { tags: tags }
  dependsOn: [vm]
}

output vmId string = vm.id
output vmName string = vm.name
output nicId string = nic.id
output osDiskId string = osDisk.id
output dataDiskId string = dataDisk.id
output labSubnetId string = '${vnet.id}/subnets/snet-${resourcePrefix}'
output privateIp string = nic.properties.ipConfigurations[0].properties.privateIPAddress
output adminUsername string = adminUsername
