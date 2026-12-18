[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ExpectedComputerName,
    [Parameter(Mandatory = $true)][ValidateSet('Inspect', 'Create')][string]$Phase
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$guestName = 'RHEL94-GUEST'
$vhdPath = 'F:\VMs\RHEL94-GUEST.vhdx'
$isoPath = 'F:\ISO\rhel-9.4-x86_64-dvd.iso'
$vm = $null

function Assert-RhelHardware {
    $vm = Get-VM -Name $guestName
    $disks = @(Get-VMHardDiskDrive -VMName $guestName)
    $adapters = @(Get-VMNetworkAdapter -VMName $guestName)
    $dvds = @(Get-VMDvdDrive -VMName $guestName)
    $firmware = Get-VMFirmware -VMName $guestName
    $vhd = if ($disks.Count -eq 1) { Get-VHD -Path $disks[0].Path }
    if ($vm.Generation -ne 2 -or $vm.ProcessorCount -ne 4 -or $vm.MemoryStartup -ne 8GB -or
        $vm.DynamicMemoryEnabled -ne $false -or $vm.AutomaticStartAction -ne 'Start' -or
        $vm.AutomaticStartDelay -ne 30 -or $vm.AutomaticStopAction -ne 'Save' -or $vm.AutomaticCheckpointsEnabled -ne $false -or
        $disks.Count -ne 1 -or $disks[0].Path -ne $vhdPath -or $vhd.Size -ne 127GB -or $vhd.VhdType -ne 'Dynamic' -or
        $adapters.Count -ne 1 -or $adapters[0].SwitchName -ne 'VmNAT' -or
        $firmware.SecureBoot -ne 'On' -or $firmware.SecureBootTemplate -ne 'MicrosoftUEFICertificateAuthority' -or
        $dvds.Count -gt 1 -or @($dvds | Where-Object { $_.Path -and $_.Path -ne $isoPath }).Count -or
        @(Get-VMSnapshot -VMName $guestName).Count) {
        throw 'Existing RHEL guest settings differ from the plan. No rebuild, resize, firmware change, start, restart or DVD replacement is performed.'
    }
    return $vm
}

function Assert-RhelDvd {
    if (-not (Test-Path -LiteralPath $isoPath -PathType Leaf)) {
        throw "Stage your authorized RHEL 9.4 x86_64 Binary DVD at $isoPath. No ISO is downloaded automatically."
    }
    if ((Get-DiskImage -ImagePath $isoPath).Attached) { throw 'RHEL DVD is already mounted on the host. Inspect it manually before continuing.' }
    $image = Mount-DiskImage -ImagePath $isoPath -StorageType ISO -PassThru
    try {
        $letters = @($image | Get-Volume | Where-Object DriveLetter | ForEach-Object DriveLetter)
        if ($letters.Count -ne 1) { throw 'RHEL DVD has no unique mounted volume.' }
        $mediaRoot = "$($letters[0]):\"
        $treePath = Join-Path $mediaRoot '.treeinfo'
        if (-not (Test-Path -LiteralPath $treePath -PathType Leaf)) { throw 'RHEL DVD is missing .treeinfo metadata.' }
        $tree = Get-Content -LiteralPath $treePath -Raw
        $general = [regex]::Match($tree, '(?ms)^\[general\]\s*\r?\n(.*?)(?=^\[|\z)').Groups[1].Value
        if ($general -notmatch '(?m)^family\s*=\s*Red Hat Enterprise Linux\s*$' -or
            $general -notmatch '(?m)^version\s*=\s*9\.4\s*$' -or $general -notmatch '(?m)^arch\s*=\s*x86_64\s*$') {
            throw 'Media metadata is not Red Hat Enterprise Linux 9.4 x86_64.'
        }
        foreach ($path in 'BaseOS\Packages', 'AppStream\Packages', 'EFI\BOOT\BOOTX64.EFI', 'images\install.img') {
            if (-not (Test-Path -LiteralPath (Join-Path $mediaRoot $path))) {
                throw "RHEL media is missing $path. Use the full Binary DVD, not the Boot ISO."
            }
        }
    }
    finally { Dismount-DiskImage -ImagePath $isoPath | Out-Null }
}

try {
    if ($env:COMPUTERNAME -ne $ExpectedComputerName) { throw 'Run only on the intended Hyper-V host.' }
    if (-not (Get-WindowsFeature -Name Hyper-V).Installed -or (Get-Service -Name vmms).Status -ne 'Running') {
        throw 'Hyper-V is not ready. Complete checkpoint 03 and its reboot first.'
    }
    $volume = Get-Volume -DriveLetter F
    if ($volume.FileSystem -ne 'NTFS' -or $volume.FileSystemLabel -ne 'HyperV') { throw 'F: is not the expected HyperV NTFS volume.' }
    foreach ($path in 'F:\VMs', 'F:\ISO') {
        if (-not (Test-Path -LiteralPath $path -PathType Container)) { throw "Missing $path. Revalidate checkpoint 03." }
    }
    $switches = @(Get-VMSwitch | Where-Object { $_.Name -eq 'VmNAT' -and $_.SwitchType -eq 'Internal' })
    $nats = @(Get-NetNat | Where-Object { $_.Name -eq 'LocalNAT' -and $_.InternalIPInterfaceAddressPrefix -eq '192.168.100.0/24' })
    $addresses = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
        $_.InterfaceAlias -eq 'vEthernet (VmNAT)' -and $_.IPAddress -eq '192.168.100.1' -and $_.PrefixLength -eq 24
    })
    if ($switches.Count -ne 1 -or $nats.Count -ne 1 -or $addresses.Count -ne 1) { throw 'Guest switch/NAT/gateway differs from checkpoint 03.' }
    $existing = @(Get-VM | Where-Object Name -eq $guestName)
    $created = $false
    if ($existing.Count) {
        $vm = Assert-RhelHardware
    }
    else {
        if (Test-Path -LiteralPath $vhdPath) { throw 'An orphan RHEL VHDX exists. Preserve it and investigate; no stale disk is deleted.' }
        if ($volume.SizeRemaining -lt 150GB) { throw 'At least 150 GiB free on F: is required for a new RHEL guest.' }
        if ((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB -lt 12GB) { throw 'At least 12 GiB free host RAM is required (8 GiB guest plus 4 GiB headroom).' }
        if (@(Get-VM | Get-VMNetworkAdapter | Where-Object { $_.IPAddresses -contains '192.168.100.14' }).Count -or
            (Test-Connection -ComputerName '192.168.100.14' -Count 1 -Quiet)) {
            throw 'The RHEL guest IP is already in use. No VM created.'
        }
        Assert-RhelDvd
        if ($Phase -eq 'Create') {
            New-VM -Name $guestName -Generation 2 -MemoryStartupBytes 8GB -NewVHDPath $vhdPath -NewVHDSizeBytes 127GB -SwitchName VmNAT -Path 'F:\VMs' | Out-Null
            Set-VM -Name $guestName -ProcessorCount 4 -StaticMemory -AutomaticCheckpointsEnabled $false `
                -AutomaticStartAction Start -AutomaticStartDelay 30 -AutomaticStopAction Save
            Add-VMDvdDrive -VMName $guestName -Path $isoPath
            Set-VMFirmware -VMName $guestName -EnableSecureBoot On -SecureBootTemplate MicrosoftUEFICertificateAuthority `
                -FirstBootDevice (Get-VMDvdDrive -VMName $guestName)
            $vm = Assert-RhelHardware
            # Start only a VM created by this invocation, never an existing guest.
            Start-VM -Name $guestName
            $vm = Assert-RhelHardware
            if ($vm.State -ne 'Running') { throw 'New RHEL VM is not Running after start. Inspect manually; no automatic recovery is performed.' }
            $created = $true
        }
    }
    Write-Output ('ARCMONITOR_RHEL_RESULT=' + (@{
        ok = $true; phase = $Phase; hostName = $ExpectedComputerName; guestName = $guestName
        exists = [bool]($existing.Count -or $created); created = $created
        vmState = $(if ($vm) { [string]$vm.State } else { 'NotCreated' })
        cpu = 4; memoryGB = 8; diskGB = 127; ipv4 = '192.168.100.14'; installationVerified = $false
    } | ConvertTo-Json -Compress))
}
catch {
    Write-Output ('ARCMONITOR_RHEL_RESULT=' + (@{ ok = $false; phase = $Phase; error = $_.Exception.Message } | ConvertTo-Json -Compress))
    throw
}
