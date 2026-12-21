# OFFLINE ONLY. Azure CLI, Bicep and prompts are mocked; temporary Windows ACLs are real.
$ErrorActionPreference = 'Stop'
$sourceRoot = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('hv-host-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture -Force | Out-Null
foreach ($name in 'Start-Deployment.ps1', 'shared', 'checkpoints', 'infra') {
    Copy-Item -LiteralPath (Join-Path $sourceRoot $name) -Destination $fixture -Recurse
}
$originalLocalAppData = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path $fixture 'private-profile'
. "$fixture\shared\Common.ps1"
$global:HostTest = @{ passed = 0; failed = 0; secret = 'Offline-Test-Password-7!' }

function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($failure -and $failure -match $Pattern) "Expected '$Pattern'; received '$failure'."
}

function Read-Host {
    param([string]$Prompt, [switch]$AsSecureString)
    if ($AsSecureString) {
        $global:HostTest.passwordPrompts++
        $value = $global:HostTest.secret
        if ($global:HostTest.passwordMismatch -and $global:HostTest.passwordPrompts -eq 2) { $value += 'different' }
        return (ConvertTo-SecureString $value -AsPlainText -Force)
    }
    if ($global:HostTest.answers.Count -eq 0) { throw "Unexpected prompt: $Prompt" }
    return $global:HostTest.answers.Dequeue()
}

function bicep {
    $arguments = @($args)
    [IO.File]::WriteAllText($arguments[[Array]::IndexOf($arguments, '--outfile') + 1], '{"resources":[]}')
    $global:LASTEXITCODE = 0
}

function az {
    $a = @($args)
    $global:HostTest.calls.Add($a)
    $global:LASTEXITCODE = 0
    Assert ($a -contains '--subscription') 'Missing explicit subscription.'
    $sub = $a[[Array]::IndexOf($a, '--subscription') + 1]
    Assert ($sub -eq $global:HostTest.configuration.subscriptionId) 'Wrong subscription.'
    Assert (($a -join ' ') -notmatch [regex]::Escape($global:HostTest.secret)) 'Password exposed in command arguments.'
    $result = switch ($a[0..1] -join ' ') {
        'account show' { @{ id = $sub; state = 'Enabled'; name = 'Offline subscription'; tenantId = $sub }; break }
        'rest --method' { @(@{ name = 'southeastasia' }); break }
        'provider show' { return 'Registered' }
        'resource list' { $global:HostTest.inventory; break }
        'resource show' {
            $id = $a[[Array]::IndexOf($a, '--ids') + 1]
            Assert ($global:HostTest.resources.ContainsKey($id)) "Unmocked resource: $id"
            $resource = @{} + $global:HostTest.resources[$id]
            if ($id -eq $global:HostTest.vmId) {
                $resource.properties = @{} + $resource.properties
                $resource.properties.Remove('securityProfile')
            }
            $resource
            break
        }
        'vm show' {
            $id = $a[[Array]::IndexOf($a, '--ids') + 1]
            Assert ($id -eq $global:HostTest.vmId) 'Unexpected VM ID.'
            $resource = $global:HostTest.resources[$id]
            $flat = @{} + $resource.properties
            foreach ($key in 'id', 'location', 'tags') { $flat[$key] = $resource[$key] }
            $flat
            break
        }
        'vm list-skus' {
            $size = $a[[Array]::IndexOf($a, '--size') + 1]
            $isDSeries = $size -eq 'Standard_D16s_v6'
            $family = if ($isDSeries) { 'standardDSv6Family' } elseif ($size -eq 'Standard_E8s_v7') { 'standardESv7Family' } else { 'standardESv6Family' }
            $cpus = if ($isDSeries) { '16' } else { '8' }
            @(@{
                name = $size; family = $family
                restrictions = $global:HostTest.restrictions
                capabilities = @(
                    @{ name = 'vCPUs'; value = $cpus }, @{ name = 'MemoryGB'; value = '64' }
                    @{ name = 'HyperVGenerations'; value = 'V2' }, @{ name = 'PremiumIO'; value = 'True' }
                    @{ name = 'AcceleratedNetworkingEnabled'; value = 'True' }
                )
            })
            break
        }
        'vm list-usage' {
            @(
                @{ name = @{ value = 'standardESv6Family'; localizedValue = 'Standard ESv6 Family' }; limit = $global:HostTest.familyLimit; currentValue = 0 }
                @{ name = @{ value = 'standardESv7Family'; localizedValue = 'Standard ESv7 Family' }; limit = $global:HostTest.familyLimit; currentValue = 0 }
                @{ name = @{ value = 'standardDSv6Family'; localizedValue = 'Standard DSv6 Family' }; limit = $global:HostTest.dFamilyLimit; currentValue = $global:HostTest.dFamilyUsage }
                @{ name = @{ value = 'cores'; localizedValue = 'Total Regional vCPUs' }; limit = $global:HostTest.regionalLimit; currentValue = 0 }
            )
            break
        }
        'vm image' {
            @{ name = '26100.1.20261101'; hyperVGeneration = 'V2'; architecture = 'x64' }
            break
        }
        'vm get-instance-view' {
            $code = if ($global:HostTest.stopped) { 'PowerState/deallocated' } else { 'PowerState/running' }
            @{ statuses = @(@{ code = $code }); vmAgent = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }) } }
            break
        }
        'deployment group' {
            $parameterPath = $a[[Array]::IndexOf($a, '--parameters') + 1].Substring(1)
            Assert (Test-Path -LiteralPath $parameterPath) 'Protected parameter file was not created.'
            $global:HostTest.privatePath = $parameterPath
            Assert ((Get-Acl -LiteralPath (Split-Path -Parent $parameterPath)).AreAccessRulesProtected) 'Credential directory inherits permissions.'
            $parameters = Get-Content -LiteralPath $parameterPath -Raw | ConvertFrom-Json
            Assert ($parameters.parameters.adminPassword.value -ceq $global:HostTest.secret) 'Incorrect protected password.'
            Assert ($parameters.parameters.imageVersion.value -eq '26100.1.20261101') 'Image version was not pinned.'
            Assert ($parameters.parameters.vmSize.value -eq $global:HostTest.configuration.hostVmSize) 'Selected VM size was not passed to Bicep.'
            if ($a[2] -eq 'what-if') {
                Assert ($a -contains 'ResourceIdOnly') 'Preview could include secret resource payloads.'
                @{ status = 'Succeeded'; changes = @(@{ changeType = $global:HostTest.changeType; resourceId = $global:HostTest.vmId }) }
            }
            elseif ($a[2] -eq 'create') {
                if ($global:HostTest.deploymentFails) { $global:LASTEXITCODE = 9 }
                return ''
            }
            else { throw "Unmocked deployment: $a" }
            break
        }
        default { throw "Unmocked Azure command: $a" }
    }
    return (ConvertTo-Json -InputObject $result -Depth 30 -Compress)
}

function Reset-Mocks {
    $global:HostTest.configuration = [ordered]@{
        subscriptionId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
        resourceGroup = 'rg-offline'; region = 'southeastasia'; resourcePrefix = 'demo'; hostVmSize = 'Standard_E8s_v6'
    }
    $scope = '/subscriptions/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/resourceGroups/rg-offline'
    $vmId = "$scope/providers/Microsoft.Compute/virtualMachines/vm-demo"
    $nicId = "$scope/providers/Microsoft.Network/networkInterfaces/nic-demo"
    $osId = "$scope/providers/Microsoft.Compute/disks/disk-demo-os"
    $dataId = "$scope/providers/Microsoft.Compute/disks/disk-demo-data"
    $vnetId = "$scope/providers/Microsoft.Network/virtualNetworks/vnet-demo"
    $subnetId = "$vnetId/subnets/snet-demo"
    $natId = "$scope/providers/Microsoft.Network/natGateways/nat-demo"
    $bastionId = "$scope/providers/Microsoft.Network/bastionHosts/bas-demo"
    $global:HostTest.vmId = $vmId
    $global:HostTest.base = Join-Path $fixture '.local\aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\rg-offline\demo'
    $global:HostTest.statePath = Join-Path $global:HostTest.base 'host\state.json'
    $global:HostTest.foundationPath = Join-Path $global:HostTest.base 'state.json'
    $global:HostTest.calls = New-Object 'System.Collections.Generic.List[object]'
    $global:HostTest.answers = New-Object 'System.Collections.Generic.Queue[string]'
    $global:HostTest.inventory = @()
    $global:HostTest.restrictions = @()
    $global:HostTest.familyLimit = 8
    $global:HostTest.dFamilyLimit = 16
    $global:HostTest.dFamilyUsage = 0
    $global:HostTest.regionalLimit = 8
    $global:HostTest.passwordPrompts = 0
    $global:HostTest.passwordMismatch = $false
    $global:HostTest.deploymentFails = $false
    $global:HostTest.changeType = 'Create'
    $global:HostTest.stopped = $false
    $global:HostTest.privatePath = $null
    $global:HostTest.resources = @{}
    $outputs = @{}
    foreach ($entry in @{ vnetId = $vnetId; labSubnetId = $subnetId; natGatewayId = $natId; bastionId = $bastionId }.GetEnumerator()) {
        $outputs[$entry.Key] = @{ value = $entry.Value }
    }
    Write-DeploymentJson -Path $global:HostTest.foundationPath -Value @{
        checkpoint = '01-AzureFoundation'; status = 'Completed'
        configuration = $global:HostTest.configuration; outputs = $outputs
    }
    Write-DeploymentJson -Path (Join-Path $fixture 'deployment.json') -Value $global:HostTest.configuration
    foreach ($id in $vmId, $nicId, $osId, $dataId, $vnetId, $natId, $bastionId) {
        $global:HostTest.resources[$id] = @{
            id = $id; location = 'southeastasia'
            tags = @{ Workload = 'ArcMonitor'; Environment = 'Lab'; managedBy = 'interactive-deployment'; labPrefix = 'demo' }
            properties = @{ provisioningState = 'Succeeded' }
        }
    }
    $global:HostTest.resources[$vnetId].properties.subnets = @(@{
        id = $subnetId
        properties = @{ addressPrefix = '10.50.1.0/24'; natGateway = @{ id = $natId }; defaultOutboundAccess = $false }
    })
    $global:HostTest.resources[$vmId].properties += @{
        hardwareProfile = @{ vmSize = 'Standard_E8s_v6' }; securityProfile = @{ securityType = 'Standard' }
        osProfile = @{
            computerName = 'vm-demo'; adminUsername = 'labadmin'
            windowsConfiguration = @{ provisionVMAgent = $true; enableAutomaticUpdates = $false; patchSettings = @{ patchMode = 'Manual' } }
        }
        storageProfile = @{
            imageReference = @{ publisher = 'MicrosoftWindowsServer'; offer = 'WindowsServer'; sku = '2025-datacenter-g2'; version = '26100.1.20261101' }
            osDisk = @{ managedDisk = @{ id = $osId } }
            dataDisks = @(@{ lun = 0; managedDisk = @{ id = $dataId }; caching = 'ReadWrite' })
        }
        networkProfile = @{ networkInterfaces = @(@{ id = $nicId }) }
        diagnosticsProfile = @{ bootDiagnostics = @{ enabled = $true } }
    }
    $global:HostTest.resources[$nicId].properties += @{
        virtualMachine = @{ id = $vmId }; enableAcceleratedNetworking = $true
        ipConfigurations = @(@{ properties = @{ subnet = @{ id = $subnetId }; privateIPAddress = '10.50.1.4' } })
    }
    foreach ($id in $osId, $dataId) {
        $global:HostTest.resources[$id].sku = @{ name = 'Premium_LRS' }
        $global:HostTest.resources[$id].managedBy = $vmId
        $global:HostTest.resources[$id].properties.diskSizeGB = if ($id -eq $osId) { 128 } else { 512 }
    }
    $global:HostTest.resources[$osId].properties.hyperVGeneration = 'V2'
    $global:HostTest.resources[$osId].properties.osType = 'Windows'
}

function Invoke-HostCheckpoint {
    & "$fixture\checkpoints\02-HyperVHost.ps1" -Configuration $global:HostTest.configuration
}

function Test([string]$Name, [scriptblock]$Action) {
    Reset-Mocks
    try {
        & $Action
        $global:HostTest.passed++
        Write-Host "PASS $Name"
    }
    catch {
        $global:HostTest.failed++
        Write-Host "FAIL $Name : $($_.Exception.Message)" -ForegroundColor Red
    }
}

try {
    Test 'Cloud Shell creates owner-only temporary directories without LOCALAPPDATA and reports mkdir failures' {
        $originalOS = $env:OS
        $savedLocalAppData = $env:LOCALAPPDATA
        $directory = $null
        function mkdir {
            Assert (($args[0..1] -join ' ') -eq '-m 700') 'Directory was not created with owner-only permissions.'
            $global:LASTEXITCODE = if ($global:HostTest.mkdirFails) { 1 } else { 0 }
            if (-not $global:HostTest.mkdirFails) { New-Item -ItemType Directory -Path $args[-1] | Out-Null }
        }
        try {
            $env:OS = 'Linux'
            $env:LOCALAPPDATA = $null
            $directory = New-DeploymentPrivateDirectory
            Assert (Test-Path -LiteralPath $directory) 'Temporary directory was not created.'
            Assert ((Split-Path -Parent $directory) -eq ([IO.Path]::GetTempPath()).TrimEnd('\', '/')) 'Directory is not under the system temporary path.'
            $global:HostTest.mkdirFails = $true
            Assert-Throws { New-DeploymentPrivateDirectory } 'owner-only permissions'
        }
        finally {
            $env:OS = $originalOS
            $env:LOCALAPPDATA = $savedLocalAppData
            if ($directory) { Remove-Item -LiteralPath $directory -Force }
        }
    }
    Test 'E8s v7 validates and deploys using eight vCPUs and its own family quota' {
        Assert (Test-DeploymentInput -Name hostVmSize -Value 'Standard_E8s_v7') 'E8s v7 was rejected.'
        Assert (-not (Test-DeploymentInput -Name hostVmSize -Value 'Standard_E8s_v8')) 'Unsupported size was accepted.'
        $global:HostTest.configuration.hostVmSize = 'Standard_E8s_v7'
        $global:HostTest.resources[$global:HostTest.vmId].properties.hardwareProfile.vmSize = 'Standard_E8s_v7'
        $global:HostTest.familyLimit = 7
        Assert-Throws { Invoke-HostCheckpoint } 'Insufficient standardESv7Family quota.*8 required'
        $global:HostTest.familyLimit = 8
        $global:HostTest.answers.Enqueue('PREVIEW'); $global:HostTest.answers.Enqueue('DEPLOY')
        Invoke-HostCheckpoint
        $state = Get-Content -LiteralPath $global:HostTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.vmSize -eq 'Standard_E8s_v7' -and $state.status -eq 'Completed') 'E8s v7 deployment did not verify.'
    }
    Test 'Verification-only mode never creates a missing host' {
        Assert-Throws {
            & "$fixture\checkpoints\02-HyperVHost.ps1" -Configuration $global:HostTest.configuration -VerifyOnly
        } 'host VM is missing'
        Assert ($global:HostTest.passwordPrompts -eq 0) 'Verification requested credentials.'
        Assert (@($global:HostTest.calls | Where-Object { $_[0] -eq 'deployment' -or $_[1] -eq 'list-usage' }).Count -eq 0) 'Verification attempted provisioning.'
        $state = Get-Content -LiteralPath $global:HostTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed') 'Missing host verification recorded success.'
    }
    Test 'Checkpoint selection dispatches host without replaying foundation' {
        foreach ($answer in '', '', '', '', '', '') { $global:HostTest.answers.Enqueue($answer) }
        & "$fixture\Start-Deployment.ps1" -Checkpoint 2 -ConfigurationPath (Join-Path $fixture 'deployment.json')
        Assert (@($global:HostTest.calls | Where-Object { $_[0] -eq 'group' }).Count -eq 0) 'Replayed foundation resource-group operations.'
        Assert ($global:HostTest.passwordPrompts -eq 0) 'Cancellation requested a password.'
    }
    Test 'VM size selection rejects undersized D8, saves D16 and reuses it on Enter' {
        foreach ($answer in '', '', '', '', 'Standard_D8s_v6', 'Standard_D16s_v6', '') { $global:HostTest.answers.Enqueue($answer) }
        $global:HostTest.familyLimit = 0
        $global:HostTest.regionalLimit = 16
        & "$fixture\Start-Deployment.ps1" -Checkpoint 2 -ConfigurationPath (Join-Path $fixture 'deployment.json')
        $saved = Read-DeploymentConfiguration -Path (Join-Path $fixture 'deployment.json')
        Assert ($saved.hostVmSize -eq 'Standard_D16s_v6') 'D16 selection was not saved.'
        foreach ($answer in '', '', '', '', '', '') { $global:HostTest.answers.Enqueue($answer) }
        & "$fixture\Start-Deployment.ps1" -Checkpoint 2 -ConfigurationPath (Join-Path $fixture 'deployment.json')
        $state = Get-Content -LiteralPath $global:HostTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.vmSize -eq 'Standard_D16s_v6' -and $state.status -eq 'Cancelled') 'Enter did not reuse D16 or preflight required ESv6 quota.'
    }
    Test 'D16 enforces 16 available regional and DSv6 vCPUs, then verifies a D16 deployment' {
        $global:HostTest.configuration.hostVmSize = 'Standard_D16s_v6'
        $global:HostTest.resources[$global:HostTest.vmId].properties.hardwareProfile.vmSize = 'Standard_D16s_v6'
        $global:HostTest.familyLimit = 0
        $global:HostTest.regionalLimit = 15
        Assert-Throws { Invoke-HostCheckpoint } 'Insufficient cores quota.*16 required'
        $global:HostTest.regionalLimit = 16
        $global:HostTest.dFamilyLimit = 17
        $global:HostTest.dFamilyUsage = 2
        Assert-Throws { Invoke-HostCheckpoint } 'Insufficient standardDSv6Family quota.*16 required'
        Assert ($global:HostTest.passwordPrompts -eq 0) 'Insufficient D16 quota prompted for credentials.'
        $global:HostTest.dFamilyLimit = 18
        $global:HostTest.answers.Enqueue('PREVIEW'); $global:HostTest.answers.Enqueue('DEPLOY')
        Invoke-HostCheckpoint
        $state = Get-Content -LiteralPath $global:HostTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.vmSize -eq 'Standard_D16s_v6' -and $state.status -eq 'Completed') 'D16 deployment did not verify.'
    }
    Test 'Missing or mismatched foundation is rejected before Azure access' {
        Remove-Item -LiteralPath $global:HostTest.foundationPath -Force
        Assert-Throws { Invoke-HostCheckpoint } 'state is missing'
        Assert ($global:HostTest.calls.Count -eq 0) 'Accessed Azure without foundation state.'
    }
    Test 'Foundation output cannot redirect deployment to an outside subnet' {
        $foundation = Get-Content -LiteralPath $global:HostTest.foundationPath -Raw | ConvertFrom-Json
        $foundation.outputs.labSubnetId.value = '/outside/subnet'
        Write-DeploymentJson -Path $global:HostTest.foundationPath -Value $foundation
        Assert-Throws { Invoke-HostCheckpoint } 'output mismatch'
        Assert ($global:HostTest.calls.Count -eq 0) 'Trusted an outside subnet.'
    }
    Test 'Live NAT drift blocks host provisioning' {
        $vnet = @($global:HostTest.resources.Values | Where-Object { $_.id -like '*/virtualNetworks/*' })[0]
        $vnet.properties.subnets[0].properties.defaultOutboundAccess = $true
        Assert-Throws { Invoke-HostCheckpoint } 'has drifted'
    }
    Test 'Regional and family quotas are independently enforced before password prompts' {
        $global:HostTest.regionalLimit = 7
        Assert-Throws { Invoke-HostCheckpoint } 'Insufficient cores quota'
        $global:HostTest.regionalLimit = 8
        $global:HostTest.familyLimit = 0
        Assert-Throws { Invoke-HostCheckpoint } 'Insufficient standardESv6Family quota'
        Assert ($global:HostTest.passwordPrompts -eq 0) 'Quota failure prompted for a password.'
        Assert (@($global:HostTest.calls | Where-Object { $_[0] -eq 'deployment' }).Count -eq 0) 'Quota failure reached deployment.'
    }
    Test 'Subscription SKU restriction blocks provisioning' {
        $global:HostTest.restrictions = @(@{ type = 'Location'; reasonCode = 'NotAvailableForSubscription' })
        Assert-Throws { Invoke-HostCheckpoint } 'regional/subscription restriction'
    }
    Test 'Unowned same-name resources cannot be adopted' {
        $global:HostTest.inventory = @(@{ name = 'nic-demo'; type = 'Microsoft.Network/networkInterfaces'; location = 'southeastasia'; tags = @{} })
        Assert-Throws { Invoke-HostCheckpoint } 'Name collision'
    }
    Test 'Orphan OS disk blocks creation instead of replacing existing boot data' {
        $global:HostTest.inventory = @(@{
            name = 'disk-demo-os'; type = 'Microsoft.Compute/disks'; location = 'southeastasia'
            tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo' }
        })
        Assert-Throws { Invoke-HostCheckpoint } 'already exists without the host VM'
        Assert ($global:HostTest.passwordPrompts -eq 0) 'Orphan disk reached password/deployment stage.'
    }
    Test 'Owned unattached NIC and matching data disk can resume a partial creation' {
        $global:HostTest.inventory = @(
            @{ name = 'nic-demo'; type = 'Microsoft.Network/networkInterfaces'; location = 'southeastasia'; tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo' } }
            @{ name = 'disk-demo-data'; type = 'Microsoft.Compute/disks'; location = 'southeastasia'; tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo' } }
        )
        $nic = @($global:HostTest.resources.Values | Where-Object { $_.id -like '*/networkInterfaces/*' })[0]
        $data = @($global:HostTest.resources.Values | Where-Object { $_.id -like '*/disks/*-data' })[0]
        $nic.properties.Remove('virtualMachine')
        $data.Remove('managedBy')
        $global:HostTest.answers.Enqueue('')
        Invoke-HostCheckpoint
        $state = Get-Content -LiteralPath $global:HostTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Cancelled') 'Owned unattached resources blocked preflight.'
        $data.properties.diskSizeGB = 128
        Assert-Throws { Invoke-HostCheckpoint } 'No automatic resizing'
    }
    Test 'An existing healthy host is read-only and needs no spare quota or password' {
        Write-DeploymentJson -Path $global:HostTest.statePath -Value @{
            checkpoint = '02-HyperVHost'; status = 'Failed'; error = 'Previous missing security field'
        }
        $global:HostTest.inventory = @(@{
            name = 'vm-demo'; type = 'Microsoft.Compute/virtualMachines'; location = 'southeastasia'
            tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo' }
        })
        $global:HostTest.familyLimit = 0
        Invoke-HostCheckpoint
        $state = Get-Content -LiteralPath $global:HostTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Completed' -and $state.outputs.privateIp -eq '10.50.1.4') 'Existing host not verified.'
        Assert (-not $state.error) 'Successful verification retained the previous failure.'
        Assert (@($global:HostTest.calls | Where-Object { $_[0] -eq 'vm' -and $_[1] -eq 'show' }).Count -eq 1) 'VM verification did not use the Compute-specific read.'
        Assert ($global:HostTest.passwordPrompts -eq 0) 'Existing VM prompted for credentials.'
        Assert (@($global:HostTest.calls | Where-Object { $_[1] -eq 'list-usage' -or $_[0] -eq 'deployment' }).Count -eq 0) 'Existing VM was redeployed or required additional quota.'
        $global:HostTest.resources[$global:HostTest.vmId].properties.hardwareProfile.vmSize = 'Standard_D16s_v6'
        Assert-Throws { Invoke-HostCheckpoint } "hardwareProfile.vmSize: expected 'Standard_E8s_v6', actual 'Standard_D16s_v6'"
        $global:HostTest.resources[$global:HostTest.vmId].properties.hardwareProfile.vmSize = 'Standard_E8s_v6'
        $global:HostTest.stopped = $true
        Assert-Throws { Invoke-HostCheckpoint } 'not Running'
    }
    Test 'Host verification reports all mismatches and missing fields without mutating the VM' {
        $global:HostTest.inventory = @(@{
            name = 'vm-demo'; type = 'Microsoft.Compute/virtualMachines'; location = 'southeastasia'
            tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo' }
        })
        $vm = $global:HostTest.resources[$global:HostTest.vmId].properties
        $vm.securityProfile.Remove('securityType')
        $vm.osProfile.windowsConfiguration.enableAutomaticUpdates = $true
        Assert-Throws { Invoke-HostCheckpoint } "securityProfile.securityType: expected 'Standard', actual '<missing>'.*enableAutomaticUpdates: expected 'False', actual 'True'"
        $state = Get-Content -LiteralPath $global:HostTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed' -and $state.error -match "actual '<missing>'") 'Mismatch details were not saved in failed state.'
        Assert ($global:HostTest.passwordPrompts -eq 0) 'Verification prompted for credentials.'
        Assert (@($global:HostTest.calls | Where-Object { $_[0] -eq 'deployment' }).Count -eq 0) 'Mismatched host was redeployed.'
        $vm.securityProfile.securityType = 'TrustedLaunch'
        Assert-Throws { Invoke-HostCheckpoint } "securityProfile.securityType: expected 'Standard', actual 'TrustedLaunch'"
        $vm.securityProfile.securityType = 'Standard'
        $vm.osProfile.windowsConfiguration.Remove('enableAutomaticUpdates')
        Assert-Throws { Invoke-HostCheckpoint } "enableAutomaticUpdates: expected 'False', actual '<missing>'"
    }
    Test 'Approved host saves verified outputs without persisting credentials' {
        $global:HostTest.answers.Enqueue('PREVIEW'); $global:HostTest.answers.Enqueue('DEPLOY')
        Invoke-HostCheckpoint
        $text = Get-Content -LiteralPath $global:HostTest.statePath -Raw
        $state = $text | ConvertFrom-Json
        Assert ($state.status -eq 'Completed' -and $state.outputs.vmId -eq $global:HostTest.vmId) 'Host output missing.'
        Assert ($text -notmatch [regex]::Escape($global:HostTest.secret)) 'Password persisted in state.'
        Assert (-not (Test-Path -LiteralPath $global:HostTest.privatePath)) 'Credential file was not cleaned.'
    }
    Test 'Declined deployment cleans protected parameters and records cancellation' {
        $global:HostTest.answers.Enqueue('PREVIEW'); $global:HostTest.answers.Enqueue('')
        Invoke-HostCheckpoint
        Assert (-not (Test-Path -LiteralPath $global:HostTest.privatePath)) 'Cancelled preview left a credential file.'
        Assert (@($global:HostTest.calls | Where-Object { $_[0] -eq 'deployment' -and $_[2] -eq 'create' }).Count -eq 0) 'Cancelled deployment was submitted.'
    }
    Test 'Password mismatch stops without a deployment or credential file' {
        $global:HostTest.passwordMismatch = $true
        $global:HostTest.answers.Enqueue('PREVIEW')
        Assert-Throws { Invoke-HostCheckpoint } 'Passwords do not match'
        Assert (@($global:HostTest.calls | Where-Object { $_[0] -eq 'deployment' }).Count -eq 0) 'Password mismatch reached Azure deployment.'
    }
    Test 'Failed deployment propagates failure and cleans protected parameters' {
        $global:HostTest.deploymentFails = $true
        $global:HostTest.answers.Enqueue('PREVIEW'); $global:HostTest.answers.Enqueue('DEPLOY')
        Assert-Throws { Invoke-HostCheckpoint } 'Azure CLI failed'
        $state = Get-Content -LiteralPath $global:HostTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed') 'Deployment error recorded success.'
        Assert (-not (Test-Path -LiteralPath $global:HostTest.privatePath)) 'Failed deployment left a credential file.'
    }
    Test 'Deletion preview blocks deployment and cleans credentials' {
        $global:HostTest.changeType = 'Delete'
        $global:HostTest.answers.Enqueue('PREVIEW')
        Assert-Throws { Invoke-HostCheckpoint } 'includes a deletion'
        Assert (-not (Test-Path -LiteralPath $global:HostTest.privatePath)) 'Unsafe preview left a credential file.'
    }
    Test 'Public NIC and missing OS-disk tags cannot be reported as success' {
        $global:HostTest.answers.Enqueue('PREVIEW'); $global:HostTest.answers.Enqueue('DEPLOY')
        $nic = @($global:HostTest.resources.Values | Where-Object { $_.id -like '*/networkInterfaces/*' })[0]
        $nic.properties.ipConfigurations[0].properties.publicIPAddress = @{ id = '/unexpected/publicIp' }
        Assert-Throws { Invoke-HostCheckpoint } 'NIC verification failed'
        $nic.properties.ipConfigurations[0].properties.Remove('publicIPAddress')
        $os = @($global:HostTest.resources.Values | Where-Object { $_.id -like '*/disks/*-os' })[0]
        $os.tags.Remove('Environment')
        $global:HostTest.answers.Enqueue('PREVIEW'); $global:HostTest.answers.Enqueue('DEPLOY')
        Assert-Throws { Invoke-HostCheckpoint } 'Resource verification failed'
    }
}
finally {
    $env:LOCALAPPDATA = $originalLocalAppData
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
Write-Host "OFFLINE ONLY: $($global:HostTest.passed) passed; $($global:HostTest.failed) failed. No Azure deployment occurred."
$failed = $global:HostTest.failed
Remove-Variable -Name HostTest -Scope Global
if ($failed) { throw "$failed host test(s) failed." }
