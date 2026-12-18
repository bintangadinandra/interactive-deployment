# OFFLINE ONLY. Azure CLI, Bicep and interactive prompts are mocked.
$ErrorActionPreference = 'Stop'
$sourceRoot = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('hv-foundation-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture -Force | Out-Null
foreach ($name in 'Start-Deployment.ps1', 'shared', 'checkpoints', 'infra') {
    Copy-Item -LiteralPath (Join-Path $sourceRoot $name) -Destination $fixture -Recurse
}
. "$fixture\shared\Common.ps1"
$global:FoundationTest = @{ passed = 0; failed = 0 }

function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($null -ne $failure -and $failure -match $Pattern) "Expected '$Pattern'; received '$failure'."
}

function Read-Host {
    param([string]$Prompt)
    if ($global:FoundationTest.answers.Count -eq 0) { throw "Unexpected prompt: $Prompt" }
    return $global:FoundationTest.answers.Dequeue()
}

function bicep {
    $arguments = @($args)
    $path = $arguments[[Array]::IndexOf($arguments, '--outfile') + 1]
    [IO.File]::WriteAllText($path, '{"resources":[]}')
    $global:LASTEXITCODE = 0
}

function az {
    $arguments = @($args)
    $global:FoundationTest.calls.Add($arguments)
    $global:LASTEXITCODE = 0
    Assert ($arguments -contains '--subscription') 'An Azure call omitted the selected subscription.'
    $subscription = $arguments[[Array]::IndexOf($arguments, '--subscription') + 1]
    Assert ($subscription -eq $global:FoundationTest.configuration.subscriptionId) 'Wrong subscription.'
    $verb = $arguments[0..1] -join ' '
    $result = switch ($verb) {
        'account show' { @{ id = $subscription; name = 'Offline subscription'; tenantId = $subscription; state = 'Enabled' }; break }
        'account list-locations' { throw 'account list-locations does not accept --subscription.' }
        'rest --method' {
            $url = $arguments[[Array]::IndexOf($arguments, '--url') + 1]
            Assert ($url -eq "/subscriptions/$subscription/locations?api-version=2022-12-01") 'Locations request is not scoped to the selected subscription.'
            Assert ($arguments[2] -eq 'get') 'Locations lookup must be read-only.'
            Assert ($arguments[[Array]::IndexOf($arguments, '--query') + 1] -eq 'value') 'Locations response must extract the value array.'
            @(@{ name = 'southeastasia' })
            break
        }
        'provider show' { return $global:FoundationTest.registration }
        'group exists' { return $global:FoundationTest.groupExists }
        'group show' { @{ location = 'eastus' }; break }
        'group create' { $global:FoundationTest.groupExists = 'true'; return '' }
        'resource list' {
            if ($global:FoundationTest.collision) { @(@{ name = 'vnet-demo'; type = 'Microsoft.Network/virtualNetworks'; location = 'southeastasia'; tags = @{} }) }
            else { @() }
            break
        }
        'deployment group' {
            switch ($arguments[2]) {
                'what-if' {
                    @{ status = 'Succeeded'; changes = @(@{ changeType = $global:FoundationTest.changeType; resourceId = "$($global:FoundationTest.scope)/providers/Microsoft.Network/virtualNetworks/vnet-demo" }) }
                }
                'create' {
                    if ($global:FoundationTest.deploymentFails) { $global:LASTEXITCODE = 7; return '' }
                    @{
                        vnetId = @{ value = "$($global:FoundationTest.scope)/providers/Microsoft.Network/virtualNetworks/vnet-demo" }
                        labSubnetId = @{ value = "$($global:FoundationTest.scope)/providers/Microsoft.Network/virtualNetworks/vnet-demo/subnets/snet-demo" }
                        workspaceId = @{ value = '11111111-2222-3333-4444-555555555555' }
                    }
                }
                default { throw "Unmocked deployment command: $arguments" }
            }
            break
        }
        'resource show' {
            $id = $arguments[[Array]::IndexOf($arguments, '--ids') + 1]
            $properties = @{ provisioningState = 'Succeeded' }
            $sku = 'Standard'
            switch (($id -split '/')[-1]) {
                'vnet-demo' {
                    $properties.subnets = @(
                        @{
                            name = 'snet-demo'; id = "$id/subnets/snet-demo"
                            properties = @{
                                addressPrefix = '10.50.1.0/24'; defaultOutboundAccess = $false
                                natGateway = @{ id = "$($global:FoundationTest.scope)/providers/Microsoft.Network/natGateways/nat-demo" }
                            }
                        }
                        @{ name = 'AzureBastionSubnet'; id = "$id/subnets/AzureBastionSubnet"; properties = @{ addressPrefix = '10.50.250.0/26' } }
                    )
                    if ($global:FoundationTest.badNat) { $properties.subnets[0].properties.natGateway.id = 'wrong' }
                }
                'nat-demo' {
                    $properties.publicIpAddresses = @(@{ id = "$($global:FoundationTest.scope)/providers/Microsoft.Network/publicIPAddresses/pip-demo-nat" })
                }
                'bas-demo' {
                    $sku = 'Basic'
                    $properties.ipConfigurations = @(@{ properties = @{
                        subnet = @{ id = "$($global:FoundationTest.scope)/providers/Microsoft.Network/virtualNetworks/vnet-demo/subnets/AzureBastionSubnet" }
                        publicIPAddress = @{ id = "$($global:FoundationTest.scope)/providers/Microsoft.Network/publicIPAddresses/pip-demo-bastion" }
                    } })
                }
                'law-demo' {
                    $sku = 'PerGB2018'
                    $properties.sku = @{ name = $sku }
                    $properties.customerId = '11111111-2222-3333-4444-555555555555'
                    $properties.retentionInDays = 30
                }
                default { $properties.publicIPAllocationMethod = 'Static'; $properties.ipAddress = '192.0.2.1' }
            }
            $tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo'; Workload = 'ArcMonitor'; Environment = 'Lab' }
            if ($global:FoundationTest.missingWorkloadTag) { $tags.Remove('Workload') }
            @{ id = $id; location = 'southeastasia'; properties = $properties; sku = @{ name = $sku }; tags = $tags }
            break
        }
        default { throw "Unmocked Azure command: $arguments" }
    }
    return (ConvertTo-Json -InputObject $result -Depth 20 -Compress)
}

function Reset-Mocks {
    $global:FoundationTest.configuration = [ordered]@{
        subscriptionId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
        resourceGroup = 'rg-offline'
        region = 'southeastasia'
        resourcePrefix = 'demo'
    }
    $global:FoundationTest.scope = "/subscriptions/$($global:FoundationTest.configuration.subscriptionId)/resourceGroups/rg-offline"
    $global:FoundationTest.configPath = Join-Path $fixture 'deployment.json'
    $global:FoundationTest.statePath = Join-Path $fixture ".local\$($global:FoundationTest.configuration.subscriptionId)\rg-offline\demo\state.json"
    if (Test-Path -LiteralPath $global:FoundationTest.statePath) { Remove-Item -LiteralPath $global:FoundationTest.statePath -Force }
    Write-DeploymentJson -Path $global:FoundationTest.configPath -Value $global:FoundationTest.configuration
    $global:FoundationTest.answers = New-Object 'System.Collections.Generic.Queue[string]'
    $global:FoundationTest.calls = New-Object 'System.Collections.Generic.List[object]'
    $global:FoundationTest.groupExists = 'true'
    $global:FoundationTest.registration = 'Registered'
    $global:FoundationTest.collision = $false
    $global:FoundationTest.changeType = 'Create'
    $global:FoundationTest.badNat = $false
    $global:FoundationTest.deploymentFails = $false
    $global:FoundationTest.missingWorkloadTag = $false
}

function Test([string]$Name, [scriptblock]$Action) {
    Reset-Mocks
    try {
        & $Action
        $global:FoundationTest.passed++
        Write-Host "PASS $Name"
    }
    catch {
        $global:FoundationTest.failed++
        Write-Host "FAIL $Name : $($_.Exception.Message)" -ForegroundColor Red
    }
}

try {
    Test 'Prefix boundary and invalid characters are rejected' {
        Assert (Test-DeploymentInput resourcePrefix 'a1234567') 'Eight-character prefix rejected.'
        foreach ($invalid in '', 'a12345678', 'Demo', '1demo', 'a-b', '../demo') {
            Assert (-not (Test-DeploymentInput resourcePrefix $invalid)) "Accepted invalid prefix '$invalid'."
        }
        Assert (-not (Test-DeploymentInput subscriptionId '00000000-0000-0000-0000-000000000000')) 'Empty GUID accepted.'
    }
    Test 'Old defaults without prefix load, malformed configuration fails' {
        [IO.File]::WriteAllText($global:FoundationTest.configPath, '{"subscriptionId":"","resourceGroup":"","region":""}')
        Assert ((Read-DeploymentConfiguration $global:FoundationTest.configPath).resourcePrefix -eq '') 'Missing prefix was not blank.'
        Assert ((Read-DeploymentConfiguration $global:FoundationTest.configPath).hostVmSize -eq 'Standard_E8s_v6') 'Legacy defaults did not initialize the host size.'
        [IO.File]::WriteAllText($global:FoundationTest.configPath, '{"subscriptionId":42}')
        Assert-Throws { Read-DeploymentConfiguration $global:FoundationTest.configPath } 'must be a string'
        [IO.File]::WriteAllText($global:FoundationTest.configPath, '{invalid')
        Assert-Throws { Read-DeploymentConfiguration $global:FoundationTest.configPath } 'Cannot read deployment configuration'
    }
    Test 'Enter reuses saved values; a changed prefix is persisted before cancellation' {
        $configuration = Read-DeploymentConfiguration $global:FoundationTest.configPath
        $configuration.hostVmSize = 'Standard_D16s_v6'
        Write-DeploymentJson -Path $global:FoundationTest.configPath -Value $configuration
        foreach ($answer in '', '', '', 'a12345678', 'new', '') { $global:FoundationTest.answers.Enqueue($answer) }
        & "$fixture\Start-Deployment.ps1" -ConfigurationPath $global:FoundationTest.configPath
        $saved = Read-DeploymentConfiguration $global:FoundationTest.configPath
        Assert ($saved.subscriptionId -eq $global:FoundationTest.configuration.subscriptionId -and $saved.resourcePrefix -eq 'new') 'Saved defaults are incorrect.'
        Assert ($saved.hostVmSize -eq 'Standard_D16s_v6') 'Foundation erased the saved host size.'
        Assert (@($global:FoundationTest.calls | Where-Object { $_[0] -eq 'rest' }).Count -eq 1) 'Selected subscription locations were not queried.'
        Assert (@($global:FoundationTest.calls | Where-Object { $_[0] -eq 'deployment' -and $_[2] -eq 'create' }).Count -eq 0) 'Cancellation deployed resources.'
    }
    Test 'Region absent from selected subscription stops before checkpoint execution' {
        foreach ($answer in '', '', 'westus', '') { $global:FoundationTest.answers.Enqueue($answer) }
        Assert-Throws { & "$fixture\Start-Deployment.ps1" -ConfigurationPath $global:FoundationTest.configPath } 'region is not listed'
        Assert (@($global:FoundationTest.calls | Where-Object { $_[0] -notin 'account', 'rest' }).Count -eq 0) 'Invalid region reached foundation operations.'
    }
    Test 'Missing providers stop before resource-group creation' {
        $global:FoundationTest.registration = 'NotRegistered'
        Assert-Throws { & "$fixture\checkpoints\01-AzureFoundation.ps1" -Configuration $global:FoundationTest.configuration } 'not Registered'
        Assert (@($global:FoundationTest.calls | Where-Object { $_[0] -eq 'group' }).Count -eq 0) 'Provider prerequisite did not stop early.'
    }
    Test 'Existing unowned resource names cannot be adopted' {
        $global:FoundationTest.collision = $true
        Assert-Throws { & "$fixture\checkpoints\01-AzureFoundation.ps1" -Configuration $global:FoundationTest.configuration } 'Name collision'
    }
    Test 'Declining resource-group creation performs no Azure mutation' {
        $global:FoundationTest.groupExists = 'false'
        $global:FoundationTest.answers.Enqueue('')
        & "$fixture\checkpoints\01-AzureFoundation.ps1" -Configuration $global:FoundationTest.configuration
        Assert (@($global:FoundationTest.calls | Where-Object { $_ -contains 'create' }).Count -eq 0) 'Declined group was created.'
    }
    Test 'New resource group is retained when foundation deployment is declined' {
        $global:FoundationTest.groupExists = 'false'
        $global:FoundationTest.answers.Enqueue('CREATE'); $global:FoundationTest.answers.Enqueue('')
        & "$fixture\checkpoints\01-AzureFoundation.ps1" -Configuration $global:FoundationTest.configuration
        Assert ($global:FoundationTest.groupExists -eq 'true') 'Resource group was not created.'
        $creation = @($global:FoundationTest.calls | Where-Object { $_[0] -eq 'group' -and $_[1] -eq 'create' })[0]
        Assert ($creation -contains 'Workload=ArcMonitor' -and $creation -contains 'Environment=Lab') 'Resource group creation omitted required tags.'
        Assert (@($global:FoundationTest.calls | Where-Object { $_[0] -eq 'deployment' -and $_[2] -eq 'create' }).Count -eq 0) 'Declined foundation was deployed.'
        Assert (-not (Test-Path -LiteralPath $global:FoundationTest.statePath)) 'Cancellation recorded deployment success.'
    }
    Test 'What-if deletion blocks deployment even with approval queued' {
        $global:FoundationTest.changeType = 'Delete'
        $global:FoundationTest.answers.Enqueue('DEPLOY')
        Assert-Throws { & "$fixture\checkpoints\01-AzureFoundation.ps1" -Configuration $global:FoundationTest.configuration } 'includes a deletion'
        Assert (@($global:FoundationTest.calls | Where-Object { $_[0] -eq 'deployment' -and $_[2] -eq 'create' }).Count -eq 0) 'Unsafe preview was deployed.'
    }
    Test 'Approved deployment verifies all resources and records outputs' {
        $global:FoundationTest.answers.Enqueue('DEPLOY')
        & "$fixture\checkpoints\01-AzureFoundation.ps1" -Configuration $global:FoundationTest.configuration
        $state = Get-Content -LiteralPath $global:FoundationTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Completed' -and $state.outputs.workspaceId.value) 'Verified outputs were not saved.'
        Assert (@($global:FoundationTest.calls | Where-Object { $_[0] -eq 'resource' -and $_[1] -eq 'show' }).Count -eq 6) 'Did not read all six resources.'
        $global:FoundationTest.badNat = $true
        $global:FoundationTest.answers.Enqueue('DEPLOY')
        Assert-Throws { & "$fixture\checkpoints\01-AzureFoundation.ps1" -Configuration $global:FoundationTest.configuration } 'outbound-NAT verification failed'
        $state = Get-Content -LiteralPath $global:FoundationTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed') 'Rerun trusted old success or hid verification failure.'
    }
    Test 'Native CLI deployment failure is recorded and propagated' {
        $global:FoundationTest.deploymentFails = $true
        $global:FoundationTest.answers.Enqueue('DEPLOY')
        Assert-Throws { & "$fixture\checkpoints\01-AzureFoundation.ps1" -Configuration $global:FoundationTest.configuration } 'Azure CLI failed'
        $state = Get-Content -LiteralPath $global:FoundationTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed') 'Failed deployment recorded success.'
    }
    Test 'Missing required workload tag fails resource verification' {
        $global:FoundationTest.missingWorkloadTag = $true
        $global:FoundationTest.answers.Enqueue('DEPLOY')
        Assert-Throws { & "$fixture\checkpoints\01-AzureFoundation.ps1" -Configuration $global:FoundationTest.configuration } 'Resource verification failed'
        $state = Get-Content -LiteralPath $global:FoundationTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed') 'Missing required tag recorded success.'
    }
}
finally {
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
Write-Host "OFFLINE ONLY: $($global:FoundationTest.passed) passed; $($global:FoundationTest.failed) failed. No Azure deployment occurred."
$failed = $global:FoundationTest.failed
Remove-Variable -Name FoundationTest -Scope Global
if ($failed) { throw "$failed foundation test(s) failed." }
