# OFFLINE ONLY. Azure, storage, media, Hyper-V and prompts are mocked.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('hv-rhel-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture -Force | Out-Null
foreach ($name in 'Start-Deployment.ps1', 'shared', 'checkpoints', 'host') {
    Copy-Item -LiteralPath (Join-Path $root $name) -Destination $fixture -Recurse
}
. "$fixture\shared\Common.ps1"
$global:RhelTest = @{ passed = 0; failed = 0 }

function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($failure -and $failure -match $Pattern) "Expected '$Pattern'; received '$failure'."
}
function Read-Host([string]$Prompt) {
    Assert ($global:RhelTest.answers.Count -gt 0) "Unexpected prompt: $Prompt"
    return $global:RhelTest.answers.Dequeue()
}
function Test-Path {
    param([string]$LiteralPath, [string]$PathType)
    if ($LiteralPath -eq 'F:\VMs\RHEL94-GUEST.vhdx') { return $global:RhelTest.orphan }
    if ($LiteralPath -like 'F:\*' -or $LiteralPath -like 'J:\*') { return $LiteralPath -in $global:RhelTest.files }
    if ($PathType) { return (Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath -PathType $PathType) }
    return (Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath)
}
function Get-Content {
    param([string]$LiteralPath, [switch]$Raw)
    if ($LiteralPath -eq 'J:\.treeinfo') { return $global:RhelTest.tree }
    return (Microsoft.PowerShell.Management\Get-Content -LiteralPath $LiteralPath -Raw:$Raw)
}
function Join-Path {
    param([string]$Path, [string]$ChildPath)
    if ($Path -eq 'J:\') { return "J:\$ChildPath" }
    return (Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath)
}
function Get-WindowsFeature { param([string]$Name); return @{ Installed = $true } }
function Get-Service { param([string]$Name); return @{ Status = 'Running' } }
function Get-Volume {
    param([string]$DriveLetter, [Parameter(ValueFromPipeline = $true)]$InputObject)
    process {
        if ($DriveLetter -eq 'F') { return @{ FileSystem = 'NTFS'; FileSystemLabel = 'HyperV'; SizeRemaining = $global:RhelTest.freeDisk } }
        Assert ($null -ne $InputObject) 'Unexpected volume query.'
        return @{ DriveLetter = 'J' }
    }
}
function Get-VMSwitch { return @{ Name = 'VmNAT'; SwitchType = 'Internal' } }
function Get-NetNat { return @{ Name = 'LocalNAT'; InternalIPInterfaceAddressPrefix = '192.168.100.0/24' } }
function Get-NetIPAddress { param([string]$AddressFamily); return @{ InterfaceAlias = 'vEthernet (VmNAT)'; IPAddress = '192.168.100.1'; PrefixLength = 24 } }
function Get-VM {
    param([string]$Name)
    if ($global:RhelTest.exists) { return $global:RhelTest.vm }
}
function Get-VMHardDiskDrive { param([string]$VMName); return @{ Path = 'F:\VMs\RHEL94-GUEST.vhdx' } }
function Get-VMNetworkAdapter {
    param([string]$VMName, [Parameter(ValueFromPipeline = $true)]$VM)
    process { if ($VMName -or $VM) { return @{ SwitchName = 'VmNAT'; IPAddresses = @('192.168.100.14') } } }
}
function Get-VHD { param([string]$Path); return @{ Size = 127GB; VhdType = 'Dynamic' } }
function Get-VMSnapshot { param([string]$VMName); return @() }
function Get-VMDvdDrive { param([string]$VMName); return $global:RhelTest.dvds }
function Get-VMFirmware { param([string]$VMName); return $global:RhelTest.firmware }
function Get-CimInstance { param([string]$ClassName); return @{ FreePhysicalMemory = ($global:RhelTest.freeMemory / 1KB) } }
function Test-Connection { param([string]$ComputerName, [int]$Count, [switch]$Quiet); return $global:RhelTest.ipOccupied }
function Get-DiskImage { param([string]$ImagePath); return @{ Attached = $global:RhelTest.mounted } }
function Mount-DiskImage {
    param([string]$ImagePath, [string]$StorageType, [switch]$PassThru)
    Assert ($ImagePath -eq 'F:\ISO\rhel-9.4-x86_64-dvd.iso' -and $StorageType -eq 'ISO') 'Unexpected media mounted.'
    $global:RhelTest.mounts++
    return @{ ImagePath = $ImagePath }
}
function Dismount-DiskImage { param([string]$ImagePath); $global:RhelTest.dismounts++ }
function New-VM {
    param([string]$Name, [int]$Generation, [long]$MemoryStartupBytes, [string]$NewVHDPath, [long]$NewVHDSizeBytes, [string]$SwitchName, [string]$Path)
    Assert ($Name -eq 'RHEL94-GUEST' -and $Generation -eq 2 -and $MemoryStartupBytes -eq 8GB -and
        $NewVHDPath -eq 'F:\VMs\RHEL94-GUEST.vhdx' -and $NewVHDSizeBytes -eq 127GB -and $SwitchName -eq 'VmNAT' -and $Path -eq 'F:\VMs') 'Incorrect RHEL VM creation plan.'
    Assert (-not $global:RhelTest.exists) 'Existing RHEL VM was recreated.'
    $global:RhelTest.exists = $true
    $global:RhelTest.mutations.Add('create')
    return $global:RhelTest.vm
}
function Set-VM {
    param([string]$Name, [int]$ProcessorCount, [switch]$StaticMemory, [bool]$AutomaticCheckpointsEnabled, [string]$AutomaticStartAction, [int]$AutomaticStartDelay, [string]$AutomaticStopAction)
    Assert ($Name -eq 'RHEL94-GUEST' -and $ProcessorCount -eq 4 -and $StaticMemory -and -not $AutomaticCheckpointsEnabled -and
        $AutomaticStartAction -eq 'Start' -and $AutomaticStartDelay -eq 30 -and $AutomaticStopAction -eq 'Save') 'Incorrect guest lifecycle plan.'
    $global:RhelTest.mutations.Add('configure')
}
function Add-VMDvdDrive {
    param([string]$VMName, [string]$Path)
    Assert ($VMName -eq 'RHEL94-GUEST' -and $Path -eq 'F:\ISO\rhel-9.4-x86_64-dvd.iso') 'Wrong guest media attachment.'
    $global:RhelTest.dvds = @(@{ Path = $Path })
    $global:RhelTest.mutations.Add('dvd')
}
function Set-VMFirmware {
    param([string]$VMName, [string]$EnableSecureBoot, [string]$SecureBootTemplate, $FirstBootDevice)
    Assert ($VMName -eq 'RHEL94-GUEST' -and $EnableSecureBoot -eq 'On' -and $SecureBootTemplate -eq 'MicrosoftUEFICertificateAuthority' -and
        $FirstBootDevice.Path -eq 'F:\ISO\rhel-9.4-x86_64-dvd.iso') 'Incorrect RHEL Secure Boot / boot media.'
    $global:RhelTest.mutations.Add('firmware')
}
function Start-VM {
    param([string]$Name)
    Assert ($Name -eq 'RHEL94-GUEST') 'Wrong guest start.'
    $global:RhelTest.vm.State = 'Running'
    $global:RhelTest.mutations.Add('start')
}
function az {
    $a = @($args)
    $global:LASTEXITCODE = 0
    Assert ($a -contains '--subscription') 'Missing explicit subscription.'
    Assert ($a[[Array]::IndexOf($a, '--subscription') + 1] -eq $global:RhelTest.configuration.subscriptionId) 'Wrong subscription.'
    Assert (@($a | Where-Object { $_ -match '&' }).Count -eq 0) 'Unsafe REST query separator.'
    $global:RhelTest.calls.Add(($a -join ' '))
    $result = switch ($a[0..1] -join ' ') {
        'account show' { @{ id = $global:RhelTest.configuration.subscriptionId; state = 'Enabled' }; break }
        'vm show' { $global:RhelTest.azureVm; break }
        'vm get-instance-view' {
            $power = if ($global:RhelTest.stoppedHost) { 'PowerState/deallocated' } else { 'PowerState/running' }
            @{ statuses = @(@{ code = $power }); vmAgent = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }) } }; break
        }
        'rest --method' {
            $url = $a[[Array]::IndexOf($a, '--url') + 1]
            if ($url -like '/subscriptions/*/locations*') { @(@{ name = 'southeastasia' }); break }
            if ($url -like '*/runCommands?api-version=*') {
                if ($global:RhelTest.otherExecution) { @(@{ id = 'other-command' }) } else { @() }
                break
            }
            Assert ($url -eq 'other-command') 'Unexpected command read.'
            return $global:RhelTest.otherExecution
        }
        'vm run-command' {
            Assert ($a[2] -eq 'invoke') 'Unexpected guest invocation.'
            if ($global:RhelTest.badResponse) { return '{"value":[]}' }
            $index = [Array]::IndexOf($a, '--parameters')
            $expected = $a[$index + 1].Substring('ExpectedComputerName='.Length)
            $phase = $a[$index + 2].Substring('Phase='.Length)
            $script = $a[[Array]::IndexOf($a, '--scripts') + 1].Substring(1)
            $savedName = $env:COMPUTERNAME
            $lines = New-Object 'System.Collections.Generic.List[string]'
            $code = 'ProvisioningState/succeeded'
            try {
                $env:COMPUTERNAME = 'vm-demo'
                & $script -ExpectedComputerName $expected -Phase $phase | ForEach-Object { $lines.Add([string]$_) }
            }
            catch { $code = 'ProvisioningState/failed' }
            finally { $env:COMPUTERNAME = $savedName }
            @{ value = @(@{ code = $code; message = "[stdout]`n$($lines -join "`n")`n[stderr]" }) }; break
        }
        default { throw "Unmocked Azure command: $a" }
    }
    return (ConvertTo-Json -InputObject $result -Depth 20 -Compress)
}
function Reset-Mocks {
    $c = [ordered]@{
        subscriptionId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'; resourceGroup = 'rg-offline'
        region = 'southeastasia'; resourcePrefix = 'demo'; hostVmSize = 'Standard_E8s_v6'
    }
    $global:RhelTest.configuration = $c
    $vmId = '/subscriptions/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/resourceGroups/rg-offline/providers/Microsoft.Compute/virtualMachines/vm-demo'
    $base = Join-Path $fixture '.local\aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\rg-offline\demo'
    $global:RhelTest.statePath = Join-Path $base 'rhel-guest\state.json'
    $global:RhelTest.hyperVPath = Join-Path $base 'hyperv\state.json'
    Write-DeploymentJson -Path $global:RhelTest.hyperVPath -Value @{
        checkpoint = '03-ConfigureHyperV'; status = 'Completed'; configuration = $c
        outputs = @{ vmId = $vmId; switchName = 'VmNAT'; natName = 'LocalNAT'; guestSubnet = '192.168.100.0/24'; vmPath = 'F:\VMs'; isoPath = 'F:\ISO' }
    }
    Write-DeploymentJson -Path (Join-Path $fixture 'deployment.json') -Value $c
    $global:RhelTest.azureVm = @{
        id = $vmId; location = 'southeastasia'; provisioningState = 'Succeeded'
        tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo'; Workload = 'ArcMonitor'; Environment = 'Lab' }
        hardwareProfile = @{ vmSize = 'Standard_E8s_v6' }; securityProfile = @{ securityType = 'Standard' }
        osProfile = @{ computerName = 'vm-demo'; windowsConfiguration = @{ provisionVMAgent = $true } }
    }
    $global:RhelTest.vm = @{
        Name = 'RHEL94-GUEST'; Generation = 2; State = 'Off'; ProcessorCount = 4; MemoryStartup = 8GB
        DynamicMemoryEnabled = $false; AutomaticStartAction = 'Start'; AutomaticStartDelay = 30; AutomaticStopAction = 'Save'; AutomaticCheckpointsEnabled = $false
    }
    $global:RhelTest.firmware = @{ SecureBoot = 'On'; SecureBootTemplate = 'MicrosoftUEFICertificateAuthority' }
    $global:RhelTest.dvds = @()
    $global:RhelTest.files = @('F:\VMs', 'F:\ISO', 'F:\ISO\rhel-9.4-x86_64-dvd.iso',
        'J:\.treeinfo', 'J:\BaseOS\Packages', 'J:\AppStream\Packages', 'J:\EFI\BOOT\BOOTX64.EFI', 'J:\images\install.img')
    $global:RhelTest.tree = "[general]`nfamily = Red Hat Enterprise Linux`nversion = 9.4`narch = x86_64`n[stage2]`nmainimage = images/install.img`n"
    $global:RhelTest.freeDisk = 300GB
    $global:RhelTest.freeMemory = 20GB
    $global:RhelTest.mounts = 0
    $global:RhelTest.dismounts = 0
    $global:RhelTest.otherExecution = ''
    foreach ($flag in 'exists', 'orphan', 'ipOccupied', 'mounted', 'stoppedHost', 'badResponse') { $global:RhelTest[$flag] = $false }
    $global:RhelTest.mutations = New-Object 'System.Collections.Generic.List[string]'
    $global:RhelTest.calls = New-Object 'System.Collections.Generic.List[string]'
    $global:RhelTest.answers = New-Object 'System.Collections.Generic.Queue[string]'
}
function Invoke-Checkpoint { & "$fixture\checkpoints\05-RhelGuest.ps1" -Configuration $global:RhelTest.configuration }
function Test([string]$Name, [scriptblock]$Action) {
    Reset-Mocks
    try { & $Action; $global:RhelTest.passed++; Write-Host "PASS $Name" }
    catch { $global:RhelTest.failed++; Write-Host "FAIL $Name : $($_.Exception.Message)" -ForegroundColor Red }
}
try {
    Test 'Checkpoint 5 dispatches and declining CREATE leaves host and guests unchanged' {
        foreach ($answer in '', '', '', '', '') { $global:RhelTest.answers.Enqueue($answer) }
        & "$fixture\Start-Deployment.ps1" -Checkpoint 5 -ConfigurationPath (Join-Path $fixture 'deployment.json')
        $state = Get-Content -LiteralPath $global:RhelTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Cancelled' -and $global:RhelTest.mutations.Count -eq 0) 'Cancellation changed a guest.'
        Assert ($global:RhelTest.mounts -eq $global:RhelTest.dismounts) 'Inspection left its ISO mounted.'
    }
    Test 'Approved creation uses the documented Linux firmware hardware and DVD but never claims OS completion' {
        $global:RhelTest.answers.Enqueue('CREATE')
        Invoke-Checkpoint
        $state = Get-Content -LiteralPath $global:RhelTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'AwaitingInstallation' -and $state.outputs.created -and -not $state.outputs.installationVerified) 'Guided installer boot was reported as Linux completion.'
        Assert (($global:RhelTest.mutations -join ',') -eq 'create,configure,dvd,firmware,start') 'Unexpected creation lifecycle.'
        Assert ($state.outputs.vmState -eq 'Running' -and $state.outputs.ipv4 -eq '192.168.100.14') 'RHEL output missing.'
    }
    Test 'Existing running or stopped RHEL with ejected DVD is inspected without changes or passwords' {
        $global:RhelTest.exists = $true
        $global:RhelTest.files = @('F:\VMs', 'F:\ISO')
        foreach ($vmState in 'Running', 'Off') {
            $global:RhelTest.vm.State = $vmState
            Invoke-Checkpoint
            $state = Get-Content -LiteralPath $global:RhelTest.statePath -Raw | ConvertFrom-Json
            Assert ($state.status -eq 'AwaitingInstallation' -and $state.outputs.vmState -eq $vmState) 'Existing guest not preserved.'
        }
        Assert ($global:RhelTest.mutations.Count -eq 0 -and $global:RhelTest.mounts -eq 0) 'Existing guest or missing media was changed.'
    }
    Test 'Missing prerequisite state or mismatched outputs block Azure access' {
        Remove-Item -LiteralPath $global:RhelTest.hyperVPath
        Assert-Throws { Invoke-Checkpoint } 'state is missing'
        Assert ($global:RhelTest.calls.Count -eq 0) 'Missing prerequisite contacted Azure.'
        Write-DeploymentJson -Path $global:RhelTest.hyperVPath -Value @{ checkpoint = '03-ConfigureHyperV'; status = 'Completed'; configuration = $global:RhelTest.configuration; outputs = @{ vmId = '/outside' } }
        Assert-Throws { Invoke-Checkpoint } 'outputs differ'
    }
    Test 'Stopped or unowned Azure host and other active builds block guest commands' {
        $global:RhelTest.stoppedHost = $true
        Assert-Throws { Invoke-Checkpoint } 'running with a ready'
        $global:RhelTest.stoppedHost = $false
        $global:RhelTest.azureVm.tags.managedBy = 'someone-else'
        Assert-Throws { Invoke-Checkpoint } 'ownership differs'
        $global:RhelTest.azureVm.tags.managedBy = 'interactive-deployment'
        $global:RhelTest.otherExecution = 'Running'
        Assert-Throws { Invoke-Checkpoint } 'managed command is active'
        Assert (@($global:RhelTest.calls | Where-Object { $_ -like 'vm run-command*' }).Count -eq 0) 'Unsafe host submitted commands.'
    }
    Test 'Missing media and Boot ISO are rejected without VM creation' {
        $global:RhelTest.files = @($global:RhelTest.files | Where-Object { $_ -ne 'F:\ISO\rhel-9.4-x86_64-dvd.iso' })
        Assert-Throws { Invoke-Checkpoint } 'Stage your authorized'
        $global:RhelTest.files += 'F:\ISO\rhel-9.4-x86_64-dvd.iso'
        $global:RhelTest.files = @($global:RhelTest.files | Where-Object { $_ -ne 'J:\BaseOS\Packages' })
        Assert-Throws { Invoke-Checkpoint } 'full Binary DVD'
        Assert ($global:RhelTest.mutations.Count -eq 0 -and $global:RhelTest.mounts -eq $global:RhelTest.dismounts) 'Bad media changed VM or remained mounted.'
    }
    Test 'Wrong RHEL version or architecture and mounted media stop explicitly' {
        foreach ($tree in "[general]`nfamily = Red Hat Enterprise Linux`nversion = 9.5`narch = x86_64`n",
            "[general]`nfamily = Red Hat Enterprise Linux`nversion = 9.4`narch = aarch64`n") {
            $global:RhelTest.tree = $tree
            Assert-Throws { Invoke-Checkpoint } 'not Red Hat Enterprise Linux 9.4 x86_64'
        }
        $mounts = $global:RhelTest.mounts
        $global:RhelTest.mounted = $true
        Assert-Throws { Invoke-Checkpoint } 'already mounted'
        Assert ($global:RhelTest.mounts -eq $mounts -and $global:RhelTest.mounts -eq $global:RhelTest.dismounts) 'An existing mount was detached.'
    }
    Test 'Orphan disk insufficient capacity and IP collisions never create or delete guests' {
        $global:RhelTest.orphan = $true
        Assert-Throws { Invoke-Checkpoint } 'orphan RHEL VHDX'
        $global:RhelTest.orphan = $false
        $global:RhelTest.freeDisk = 149GB
        Assert-Throws { Invoke-Checkpoint } '150 GiB'
        $global:RhelTest.freeDisk = 300GB
        $global:RhelTest.freeMemory = 11GB
        Assert-Throws { Invoke-Checkpoint } '12 GiB'
        $global:RhelTest.freeMemory = 20GB
        $global:RhelTest.ipOccupied = $true
        Assert-Throws { Invoke-Checkpoint } 'IP is already in use'
        Assert ($global:RhelTest.mutations.Count -eq 0) 'Unsafe preflight changed a guest.'
    }
    Test 'Existing hardware or Secure Boot drift cannot be silently corrected' {
        $global:RhelTest.exists = $true
        $global:RhelTest.firmware.SecureBootTemplate = 'MicrosoftWindows'
        Assert-Throws { Invoke-Checkpoint } 'Existing RHEL guest settings differ'
        $global:RhelTest.firmware.SecureBootTemplate = 'MicrosoftUEFICertificateAuthority'
        $global:RhelTest.vm.MemoryStartup = 4GB
        Assert-Throws { Invoke-Checkpoint } 'Existing RHEL guest settings differ'
        Assert ($global:RhelTest.mutations.Count -eq 0) 'Existing guest was reconfigured.'
    }
    Test 'Wrong host and missing structured response fail without a success state' {
        Assert-Throws { & "$fixture\host\New-RhelGuest.ps1" -ExpectedComputerName 'not-this-computer' -Phase Create } 'intended Hyper-V host'
        $global:RhelTest.badResponse = $true
        Assert-Throws { Invoke-Checkpoint } 'no unique structured result'
        $state = Get-Content -LiteralPath $global:RhelTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed') 'Missing result was reported as success.'
    }
}
finally { Remove-Item -LiteralPath $fixture -Recurse -Force }
Write-Host "OFFLINE ONLY: $($global:RhelTest.passed) passed; $($global:RhelTest.failed) failed. No Azure or host changes occurred."
$failed = $global:RhelTest.failed
Remove-Variable -Name RhelTest -Scope Global
if ($failed) { throw "$failed RHEL guest test(s) failed." }
