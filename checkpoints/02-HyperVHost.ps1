[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Configuration,
    [switch]$VerifyOnly,
    [string]$WorkingDirectory
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. "$root\shared\Common.ps1"
foreach ($name in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
    if (-not (Test-DeploymentInput -Name $name -Value $Configuration[$name])) {
        throw "Invalid checkpoint configuration: $name. Run Start-Deployment.ps1."
    }
}
$sub = $Configuration.subscriptionId
$rg = $Configuration.resourceGroup
$region = $Configuration.region
$prefix = $Configuration.resourcePrefix
$scope = "/subscriptions/$sub/resourceGroups/$rg"
$base = Join-Path $root ".local\$sub\$rg\$prefix"
if ($WorkingDirectory) { $base = $WorkingDirectory }
$local = Join-Path $base 'host'
$statePath = Join-Path $local 'state.json'
$vmName = "vm-$prefix"
$vmSize = $Configuration.hostVmSize
$requiredCpus = if ($vmSize -eq 'Standard_D16s_v6') { 16 } else { 8 }
if ($vmSize -eq 'Standard_D16s_v6') {
    Write-Host 'D16s_v6 has 16 host vCPUs: the original 12-busy-vCPU contention scene needs tuning; this checkpoint does not change demo workloads.' -ForegroundColor Yellow
}
$subnetId = "$scope/providers/Microsoft.Network/virtualNetworks/vnet-$prefix/subnets/snet-$prefix"
$resources = [ordered]@{
    vm = @{ name = $vmName; type = 'Microsoft.Compute/virtualMachines'; api = '2024-07-01' }
    nic = @{ name = "nic-$prefix"; type = 'Microsoft.Network/networkInterfaces'; api = '2024-05-01' }
    osDisk = @{ name = "disk-$prefix-os"; type = 'Microsoft.Compute/disks'; api = '2024-03-02' }
    dataDisk = @{ name = "disk-$prefix-data"; type = 'Microsoft.Compute/disks'; api = '2024-03-02' }
}
$state = [ordered]@{
    checkpoint = '02-HyperVHost'; status = 'InProgress'; configuration = $Configuration
    deploymentName = "host-$prefix"; vmSize = $vmSize; updatedUtc = [datetime]::UtcNow.ToString('o')
}

function Get-HostResource {
    param([string]$Id, [string]$Api)

    $item = if ($Id -eq "$scope/providers/Microsoft.Compute/virtualMachines/$vmName") {
        Get-DeploymentVmResource -SubscriptionId $sub -ResourceId $Id
    }
    else {
        Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('resource', 'show', '--ids', $Id, '--api-version', $Api, '-o', 'json') | ConvertFrom-Json
    }
    if ($item.id -ne $Id -or $item.location -ne $region -or $item.properties.provisioningState -ne 'Succeeded' -or
        $item.tags.managedBy -ne 'interactive-deployment' -or $item.tags.labPrefix -ne $prefix -or
        $item.tags.Workload -cne 'ArcMonitor' -or $item.tags.Environment -cne 'Lab') {
        throw "Resource verification failed: $Id. Inspect its location, provisioning state and tags; no automatic replacement is performed."
    }
    return $item
}

function Get-VerifiedHost {
    $actual = @{}
    foreach ($key in $resources.Keys) {
        $resource = $resources[$key]
        $actual[$key] = Get-HostResource -Id "$scope/providers/$($resource.type)/$($resource.name)" -Api $resource.api
    }
    $vm = $actual.vm.properties
    $nic = $actual.nic.properties
    $windows = $vm.osProfile.windowsConfiguration
    $image = $vm.storageProfile.imageReference
    $checks = [ordered]@{
        'hardwareProfile.vmSize' = @{ expected = $vmSize; actual = $vm.hardwareProfile.vmSize }
        'securityProfile.securityType' = @{ expected = 'Standard'; actual = $vm.securityProfile.securityType }
        'osProfile.computerName' = @{ expected = $vmName; actual = $vm.osProfile.computerName }
        'osProfile.adminUsername' = @{ expected = 'labadmin'; actual = $vm.osProfile.adminUsername }
        'osProfile.windowsConfiguration.provisionVMAgent' = @{ expected = $true; actual = $windows.provisionVMAgent }
        'osProfile.windowsConfiguration.enableAutomaticUpdates' = @{ expected = $false; actual = $windows.enableAutomaticUpdates }
        'osProfile.windowsConfiguration.patchSettings.patchMode' = @{ expected = 'Manual'; actual = $windows.patchSettings.patchMode }
        'storageProfile.imageReference.publisher' = @{ expected = 'MicrosoftWindowsServer'; actual = $image.publisher }
        'storageProfile.imageReference.offer' = @{ expected = 'WindowsServer'; actual = $image.offer }
        'storageProfile.imageReference.sku' = @{ expected = '2025-datacenter-g2'; actual = $image.sku }
        'diagnosticsProfile.bootDiagnostics.enabled' = @{ expected = $true; actual = $vm.diagnosticsProfile.bootDiagnostics.enabled }
    }
    $mismatches = @(
        foreach ($entry in $checks.GetEnumerator()) {
            if ($entry.Value.actual -ne $entry.Value.expected) {
                $observed = if ($null -eq $entry.Value.actual) { '<missing>' } else { [string]$entry.Value.actual }
                "{0}: expected '{1}', actual '{2}'" -f $entry.Key, $entry.Value.expected, $observed
            }
        }
    )
    if ($mismatches.Count) {
        throw "Host VM configuration differs from the planned Windows 2025 / $vmSize / Standard-security host. $($mismatches -join '; '). Review it manually; no resize, reinstall or agent change is performed."
    }
    if (@($vm.networkProfile.networkInterfaces).Count -ne 1 -or $vm.networkProfile.networkInterfaces[0].id -ne $actual.nic.id -or
        $nic.virtualMachine.id -ne $actual.vm.id -or $nic.enableAcceleratedNetworking -ne $true -or $nic.networkSecurityGroup.id -or
        @($nic.ipConfigurations).Count -ne 1 -or $nic.ipConfigurations[0].properties.publicIPAddress.id -or
        $nic.ipConfigurations[0].properties.subnet.id -ne $subnetId -or
        -not $nic.ipConfigurations[0].properties.privateIPAddress) {
        throw 'Host NIC verification failed: expected one accelerated private NIC in the lab subnet without a public IP or NSG.'
    }
    if ($vm.storageProfile.osDisk.managedDisk.id -ne $actual.osDisk.id -or
        @($vm.storageProfile.dataDisks).Count -ne 1 -or $vm.storageProfile.dataDisks[0].lun -ne 0 -or
        $vm.storageProfile.dataDisks[0].managedDisk.id -ne $actual.dataDisk.id -or $vm.storageProfile.dataDisks[0].caching -ne 'ReadWrite') {
        throw 'Host disk attachment verification failed.'
    }
    foreach ($key in 'osDisk', 'dataDisk') {
        $size = if ($key -eq 'osDisk') { 128 } else { 512 }
        if ($actual[$key].properties.diskSizeGB -ne $size -or $actual[$key].sku.name -ne 'Premium_LRS' -or
            $actual[$key].managedBy -ne $actual.vm.id) { throw "Host disk verification failed: $key." }
    }
    if ($actual.osDisk.properties.hyperVGeneration -ne 'V2' -or $actual.osDisk.properties.osType -ne 'Windows') {
        throw 'Host OS disk must be Generation 2 Windows.'
    }
    $view = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('vm', 'get-instance-view', '--resource-group', $rg, '--name', $vmName, '--query', 'instanceView', '-o', 'json') | ConvertFrom-Json
    if ('PowerState/running' -notin @($view.statuses | ForEach-Object { $_.code }) -or
        'ProvisioningState/succeeded' -notin @($view.vmAgent.statuses | ForEach-Object { $_.code })) {
        throw 'Host is not Running with a ready Azure VM agent. Wait for readiness or deliberately start the VM, then rerun; this checkpoint never starts/restarts an existing VM.'
    }
    return [ordered]@{
        vmId = $actual.vm.id; vmName = $vmName; nicId = $actual.nic.id
        osDiskId = $actual.osDisk.id; dataDiskId = $actual.dataDisk.id
        labSubnetId = $subnetId; privateIp = $nic.ipConfigurations[0].properties.privateIPAddress
        adminUsername = 'labadmin'
    }
}

$privateDirectory = $null
$password = $null
Write-DeploymentJson -Path $statePath -Value $state
try {
    $foundationPath = Join-Path $base 'state.json'
    if (-not (Test-Path -LiteralPath $foundationPath)) { throw 'Checkpoint 01 state is missing. Complete Azure foundation with the same subscription, resource group and prefix first.' }
    $foundation = Get-Content -LiteralPath $foundationPath -Raw | ConvertFrom-Json
    if ($foundation.checkpoint -ne '01-AzureFoundation' -or $foundation.status -ne 'Completed') {
        throw 'Checkpoint 01 is not Completed. Finish and verify the Azure foundation first.'
    }
    foreach ($name in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix') {
        if ($foundation.configuration.$name -ne $Configuration[$name]) { throw "Checkpoint 01 configuration mismatch: $name." }
    }
    $expectedFoundation = @{
        vnetId = "$scope/providers/Microsoft.Network/virtualNetworks/vnet-$prefix"
        natGatewayId = "$scope/providers/Microsoft.Network/natGateways/nat-$prefix"
        bastionId = "$scope/providers/Microsoft.Network/bastionHosts/bas-$prefix"
        labSubnetId = $subnetId
    }
    foreach ($key in $expectedFoundation.Keys) {
        if ($foundation.outputs.$key.value -ne $expectedFoundation[$key]) { throw "Checkpoint 01 output mismatch: $key." }
    }
    $vnet = Get-HostResource -Id $expectedFoundation.vnetId -Api '2024-05-01'
    $nat = Get-HostResource -Id $expectedFoundation.natGatewayId -Api '2024-05-01'
    $null = Get-HostResource -Id $expectedFoundation.bastionId -Api '2024-05-01'
    $subnets = @($vnet.properties.subnets | Where-Object { $_.id -eq $subnetId })
    if ($subnets.Count -ne 1 -or $subnets[0].properties.addressPrefix -ne '10.50.1.0/24' -or
        $subnets[0].properties.natGateway.id -ne $nat.id -or $subnets[0].properties.defaultOutboundAccess -ne $false) {
        throw 'Live foundation subnet/NAT configuration has drifted. Verify checkpoint 01 before provisioning the host.'
    }
    $registration = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('provider', 'show', '--namespace', 'Microsoft.Compute', '--query', 'registrationState', '-o', 'tsv')
    if ($registration -ne 'Registered') { throw 'Microsoft.Compute is not Registered. Ask a subscription administrator to register it, then retry.' }
    $inventory = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('resource', 'list', '--resource-group', $rg, '-o', 'json') | ConvertFrom-Json
    foreach ($resource in $resources.Values) {
        foreach ($existing in @($inventory | Where-Object { $_.name -eq $resource.name -and $_.type -eq $resource.type })) {
            if ($existing.tags.managedBy -ne 'interactive-deployment' -or $existing.tags.labPrefix -ne $prefix -or $existing.location -ne $region) {
                throw "Name collision or region mismatch: $($resource.name). Existing resources are not adopted or replaced."
            }
        }
    }
    if (@($inventory | Where-Object { $_.name -eq $vmName -and $_.type -eq 'Microsoft.Compute/virtualMachines' }).Count) {
        $state.outputs = Get-VerifiedHost
        $state.status = 'Completed'
        Write-Host 'Existing host verified. No deployment, password reset, resize, start or restart performed.' -ForegroundColor Green
        return
    }
    if ($VerifyOnly) { throw 'The host VM is missing. Verification never creates or repairs resources.' }
    foreach ($disk in @($inventory | Where-Object { $_.type -eq 'Microsoft.Compute/disks' -and $_.name -eq "disk-$prefix-os" })) {
        throw "OS disk $($disk.name) already exists without the host VM. Inspect and recover it manually; never overwrite a potentially bootable disk."
    }
    foreach ($resource in $resources.nic, $resources.dataDisk) {
        if (@($inventory | Where-Object { $_.name -eq $resource.name -and $_.type -eq $resource.type }).Count) {
            $existing = Get-HostResource -Id "$scope/providers/$($resource.type)/$($resource.name)" -Api $resource.api
            if ($existing.managedBy -or $existing.properties.virtualMachine.id) { throw "Resource is already attached: $($resource.name)." }
            if ($resource.type -eq 'Microsoft.Compute/disks' -and
                ($existing.properties.diskSizeGB -ne 512 -or $existing.sku.name -ne 'Premium_LRS')) {
                throw 'Existing data disk does not match the planned 512-GiB Premium SSD. No automatic resizing or replacement is performed.'
            }
        }
    }

    $skus = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('vm', 'list-skus', '--location', $region, '--resource-type', 'virtualMachines', '--size', $vmSize, '--all', 'true', '-o', 'json') | ConvertFrom-Json
    $sku = @($skus | Where-Object { $_.name -eq $vmSize })
    if ($sku.Count -ne 1 -or -not $sku[0].family) { throw "$vmSize is not listed in $region for this subscription. Resolve regional availability before retrying." }
    if (@($sku[0].restrictions | Where-Object { $_.type -ne 'Zone' }).Count) { throw "$vmSize has a regional/subscription restriction. Resolve the quota or availability ticket, then retry." }
    $capabilities = @{}
    foreach ($capability in $sku[0].capabilities) { $capabilities[$capability.name] = $capability.value }
    if ($capabilities.vCPUs -ne "$requiredCpus" -or [double]$capabilities.MemoryGB -lt 64 -or
        $capabilities.HyperVGenerations -notmatch 'V2' -or $capabilities.PremiumIO -ne 'True' -or
        $capabilities.AcceleratedNetworkingEnabled -ne 'True') {
        throw "$vmSize does not report the expected $requiredCpus-vCPU, 64-GiB, Gen2, Premium-storage and accelerated-networking capabilities."
    }
    $usage = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('vm', 'list-usage', '--location', $region, '-o', 'json') | ConvertFrom-Json
    foreach ($quotaName in @($sku[0].family, 'cores')) {
        $quota = @($usage | Where-Object { $_.name.value -eq $quotaName })
        if ($quota.Count -ne 1 -or $null -eq $quota[0].limit -or $null -eq $quota[0].currentValue) { throw "Cannot determine quota $quotaName in $region. No deployment submitted." }
        $available = [long]$quota[0].limit - [long]$quota[0].currentValue
        Write-Host ("Quota {0}: {1} available vCPUs; {2} required." -f $quota[0].name.localizedValue, $available, $requiredCpus)
        if ($available -lt $requiredCpus) { throw "Insufficient $quotaName quota in ${region}: $available available, $requiredCpus required. Wait for quota approval and rerun." }
    }
    $image = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('vm', 'image', 'show', '--location', $region, '--urn', 'MicrosoftWindowsServer:WindowsServer:2025-datacenter-g2:latest', '-o', 'json') | ConvertFrom-Json
    if ($image.hyperVGeneration -ne 'V2' -or $image.architecture -ne 'x64' -or $image.name -notmatch '^\d+\.\d+\.\d+$' -or $image.plan) {
        throw 'The Windows Server 2025 Gen2 x64 image could not be resolved without a Marketplace plan.'
    }
    $state.imageVersion = $image.name
    $templatePath = Join-Path $local 'host.json'
    Build-DeploymentTemplate -SourcePath (Join-Path $root 'infra\host.bicep') -OutputPath $templatePath
    Write-Host "`nHost: $vmName ($vmSize, $requiredCpus vCPU / 64 GiB), Windows Server 2025 Gen2, Standard security."
    Write-Host "Private NIC: nic-$prefix (accelerated networking); subnet: $subnetId"
    Write-Host 'Disks: 128 GiB Premium SSD OS + 512 GiB Premium SSD data (LUN 0, ReadWrite caching).'
    Write-Host 'Workload=ArcMonitor; Environment=Lab. No public IP, Hyper-V installation, guest, Arc agent or reboot.'
    Write-Host 'Windows compute and managed disks are billable. Quota checks do not guarantee capacity. Do not run with a PowerShell transcript enabled.' -ForegroundColor Yellow
    if ((Read-Host 'Type PREVIEW to provide a new host password and request Azure what-if') -cne 'PREVIEW') {
        $state.status = 'Cancelled'
        Write-Host 'Cancelled. No Azure resources were changed.'
        return
    }
    $password = Read-HostDeploymentPassword
    $privateDirectory = New-DeploymentPrivateDirectory
    $parametersPath = Join-Path $privateDirectory 'parameters.json'
    $pointer = [IntPtr]::Zero
    try {
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($password)
        $parameters = @{
            '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
            contentVersion = '1.0.0.0'
            parameters = @{
                location = @{ value = $region }; resourcePrefix = @{ value = $prefix }
                imageVersion = @{ value = $image.name }
                vmSize = @{ value = $vmSize }
                adminPassword = @{ value = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
            }
        }
        Write-DeploymentJson -Path $parametersPath -Value $parameters
    }
    finally {
        if ($pointer -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
        $parameters = $null
        $password.Dispose()
        $password = $null
    }
    $deploymentArguments = @('--resource-group', $rg, '--name', $state.deploymentName, '--template-file', $templatePath, '--parameters', "@$parametersPath", '--mode', 'Incremental')
    $preview = Invoke-DeploymentAz -SubscriptionId $sub -Arguments (@('deployment', 'group', 'what-if') + $deploymentArguments + @('--result-format', 'ResourceIdOnly', '--no-pretty-print', '-o', 'json')) | ConvertFrom-Json
    if ($preview.status -ne 'Succeeded') { throw 'Host what-if did not succeed. No deployment submitted.' }
    Write-DeploymentJson -Path (Join-Path $local 'what-if.json') -Value $preview
    foreach ($change in $preview.changes) { Write-Host ("  {0}: {1}" -f $change.changeType, $change.resourceId) }
    if (@($preview.changes | Where-Object changeType -eq 'Delete').Count) { throw 'The host preview includes a deletion. No deployment submitted.' }
    if ((Read-Host 'Review the resource-ID-only preview. Type DEPLOY to approve this billable host') -cne 'DEPLOY') {
        $state.status = 'Cancelled'
        Write-Host 'Cancelled. No host deployment submitted.'
        return
    }
    $null = Invoke-DeploymentAz -SubscriptionId $sub -Arguments (@('deployment', 'group', 'create') + $deploymentArguments + @('-o', 'none'))
    $state.outputs = Get-VerifiedHost
    $state.status = 'Completed'
}
catch {
    $state.status = 'Failed'
    $state.error = $_.Exception.Message
    throw
}
finally {
    if ($password) { $password.Dispose() }
    try {
        if ($privateDirectory -and (Test-Path -LiteralPath $privateDirectory)) { Remove-Item -LiteralPath $privateDirectory -Recurse -Force }
    }
    catch {
        $state.status = 'Failed'
        $state.error = "Temporary credential cleanup failed. Securely remove $privateDirectory before retrying."
        throw $state.error
    }
    finally {
        $state.updatedUtc = [datetime]::UtcNow.ToString('o')
        Write-DeploymentJson -Path $statePath -Value $state
    }
}
Write-Host "Checkpoint 02 verified. Host private IP: $($state.outputs.privateIp)" -ForegroundColor Green
Write-Host "Open $vmName in Azure Portal > Connect > Bastion. Sign in as labadmin with your saved password."
Write-Host "State: $statePath. Verify desktop access manually; Hyper-V configuration is checkpoint 03."
