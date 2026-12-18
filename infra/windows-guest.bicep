targetScope = 'resourceGroup'

param location string

@minLength(1)
@maxLength(8)
param resourcePrefix string

@allowed([
  'WIN2019-GUEST'
  'WIN2022-GUEST'
  'WIN2025-GUEST-01'
  'SQL2019-GUEST'
])
param guestName string = 'WIN2022-GUEST'

@description('Unique execution ID; changing it requests a fresh execution of the managed command.')
param runId string

@secure()
param guestPassword string

var builder = base64(loadTextContent('../../lab-kit/build-guest.ps1'))
var plan = base64(loadTextContent('../shared/Get-WindowsGuestPlan.ps1'))
var script = replace(replace(loadTextContent('../host/Build-WindowsGuest.ps1'), '__BUILDER_BASE64__', builder), '__GUEST_PLAN_BASE64__', plan)
var suffixes = {
  'WIN2019-GUEST': 'win19'
  'WIN2022-GUEST': 'win22'
  'WIN2025-GUEST-01': 'win25'
  'SQL2019-GUEST': 'sql19'
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' existing = {
  name: 'vm-${resourcePrefix}'
}

resource guestBuild 'Microsoft.Compute/virtualMachines/runCommands@2024-07-01' = {
  name: 'rc-${resourcePrefix}-${suffixes[guestName]}'
  parent: vm
  location: location
  tags: {
    Workload: 'ArcMonitor'
    Environment: 'Lab'
    purpose: 'hv-hyperv-arc-demo'
    managedBy: 'interactive-deployment'
    labPrefix: resourcePrefix
  }
  properties: {
    asyncExecution: true
    timeoutInSeconds: 7200
    treatFailureAsDeploymentFailure: true
    source: { script: script }
    parameters: [
      { name: 'ExpectedComputerName', value: vm.name }
      { name: 'RunId', value: runId }
      { name: 'GuestName', value: guestName }
    ]
    protectedParameters: [
      { name: 'GuestPassword', value: guestPassword }
    ]
  }
}
