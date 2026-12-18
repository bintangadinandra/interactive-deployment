[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ExpectedComputerName,
    [Parameter(Mandatory = $true)][ValidateSet('Inspect', 'Prepare', 'Configure', 'Verify')][string]$Phase
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$markerPath = 'F:\Build\hyperv-install.json'

function Get-LabDataDisk {
    $disks = @(Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem })
    if ($disks.Count -ne 1 -or $disks[0].Size -ne 512GB) {
        throw 'Expected exactly one non-boot/non-system 512-GiB disk. Inspect disks manually; nothing will be formatted.'
    }
    $disk = $disks[0]
    $volumes = @(Get-Volume | Where-Object DriveLetter -eq 'F')
    if ($disk.PartitionStyle -eq 'RAW') {
        if ($volumes.Count -or @(Get-PSDrive -PSProvider FileSystem | Where-Object Name -eq 'F').Count) {
            throw 'F: is already in use; the blank data disk will not be formatted.'
        }
        return $disk
    }
    $partitions = @(Get-Partition -DiskNumber $disk.Number | Where-Object Type -ne 'Reserved')
    if ($disk.PartitionStyle -ne 'GPT' -or $disk.IsOffline -or $disk.IsReadOnly -or
        $partitions.Count -ne 1 -or $partitions[0].DriveLetter -ne 'F' -or
        $volumes.Count -ne 1 -or $volumes[0].FileSystem -ne 'NTFS' -or $volumes[0].FileSystemLabel -ne 'HyperV') {
        throw 'Existing data disk must already be the online GPT F: / NTFS / HyperV lab volume. No reformat, reassignment or resize is performed.'
    }
    return $disk
}

function Get-LabNetworkReady {
    $switches = @(Get-VMSwitch | Where-Object Name -eq 'VmNAT')
    if ($switches.Count -gt 1 -or ($switches.Count -eq 1 -and $switches[0].SwitchType -ne 'Internal')) {
        throw 'VmNAT exists but is not the expected internal switch; no switch replacement is performed.'
    }
    $nats = @(Get-NetNat)
    if (@($nats | Where-Object { $_.Name -ne 'LocalNAT' -or $_.InternalIPInterfaceAddressPrefix -ne '192.168.100.0/24' }).Count) {
        throw 'An incompatible Windows NAT exists. Inspect it manually; no NAT is removed or replaced.'
    }
    $addresses = @(Get-NetIPAddress -AddressFamily IPv4)
    if (@($addresses | Where-Object { $_.IPAddress -like '192.168.100.*' -and $_.InterfaceAlias -ne 'vEthernet (VmNAT)' }).Count) {
        throw 'The guest subnet is already assigned to another adapter; no adapter is changed.'
    }
    if (-not $switches.Count) { return $false }
    $adapters = @(Get-NetAdapter | Where-Object Name -eq 'vEthernet (VmNAT)')
    if ($adapters.Count -ne 1) { throw 'Cannot uniquely identify the VmNAT host adapter. Inspect it manually.' }
    $index = $adapters[0].ifIndex
    $localAddresses = @($addresses | Where-Object InterfaceIndex -eq $index)
    if (@($localAddresses | Where-Object {
        $_.IPAddress -notlike '169.254.*' -and ($_.IPAddress -ne '192.168.100.1' -or $_.PrefixLength -ne 24)
    }).Count -or @(Get-NetRoute -AddressFamily IPv4 | Where-Object {
        $_.InterfaceIndex -eq $index -and $_.DestinationPrefix -eq '0.0.0.0/0'
    }).Count) {
        throw 'VmNAT has an unexpected IPv4 address or gateway; no existing address or route is removed.'
    }
    return ($nats.Count -eq 1 -and @($localAddresses | Where-Object {
        $_.IPAddress -eq '192.168.100.1' -and $_.PrefixLength -eq 24
    }).Count -eq 1)
}

function Get-LabHostStatus {
    $disk = Get-LabDataDisk
    $feature = Get-WindowsFeature -Name Hyper-V
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')
    $marker = if (Test-Path -LiteralPath $markerPath) {
        Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
    }
    if ($marker -and $marker.computerName -ne $ExpectedComputerName) {
        throw 'Hyper-V installation marker belongs to another host; inspect it manually.'
    }
    $initialBuildRebootPending = $feature.Installed -eq $true -and $marker -and $marker.bootUtc -eq $boot
    $restartNeeded = (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
        (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
        $initialBuildRebootPending
    $service = @(Get-Service | Where-Object Name -eq 'vmms')
    $ready = $feature.Installed -eq $true -and -not $restartNeeded -and
        $service.Count -eq 1 -and $service[0].Status -eq 'Running'
    $configured = $false
    $guestCount = $null
    if ($feature.Installed -eq $true -and $service.Count -eq 1 -and $service[0].Status -eq 'Running') {
        $guestCount = @(Get-VM).Count
    }
    if ($ready) {
        if (-not (Get-CimInstance Win32_ComputerSystem).HypervisorPresent) {
            throw 'Nested virtualization is unavailable; no network changes performed.'
        }
        $settings = Get-VMHost
        $networkReady = Get-LabNetworkReady
        $configured = $disk.PartitionStyle -eq 'GPT' -and $networkReady -and
            $settings.VirtualHardDiskPath -eq 'F:\VMs' -and $settings.VirtualMachinePath -eq 'F:\VMs' -and
            $settings.EnableEnhancedSessionMode -eq $true -and
            (Test-Path -LiteralPath 'F:\VMs' -PathType Container) -and
            (Test-Path -LiteralPath 'F:\ISO' -PathType Container) -and
            (Test-Path -LiteralPath 'F:\Build' -PathType Container)
    }
    return [ordered]@{
        computerName = $env:COMPUTERNAME; bootUtc = $boot; diskNumber = $disk.Number
        diskReady = ($disk.PartitionStyle -eq 'GPT'); hyperVInstalled = ($feature.Installed -eq $true)
        restartNeeded = [bool]$restartNeeded; hyperVReady = [bool]$ready
        initialBuildRebootPending = [bool]$initialBuildRebootPending
        guestCount = $guestCount; configured = [bool]$configured
    }
}

try {
    if ($env:COMPUTERNAME -ne $ExpectedComputerName) { throw 'Run only on the intended Hyper-V host.' }
    $status = Get-LabHostStatus
    if ($Phase -in 'Prepare', 'Configure') {
        if ($status.hyperVInstalled -and -not $status.hyperVReady) {
            throw 'Hyper-V is not ready. Complete any pending reboot and inspect VMMS before applying configuration.'
        }
        if ($status.guestCount -gt 0) { throw 'Nested guests already exist. Initial-build mutations and restarts are blocked; use a planned maintenance process.' }
    }
    if ($Phase -eq 'Prepare') {
        if ($status.restartNeeded) { throw 'A reboot is pending. Reboot with approval before preparing the host.' }
        $disk = Get-LabDataDisk
        if ($disk.PartitionStyle -eq 'RAW') {
            if ($disk.IsOffline) { Set-Disk -Number $disk.Number -IsOffline $false }
            if ($disk.IsReadOnly) { Set-Disk -Number $disk.Number -IsReadOnly $false }
            Initialize-Disk -Number $disk.Number -PartitionStyle GPT -PassThru |
                New-Partition -DriveLetter F -UseMaximumSize |
                Format-Volume -FileSystem NTFS -NewFileSystemLabel HyperV -Confirm:$false | Out-Null
        }
        New-Item -ItemType Directory -Path 'F:\VMs', 'F:\ISO', 'F:\Build' -Force | Out-Null
        if (-not $status.hyperVInstalled) {
            # Persist the pre-install boot ID so an interrupted caller cannot skip the required reboot.
            Set-Content -LiteralPath $markerPath -Encoding UTF8 -Value (@{
                computerName = $ExpectedComputerName; bootUtc = $status.bootUtc
            } | ConvertTo-Json)
            $installation = Install-WindowsFeature -Name Hyper-V -IncludeManagementTools
            if (-not $installation.Success) { throw "Hyper-V installation failed: $($installation.ExitCode)." }
        }
        $status = Get-LabHostStatus
        if (-not $status.diskReady -or -not $status.hyperVInstalled) { throw 'Host preparation failed read-back verification.' }
    }
    if ($Phase -eq 'Configure') {
        if (-not $status.hyperVReady -or -not $status.diskReady) { throw 'Prepare the data disk and complete the Hyper-V reboot before configuring networking.' }
        $null = Get-LabNetworkReady
        if (-not @(Get-VMSwitch | Where-Object Name -eq 'VmNAT').Count) {
            New-VMSwitch -Name VmNAT -SwitchType Internal | Out-Null
        }
        $adapter = @(Get-NetAdapter | Where-Object Name -eq 'vEthernet (VmNAT)')
        if ($adapter.Count -ne 1) { throw 'Cannot uniquely identify the new VmNAT adapter. Rerun after inspecting it.' }
        $addresses = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
            $_.InterfaceIndex -eq $adapter[0].ifIndex -and $_.IPAddress -eq '192.168.100.1' -and $_.PrefixLength -eq 24
        })
        if (-not $addresses.Count) {
            New-NetIPAddress -InterfaceIndex $adapter[0].ifIndex -IPAddress 192.168.100.1 -PrefixLength 24 | Out-Null
        }
        if (-not @(Get-NetNat).Count) { New-NetNat -Name LocalNAT -InternalIPInterfaceAddressPrefix '192.168.100.0/24' | Out-Null }
        New-Item -ItemType Directory -Path 'F:\VMs', 'F:\ISO', 'F:\Build' -Force | Out-Null
        Set-VMHost -VirtualHardDiskPath 'F:\VMs' -VirtualMachinePath 'F:\VMs' -EnableEnhancedSessionMode $true
        $status = Get-LabHostStatus
        if (-not $status.configured) { throw 'Hyper-V configuration failed read-back verification.' }
    }
    if ($Phase -eq 'Verify' -and -not $status.configured) { throw 'Hyper-V host is not fully configured.' }
    Write-Output ('ARCMONITOR_HOST_RESULT=' + (@{ ok = $true; phase = $Phase; hostStatus = $status } | ConvertTo-Json -Depth 5 -Compress))
}
catch {
    Write-Output ('ARCMONITOR_HOST_RESULT=' + (@{ ok = $false; phase = $Phase; error = $_.Exception.Message } | ConvertTo-Json -Compress))
    throw
}
