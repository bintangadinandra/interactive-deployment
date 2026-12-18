# OFFLINE ONLY. Azure CLI and every host storage, feature and networking operation are mocked.
$ErrorActionPreference = 'Stop'
$sourceRoot = Split-Path -Parent $PSScriptRoot
$suiteRoot = Join-Path ([IO.Path]::GetTempPath()) ('hv-config-test-' + [guid]::NewGuid().ToString('N'))
$fixture = Join-Path $suiteRoot 'interactive-deployment'
New-Item -ItemType Directory -Path $fixture -Force | Out-Null
foreach ($name in 'Start-Deployment.ps1', 'shared', 'checkpoints', 'host') {
    Copy-Item -LiteralPath (Join-Path $sourceRoot $name) -Destination $fixture -Recurse
}
$v2Fixture = Join-Path $suiteRoot 'interactive-deployment-v2'
New-Item -ItemType Directory -Path $v2Fixture -Force | Out-Null
Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $sourceRoot) 'interactive-deployment-v2\Start-Deployment.ps1') -Destination $v2Fixture
. "$fixture\shared\Common.ps1"
$global:HyperVTest = @{ passed = 0; failed = 0 }

function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($failure -and $failure -match $Pattern) "Expected '$Pattern'; received '$failure'."
}
function Read-Host([string]$Prompt) {
    if (-not $global:HyperVTest.answers.Count) { throw "Unexpected prompt: $Prompt" }
    $answer = $global:HyperVTest.answers.Dequeue()
    if ($answer -eq 'RESTART' -and $global:HyperVTest.raceGuest) { $global:HyperVTest.guests = @('new-guest') }
    return $answer
}
function Test-Path {
    param([string]$LiteralPath, [string]$PathType)
    if ($LiteralPath -like 'F:\*') { return $global:HyperVTest.files.ContainsKey($LiteralPath) }
    if ($LiteralPath -like 'HKLM:\*') { return $global:HyperVTest.unrelatedReboot }
    if ($PathType) { return (Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath -PathType $PathType) }
    return (Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath)
}
function Get-Content {
    param([string]$LiteralPath, [switch]$Raw)
    if ($LiteralPath -like 'F:\*') { return $global:HyperVTest.files[$LiteralPath] }
    return (Microsoft.PowerShell.Management\Get-Content -LiteralPath $LiteralPath -Raw:$Raw)
}
function Set-Content {
    param([string]$LiteralPath, [string]$Encoding, [string]$Value)
    Assert ($LiteralPath -eq 'F:\Build\hyperv-install.json') 'Unexpected host file write.'
    $global:HyperVTest.files[$LiteralPath] = $Value
    $global:HyperVTest.mutations.Add('marker')
}
function New-Item {
    param([string]$ItemType, [string[]]$Path, [switch]$Force)
    if ($Path[0] -like 'F:\*') {
        foreach ($p in $Path) {
            Assert ($p -in 'F:\VMs', 'F:\ISO', 'F:\Build') 'Unexpected directory creation.'
            $global:HyperVTest.files[$p] = $true
        }
        $global:HyperVTest.mutations.Add('directories')
        return
    }
    Microsoft.PowerShell.Management\New-Item -ItemType $ItemType -Path $Path -Force:$Force
}
function Get-Disk { return $global:HyperVTest.disks }
function Get-Volume { return $global:HyperVTest.volumes }
function Get-PSDrive { param([string]$PSProvider); return @(@{ Name = 'C' }) }
function Get-Partition { param([int]$DiskNumber); return @(@{ DriveLetter = 'F'; Type = 'Basic' }) }
function Set-Disk {
    param([int]$Number, $IsOffline, $IsReadOnly)
    Assert ($Number -eq 1) 'Attempted to change the OS disk.'
    if ($null -ne $IsOffline) { $global:HyperVTest.disks[1].IsOffline = $IsOffline }
    if ($null -ne $IsReadOnly) { $global:HyperVTest.disks[1].IsReadOnly = $IsReadOnly }
    $global:HyperVTest.mutations.Add('online-data-disk')
}
function Initialize-Disk {
    param([int]$Number, [string]$PartitionStyle, [switch]$PassThru)
    Assert ($Number -eq 1 -and $global:HyperVTest.disks[1].PartitionStyle -eq 'RAW') 'Attempted to initialize the wrong or formatted disk.'
    $global:HyperVTest.disks[1].PartitionStyle = $PartitionStyle
    $global:HyperVTest.mutations.Add('initialize')
    return $global:HyperVTest.disks[1]
}
function New-Partition {
    param([Parameter(ValueFromPipeline = $true)]$InputObject, [string]$DriveLetter, [switch]$UseMaximumSize)
    process {
        Assert ($InputObject.Number -eq 1 -and $DriveLetter -eq 'F') 'Unexpected partition target.'
        return @{ DiskNumber = 1 }
    }
}
function Format-Volume {
    param([Parameter(ValueFromPipeline = $true)]$InputObject, [string]$FileSystem, [string]$NewFileSystemLabel, [bool]$Confirm)
    process {
        Assert ($InputObject.DiskNumber -eq 1 -and $FileSystem -eq 'NTFS' -and $NewFileSystemLabel -eq 'HyperV') 'Unexpected format operation.'
        $global:HyperVTest.volumes = @(@{ DriveLetter = 'F'; FileSystem = $FileSystem; FileSystemLabel = $NewFileSystemLabel })
        $global:HyperVTest.mutations.Add('format')
    }
}
function Get-WindowsFeature { param([string]$Name); return @{ Installed = $global:HyperVTest.installed } }
function Install-WindowsFeature {
    param([string]$Name, [switch]$IncludeManagementTools)
    Assert ($Name -eq 'Hyper-V' -and $IncludeManagementTools) 'Wrong feature installation.'
    $global:HyperVTest.mutations.Add('install')
    $global:HyperVTest.installed = -not $global:HyperVTest.installFails
    return @{ Success = $global:HyperVTest.installed; ExitCode = 'TestFailure'; RestartNeeded = 'Yes' }
}
function Get-CimInstance {
    param([string]$ClassName)
    if ($ClassName -eq 'Win32_OperatingSystem') { return @{ LastBootUpTime = $global:HyperVTest.boot } }
    Assert ($ClassName -eq 'Win32_ComputerSystem') 'Unexpected CIM query.'
    return @{ HypervisorPresent = $true }
}
function Get-Service { if ($global:HyperVTest.installed) { return @{ Name = 'vmms'; Status = $global:HyperVTest.service } } }
function Get-VM { return $global:HyperVTest.guests }
function Get-VMHost { return $global:HyperVTest.settings }
function Set-VMHost {
    param([string]$VirtualHardDiskPath, [string]$VirtualMachinePath, [bool]$EnableEnhancedSessionMode)
    $global:HyperVTest.settings = @{ VirtualHardDiskPath = $VirtualHardDiskPath; VirtualMachinePath = $VirtualMachinePath; EnableEnhancedSessionMode = $EnableEnhancedSessionMode }
    $global:HyperVTest.mutations.Add('vm-settings')
}
function Get-VMSwitch { return $global:HyperVTest.switches }
function New-VMSwitch {
    param([string]$Name, [string]$SwitchType)
    Assert ($Name -eq 'VmNAT' -and $SwitchType -eq 'Internal') 'Attempted external switch creation.'
    $global:HyperVTest.switches = @(@{ Name = $Name; SwitchType = $SwitchType })
    $global:HyperVTest.mutations.Add('switch')
}
function Get-NetNat { return $global:HyperVTest.nats }
function New-NetNat {
    param([string]$Name, [string]$InternalIPInterfaceAddressPrefix)
    $global:HyperVTest.nats = @(@{ Name = $Name; InternalIPInterfaceAddressPrefix = $InternalIPInterfaceAddressPrefix })
    $global:HyperVTest.mutations.Add('nat')
}
function Get-NetAdapter { if ($global:HyperVTest.switches.Count) { return @{ Name = 'vEthernet (VmNAT)'; ifIndex = 51 } } }
function Get-NetIPAddress { param([string]$AddressFamily); return $global:HyperVTest.addresses }
function New-NetIPAddress {
    param([int]$InterfaceIndex, [string]$IPAddress, [int]$PrefixLength)
    Assert ($InterfaceIndex -eq 51 -and $IPAddress -eq '192.168.100.1' -and $PrefixLength -eq 24) 'Attempted to change the Azure NIC.'
    $global:HyperVTest.addresses += @{ InterfaceIndex = $InterfaceIndex; InterfaceAlias = 'vEthernet (VmNAT)'; IPAddress = $IPAddress; PrefixLength = $PrefixLength }
    $global:HyperVTest.mutations.Add('ip')
}
function Get-NetRoute { param([string]$AddressFamily); return @{ InterfaceIndex = 4; DestinationPrefix = '0.0.0.0/0' } }
function Start-Sleep { param([int]$Seconds); $global:HyperVTest.sleeps++ }
function az {
    $a = @($args)
    $global:LASTEXITCODE = 0
    Assert ($a -contains '--subscription') 'Missing explicit subscription.'
    $global:HyperVTest.calls.Add(($a -join ' '))
    $result = switch ($a[0..1] -join ' ') {
        'account show' { @{ id = $global:HyperVTest.configuration.subscriptionId; state = 'Enabled' }; break }
        'rest --method' { @(@{ name = 'southeastasia' }); break }
        'resource show' {
            $id = $a[[Array]::IndexOf($a, '--ids') + 1]
            Assert ($global:HyperVTest.resources.ContainsKey($id)) 'Unexpected Azure resource read.'
            $resource = @{} + $global:HyperVTest.resources[$id]
            if ($id -eq $global:HyperVTest.vmId) {
                $resource.properties = @{} + $resource.properties
                $resource.properties.Remove('securityProfile')
            }
            $resource; break
        }
        'vm show' {
            $id = $a[[Array]::IndexOf($a, '--ids') + 1]
            Assert ($id -eq $global:HyperVTest.vmId) 'Unexpected VM ID.'
            $resource = $global:HyperVTest.resources[$id]
            $flat = @{} + $resource.properties
            foreach ($key in 'id', 'location', 'tags') { $flat[$key] = $resource[$key] }
            $flat; break
        }
        'vm get-instance-view' {
            if ($global:HyperVTest.mutations -contains 'restart' -and $global:HyperVTest.delayedAgentChecks -gt 0) {
                $global:HyperVTest.delayedAgentChecks--
                return '{"statuses":[{"code":"PowerState/running"}],"vmAgent":{"statuses":[{"code":"ProvisioningState/Updating"}]}}'
            }
            @{ statuses = @(@{ code = 'PowerState/running' }); vmAgent = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }) } }; break
        }
        'vm restart' {
            $global:HyperVTest.mutations.Add('restart')
            if (-not $global:HyperVTest.unchangedBoot) { $global:HyperVTest.boot = $global:HyperVTest.boot.AddMinutes(2) }
            $global:HyperVTest.service = 'Running'
            return ''
        }
        'vm run-command' {
            if ($global:HyperVTest.malformedResponse) { return '{"value":[]}' }
            $index = [Array]::IndexOf($a, '--parameters')
            $expected = $a[$index + 1].Substring('ExpectedComputerName='.Length)
            $phase = $a[$index + 2].Substring('Phase='.Length)
            $script = $a[[Array]::IndexOf($a, '--scripts') + 1].Substring(1)
            $originalName = $env:COMPUTERNAME
            $lines = New-Object 'System.Collections.Generic.List[string]'
            $code = 'ProvisioningState/succeeded'
            try {
                $env:COMPUTERNAME = 'vm-demo'
                & $script -ExpectedComputerName $expected -Phase $phase | ForEach-Object { $lines.Add([string]$_) }
            }
            catch { $code = 'ProvisioningState/failed' }
            finally { $env:COMPUTERNAME = $originalName }
            @{ value = @(@{ code = $code; message = "[stdout]`n$($lines -join "`n")`n[stderr]" }) }; break
        }
        default { throw "Unmocked Azure command: $a" }
    }
    return (ConvertTo-Json -InputObject $result -Depth 20 -Compress)
}
function Reset-Mocks {
    $global:HyperVTest.configuration = [ordered]@{
        subscriptionId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'; resourceGroup = 'rg-offline'
        region = 'southeastasia'; resourcePrefix = 'demo'; hostVmSize = 'Standard_E8s_v6'
    }
    $scope = '/subscriptions/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/resourceGroups/rg-offline'
    $vmId = "$scope/providers/Microsoft.Compute/virtualMachines/vm-demo"
    $diskId = "$scope/providers/Microsoft.Compute/disks/disk-demo-data"
    $global:HyperVTest.base = Join-Path $fixture '.local\aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\rg-offline\demo'
    $global:HyperVTest.hostPath = Join-Path $global:HyperVTest.base 'host\state.json'
    $global:HyperVTest.statePath = Join-Path $global:HyperVTest.base 'hyperv\state.json'
    $global:HyperVTest.vmId = $vmId
    $global:HyperVTest.diskId = $diskId
    Write-DeploymentJson -Path $global:HyperVTest.hostPath -Value @{
        checkpoint = '02-HyperVHost'; status = 'Completed'; configuration = $global:HyperVTest.configuration
        outputs = @{ vmId = $vmId; dataDiskId = $diskId }
    }
    Write-DeploymentJson -Path (Join-Path $fixture 'deployment.json') -Value $global:HyperVTest.configuration
    $tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo'; Workload = 'ArcMonitor'; Environment = 'Lab' }
    $global:HyperVTest.resources = @{
        $vmId = @{
            id = $vmId; location = 'southeastasia'; tags = $tags
            properties = @{
                provisioningState = 'Succeeded'; hardwareProfile = @{ vmSize = 'Standard_E8s_v6' }; securityProfile = @{ securityType = 'Standard' }
                osProfile = @{ computerName = 'vm-demo'; windowsConfiguration = @{ provisionVMAgent = $true } }
                storageProfile = @{ dataDisks = @(@{ lun = 0; managedDisk = @{ id = $diskId } }) }
            }
        }
        $diskId = @{ id = $diskId; location = 'southeastasia'; tags = $tags; managedBy = $vmId; properties = @{ provisioningState = 'Succeeded'; diskSizeGB = 512 } }
    }
    $global:HyperVTest.disks = @(
        [pscustomobject]@{ Number = 0; IsBoot = $true; IsSystem = $true; Size = 128GB; PartitionStyle = 'GPT' }
        [pscustomobject]@{ Number = 1; IsBoot = $false; IsSystem = $false; Size = 512GB; PartitionStyle = 'RAW'; IsOffline = $false; IsReadOnly = $false }
    )
    $global:HyperVTest.volumes = @()
    $global:HyperVTest.files = @{}
    $global:HyperVTest.boot = [datetime]::SpecifyKind([datetime]'2026-12-08T02:00:00', [DateTimeKind]::Utc)
    $global:HyperVTest.installed = $false
    $global:HyperVTest.service = 'Stopped'
    $global:HyperVTest.guests = @()
    $global:HyperVTest.settings = @{}
    $global:HyperVTest.switches = @()
    $global:HyperVTest.nats = @()
    $global:HyperVTest.addresses = @(@{ InterfaceIndex = 4; InterfaceAlias = 'Ethernet'; IPAddress = '10.50.1.4'; PrefixLength = 24 })
    foreach ($flag in 'installFails', 'unrelatedReboot', 'raceGuest', 'malformedResponse') { $global:HyperVTest[$flag] = $false }
    $global:HyperVTest.calls = New-Object 'System.Collections.Generic.List[string]'
    $global:HyperVTest.mutations = New-Object 'System.Collections.Generic.List[string]'
    $global:HyperVTest.answers = New-Object 'System.Collections.Generic.Queue[string]'
    $global:HyperVTest.sleeps = 0
    $global:HyperVTest.delayedAgentChecks = 0
    $global:HyperVTest.unchangedBoot = $false
}
function Invoke-Checkpoint { & "$fixture\checkpoints\03-ConfigureHyperV.ps1" -Configuration $global:HyperVTest.configuration }
function Invoke-V2HyperV {
    $local = Join-Path $v2Fixture '.local\aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\rg-offline\demo'
    $global:HyperVTest.v2StatePath = Join-Path $local 'hyperv\state.json'
    Write-DeploymentJson -Path (Join-Path $local 'host\state.json') -Value @{
        checkpoint = '02-HyperVHost'; status = 'Completed'; configuration = $global:HyperVTest.configuration
        outputs = @{ vmId = $global:HyperVTest.vmId; dataDiskId = $global:HyperVTest.diskId }
    }
    Write-DeploymentJson -Path (Join-Path $v2Fixture 'deployment.json') -Value $global:HyperVTest.configuration
    & "$v2Fixture\Start-Deployment.ps1" -Step 2
}
function Prepare-And-Reboot {
    $global:HyperVTest.answers.Enqueue('PREPARE'); $global:HyperVTest.answers.Enqueue('RESTART')
    Invoke-Checkpoint
}
function Test([string]$Name, [scriptblock]$Action) {
    Reset-Mocks
    try { & $Action; $global:HyperVTest.passed++; Write-Host "PASS $Name" }
    catch { $global:HyperVTest.failed++; Write-Host "FAIL $Name : $($_.Exception.Message)" -ForegroundColor Red }
}
try {
    Test 'V2 client setup reuses saved settings and continues after an approved reboot' {
        $global:HyperVTest.delayedAgentChecks = 2
        foreach ($answer in 'PREPARE', 'RESTART', 'CONFIGURE') { $global:HyperVTest.answers.Enqueue($answer) }
        Invoke-V2HyperV
        $state = Get-Content -LiteralPath $global:HyperVTest.v2StatePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Completed') 'Client setup did not continue after reboot.'
        Assert ($global:HyperVTest.sleeps -eq 2) 'Client did not wait for VM agent readiness.'
        Assert (@($global:HyperVTest.mutations | Where-Object { $_ -eq 'restart' }).Count -eq 1) 'Unexpected number of restarts.'
        Assert (-not (Test-Path -LiteralPath $global:HyperVTest.statePath)) 'V2 changed v1 Hyper-V state.'
        $count = $global:HyperVTest.mutations.Count
        $global:HyperVTest.guests = @('existing-guest')
        Invoke-V2HyperV
        Assert ($global:HyperVTest.mutations.Count -eq $count) 'Completed client rerun mutated a live host.'
    }
    Test 'V2 client can pause before reboot without waiting or restarting' {
        $global:HyperVTest.answers.Enqueue('PREPARE'); $global:HyperVTest.answers.Enqueue('')
        Invoke-V2HyperV
        $state = Get-Content -LiteralPath $global:HyperVTest.v2StatePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'RebootRequired') 'Paused client reported completion.'
        Assert ($global:HyperVTest.mutations -notcontains 'restart' -and $global:HyperVTest.sleeps -eq 0) 'Paused client restarted or waited.'
    }
    Test 'V2 client never accepts the old boot as post-restart readiness' {
        $global:HyperVTest.unchangedBoot = $true
        $global:HyperVTest.answers.Enqueue('PREPARE'); $global:HyperVTest.answers.Enqueue('RESTART')
        Assert-Throws { Invoke-V2HyperV } 'readiness did not complete within 60 checks'
        $state = Get-Content -LiteralPath $global:HyperVTest.v2StatePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed' -and $global:HyperVTest.sleeps -eq 59) 'Readiness timeout was not bounded or persisted.'
        Assert ($global:HyperVTest.mutations -notcontains 'switch') 'Timed-out client configured networking.'
    }
    Test 'Checkpoint 3 dispatches without a VM-size prompt and cancellation does not mutate the host' {
        foreach ($answer in '', '', '', '', '') { $global:HyperVTest.answers.Enqueue($answer) }
        & "$fixture\Start-Deployment.ps1" -Checkpoint 3 -ConfigurationPath (Join-Path $fixture 'deployment.json')
        $state = Get-Content -LiteralPath $global:HyperVTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Cancelled' -and $global:HyperVTest.mutations.Count -eq 0) 'Cancellation changed host state.'
    }
    Test 'Missing checkpoint 2 and mismatched resource IDs stop before Azure access' {
        Remove-Item -LiteralPath $global:HyperVTest.hostPath
        Assert-Throws { Invoke-Checkpoint } 'state is missing'
        Assert ($global:HyperVTest.calls.Count -eq 0) 'Missing prerequisite contacted Azure.'
        Write-DeploymentJson -Path $global:HyperVTest.hostPath -Value @{
            checkpoint = '02-HyperVHost'; status = 'Completed'; configuration = $global:HyperVTest.configuration; outputs = @{ vmId = '/outside' }
        }
        Assert-Throws { Invoke-Checkpoint } 'resource IDs do not match'
    }
    Test 'Live data-disk drift stops before submitting any guest commands' {
        $global:HyperVTest.resources[$global:HyperVTest.diskId].managedBy = '/outside'
        Assert-Throws { Invoke-Checkpoint } 'attached data-disk configuration'
        Assert (@($global:HyperVTest.calls | Where-Object { $_ -like 'vm run-command*' }).Count -eq 0) 'Disk drift submitted guest commands.'
    }
    Test 'VM-specific security read still rejects missing or non-Standard security before guest commands' {
        $security = $global:HyperVTest.resources[$global:HyperVTest.vmId].properties.securityProfile
        $security.Remove('securityType')
        Assert-Throws { Invoke-Checkpoint } 'configuration differs'
        $security.securityType = 'TrustedLaunch'
        Assert-Throws { Invoke-Checkpoint } 'configuration differs'
        Assert (@($global:HyperVTest.calls | Where-Object { $_ -like 'vm run-command*' }).Count -eq 0) 'Unverified security submitted guest commands.'
    }
    Test 'Prepare formats only the blank data disk and can pause safely before reboot' {
        $global:HyperVTest.disks[1].IsOffline = $true
        $global:HyperVTest.answers.Enqueue('PREPARE'); $global:HyperVTest.answers.Enqueue('')
        Invoke-Checkpoint
        $state = Get-Content -LiteralPath $global:HyperVTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'RebootRequired' -and $state.hostStatus.initialBuildRebootPending) 'Preparation falsely completed or lost reboot requirement.'
        Assert ($global:HyperVTest.mutations -contains 'format' -and $global:HyperVTest.mutations -notcontains 'restart') 'Preparation did not honor reboot gate.'
        $count = $global:HyperVTest.mutations.Count
        $global:HyperVTest.answers.Enqueue('')
        Invoke-Checkpoint
        Assert ($global:HyperVTest.mutations.Count -eq $count) 'Paused rerun reformatted or reinstalled.'
    }
    Test 'Approved reboot resumes networking and a completed rerun is read-only even with guests' {
        Prepare-And-Reboot
        $state = Get-Content -LiteralPath $global:HyperVTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'RebootRequired') 'Restart was incorrectly reported as verified completion.'
        $global:HyperVTest.answers.Enqueue('CONFIGURE')
        Invoke-Checkpoint
        $state = Get-Content -LiteralPath $global:HyperVTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Completed' -and $state.outputs.guestGateway -eq '192.168.100.1') 'Reboot/resume did not verify configuration.'
        Assert (@($global:HyperVTest.mutations | Where-Object { $_ -eq 'format' }).Count -eq 1) 'Data disk was formatted more than once.'
        $count = $global:HyperVTest.mutations.Count
        $global:HyperVTest.guests = @('existing-guest')
        Invoke-Checkpoint
        Assert ($global:HyperVTest.mutations.Count -eq $count) 'Completed rerun mutated a live host.'
    }
    Test 'Wrong computer name and unexpected disk layouts fail before mutation' {
        Assert-Throws { & "$fixture\host\Configure-HyperV.ps1" -ExpectedComputerName 'not-this-computer' -Phase Prepare } 'intended Hyper-V host'
        $global:HyperVTest.disks += [pscustomobject]@{ Number = 2; Size = 512GB; IsBoot = $false; IsSystem = $false }
        Assert-Throws { Invoke-Checkpoint } 'exactly one non-boot/non-system'
        Assert ($global:HyperVTest.mutations.Count -eq 0) 'Unsafe disk layout changed the host.'
    }
    Test 'An already installed host with a valid lab disk can configure missing directories without formatting' {
        $global:HyperVTest.installed = $true
        $global:HyperVTest.service = 'Running'
        $global:HyperVTest.disks[1].PartitionStyle = 'GPT'
        $global:HyperVTest.volumes = @(@{ DriveLetter = 'F'; FileSystem = 'NTFS'; FileSystemLabel = 'HyperV' })
        $global:HyperVTest.answers.Enqueue('CONFIGURE')
        Invoke-Checkpoint
        $state = Get-Content -LiteralPath $global:HyperVTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Completed') 'Existing role and disk could not be configured.'
        Assert ($global:HyperVTest.mutations -notcontains 'format' -and $global:HyperVTest.mutations -notcontains 'install' -and $global:HyperVTest.mutations -notcontains 'restart') 'Existing host was reformatted, reinstalled or restarted.'
    }
    Test 'An occupied F drive and an existing non-lab volume are never reformatted' {
        $global:HyperVTest.volumes = @(@{ DriveLetter = 'F'; FileSystem = 'NTFS'; FileSystemLabel = 'CustomerData' })
        Assert-Throws { Invoke-Checkpoint } 'F: is already in use'
        $global:HyperVTest.disks[1].PartitionStyle = 'GPT'
        Assert-Throws { Invoke-Checkpoint } 'No reformat'
        Assert ($global:HyperVTest.mutations.Count -eq 0) 'Existing volume was changed.'
    }
    Test 'Feature-install failure propagates and never restarts the host' {
        $global:HyperVTest.installFails = $true
        $global:HyperVTest.answers.Enqueue('PREPARE')
        Assert-Throws { Invoke-Checkpoint } 'Hyper-V installation failed'
        $state = Get-Content -LiteralPath $global:HyperVTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed' -and $global:HyperVTest.mutations -notcontains 'restart') 'Failed install was restarted or reported as success.'
    }
    Test 'Unrelated pending reboots are not treated as initial-build approval' {
        $global:HyperVTest.unrelatedReboot = $true
        Assert-Throws { Invoke-Checkpoint } 'Only this checkpoint'
        Assert ($global:HyperVTest.mutations.Count -eq 0) 'Unrelated pending reboot changed the host.'
    }
    Test 'A guest appearing during reboot approval prevents restart' {
        $global:HyperVTest.answers.Enqueue('PREPARE'); $global:HyperVTest.answers.Enqueue('')
        Invoke-Checkpoint
        $global:HyperVTest.service = 'Running'
        $global:HyperVTest.raceGuest = $true
        $global:HyperVTest.answers.Enqueue('RESTART')
        Assert-Throws { Invoke-Checkpoint } 'Host changed while awaiting'
        Assert ($global:HyperVTest.mutations -notcontains 'restart') 'Guest race restarted the host.'
    }
    Test 'Existing incompatible switch and NAT fail without replacement' {
        Prepare-And-Reboot
        $count = $global:HyperVTest.mutations.Count
        $global:HyperVTest.switches = @(@{ Name = 'VmNAT'; SwitchType = 'External' })
        Assert-Throws { Invoke-Checkpoint } 'expected internal switch'
        $global:HyperVTest.switches = @()
        $global:HyperVTest.nats = @(@{ Name = 'OtherNAT'; InternalIPInterfaceAddressPrefix = '172.20.0.0/24' })
        Assert-Throws { Invoke-Checkpoint } 'incompatible Windows NAT'
        Assert ($global:HyperVTest.mutations.Count -eq $count) 'Conflicting network was changed.'
    }
    Test 'Initial-build configuration refuses to modify a host with existing guests' {
        Prepare-And-Reboot
        $global:HyperVTest.guests = @('existing-guest')
        $global:HyperVTest.answers.Enqueue('CONFIGURE')
        $count = $global:HyperVTest.mutations.Count
        Assert-Throws { Invoke-Checkpoint } 'Nested guests already exist'
        Assert ($global:HyperVTest.mutations.Count -eq $count) 'Live host was changed.'
    }
    Test 'Partial networking can resume, but unexpected IP addresses are never removed' {
        Prepare-And-Reboot
        $global:HyperVTest.switches = @(@{ Name = 'VmNAT'; SwitchType = 'Internal' })
        $global:HyperVTest.addresses += @{ InterfaceIndex = 51; InterfaceAlias = 'vEthernet (VmNAT)'; IPAddress = '172.20.1.1'; PrefixLength = 24 }
        $count = $global:HyperVTest.mutations.Count
        Assert-Throws { Invoke-Checkpoint } 'unexpected IPv4 address or gateway'
        Assert ($global:HyperVTest.mutations.Count -eq $count) 'Unexpected address was changed.'
        $global:HyperVTest.addresses = @($global:HyperVTest.addresses | Where-Object InterfaceIndex -ne 51)
        $global:HyperVTest.answers.Enqueue('CONFIGURE')
        Invoke-Checkpoint
        Assert ($global:HyperVTest.mutations -notcontains 'switch') 'Existing internal switch was recreated.'
        $state = Get-Content -LiteralPath $global:HyperVTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Completed') 'Partial network did not resume.'
    }
    Test 'Missing structured Run Command output is never accepted as success' {
        $global:HyperVTest.malformedResponse = $true
        Assert-Throws { Invoke-Checkpoint } 'no unique structured result'
        $state = Get-Content -LiteralPath $global:HyperVTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed') 'Unverified output reported success.'
    }
}
finally {
    Remove-Item -LiteralPath $suiteRoot -Recurse -Force
}
Write-Host "OFFLINE ONLY: $($global:HyperVTest.passed) passed; $($global:HyperVTest.failed) failed. No Azure or host changes occurred."
$failed = $global:HyperVTest.failed
Remove-Variable -Name HyperVTest -Scope Global
if ($failed) { throw "$failed Hyper-V checkpoint test(s) failed." }
