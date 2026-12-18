# OFFLINE ONLY. The host payload runs with mocked Hyper-V, media, storage and PowerShell Direct commands.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$payloadText = Get-Content -LiteralPath (Join-Path $root 'host\Build-WindowsGuest.ps1') -Raw
$builderStub = @'
param($ExpectedHostName, $GuestName, $IsoFile, $IpAddress, $Cpu, $MemoryGB, $GuestPassword, [switch]$ProtectBuildFiles, $UnattendName, $DnsHostName, [switch]$CompleteDnsNameRestart)
$expected = $global:GuestHostTest.expected
Assert ($ExpectedHostName -eq $env:COMPUTERNAME -and $GuestName -eq $expected.name) 'Builder received the wrong host/guest.'
Assert ($IsoFile -eq $expected.iso -and $IpAddress -eq $expected.ip -and $Cpu -eq 4 -and $MemoryGB -eq $expected.memory) 'Builder received the wrong guest plan.'
Assert ($UnattendName -eq $expected.shortName -and $DnsHostName -eq $expected.dnsOverride -and $CompleteDnsNameRestart) 'Builder received incorrect naming/reboot parameters.'
Assert ($ProtectBuildFiles -and $GuestPassword -ceq $global:GuestHostTest.secret) 'Builder credentials/ACL protection were not provided.'
$global:GuestHostTest.builds++
$global:GuestHostTest.exists = $true
'@
$planText = Get-Content -LiteralPath (Join-Path $root 'shared\Get-WindowsGuestPlan.ps1') -Raw
$payload = [scriptblock]::Create($payloadText.Replace('__BUILDER_BASE64__', [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($builderStub))).Replace('__GUEST_PLAN_BASE64__', [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($planText))))
$global:GuestHostTest = @{ passed = 0; failed = 0; secret = 'Offline-Guest-Password-7!' }

function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($failure -and $failure -match $Pattern) "Expected '$Pattern'; received '$failure'."
}
function Test-Path {
    param([string]$LiteralPath, [string]$PathType)
    if ($LiteralPath -like 'F:\VMs\*.vhdx') { return $global:GuestHostTest.staleDisk }
    return ($LiteralPath -in $global:GuestHostTest.files)
}
function Get-WindowsFeature { param([string]$Name); return @{ Installed = $true } }
function Get-Service { param([string]$Name); return @{ Status = 'Running' } }
function Get-Volume {
    param([string]$DriveLetter, [Parameter(ValueFromPipeline = $true)]$InputObject)
    process {
        if ($DriveLetter -eq 'F') { return @{ FileSystem = 'NTFS'; FileSystemLabel = 'HyperV'; SizeRemaining = $global:GuestHostTest.freeDisk } }
        Assert ($null -ne $InputObject) 'Unexpected volume query.'
        return @{ DriveLetter = 'J' }
    }
}
function Get-VMSwitch { return @{ Name = 'VmNAT'; SwitchType = 'Internal' } }
function Get-NetNat { return @{ Name = 'LocalNAT'; InternalIPInterfaceAddressPrefix = '192.168.100.0/24' } }
function Get-NetIPAddress { param([string]$AddressFamily); return @{ InterfaceAlias = 'vEthernet (VmNAT)'; IPAddress = '192.168.100.1'; PrefixLength = 24 } }
function Get-VM {
    param([string]$Name)
    if ($global:GuestHostTest.exists) { return $global:GuestHostTest.vm }
}
function Get-VMHardDiskDrive { param([string]$VMName); return @{ Path = "F:\VMs\$($global:GuestHostTest.expected.name).vhdx" } }
function Get-VMNetworkAdapter {
    param([string]$VMName, [Parameter(ValueFromPipeline = $true)]$VM)
    process {
        if ($VMName -or $VM) { return @{ SwitchName = 'VmNAT'; IPAddresses = @($global:GuestHostTest.expected.ip) } }
    }
}
function Get-VHD { param([string]$Path); return @{ Size = 127GB; VhdType = 'Dynamic' } }
function Get-VMSnapshot { param([string]$VMName); return @() }
function Get-CimInstance { param([string]$ClassName); return @{ FreePhysicalMemory = ($global:GuestHostTest.freeMemory / 1KB) } }
function Test-Connection { param([string]$ComputerName, [int]$Count, [switch]$Quiet); return $global:GuestHostTest.ipOccupied }
function curl.exe {
    $a = @($args)
    Assert ($a[-1] -eq $global:GuestHostTest.expected.url) 'Media download did not use the official evaluation link.'
    $partial = "F:\ISO\$($global:GuestHostTest.expected.iso.Replace('.iso', '.partial.iso'))"
    Assert ($a[[Array]::IndexOf($a, '--output') + 1] -eq $partial) 'Download did not use a partial ISO file.'
    $global:GuestHostTest.downloads++
    $global:GuestHostTest.files += $partial
    $global:LASTEXITCODE = if ($global:GuestHostTest.downloadFails) { 22 } else { 0 }
}
function Get-DiskImage {
    param([string]$ImagePath)
    if ([IO.Path]::GetExtension($ImagePath) -ne '.iso') {
        throw 'A virtual disk support provider for the specified file was not found.'
    }
    return @{ Attached = $global:GuestHostTest.attached }
}
function Mount-DiskImage {
    param([string]$ImagePath, [string]$StorageType, [switch]$PassThru)
    Assert ($StorageType -eq 'ISO') 'Partial media was mounted without an explicit ISO type.'
    $global:GuestHostTest.mounts++
    return @{ ImagePath = $ImagePath }
}
function Dismount-DiskImage { param([string]$ImagePath); $global:GuestHostTest.dismounts++ }
function Get-WindowsImage {
    param([string]$ImagePath, [int]$Index)
    if (-not $Index) { return @{ ImageName = 'Windows Server 2022 Standard Evaluation (Desktop Experience)'; ImageIndex = 2 } }
    return @{ Version = $global:GuestHostTest.imageVersion; Architecture = 9; EditionId = 'ServerStandardEval' }
}
function Move-Item {
    param([string]$LiteralPath, [string]$Destination)
    $iso = $global:GuestHostTest.expected.iso
    Assert ($LiteralPath -eq "F:\ISO\$($iso.Replace('.iso', '.partial.iso'))" -and $Destination -eq "F:\ISO\$iso") 'Unexpected media rename.'
    $global:GuestHostTest.files += $Destination
    $global:GuestHostTest.renames++
}
function Get-FileHash { param([string]$LiteralPath, [string]$Algorithm); return @{ Hash = ('A' * 64) } }
function New-PSSession {
    param([string]$VMName, $Credential)
    Assert ($VMName -eq $global:GuestHostTest.expected.name -and $Credential.UserName -eq 'labadmin') 'Wrong PowerShell Direct identity.'
    $global:GuestHostTest.sessions++
    if ($global:GuestHostTest.transientConnection -and $global:GuestHostTest.sessions -eq 1) {
        throw (New-Object System.Management.Automation.Remoting.PSRemotingTransportException('Guest setup not ready'))
    }
    return @{ Id = 'offline-session' }
}
function Start-Sleep { param([int]$Seconds); $global:GuestHostTest.sleeps++ }
function Get-Date {
    $global:GuestHostTest.clock = $global:GuestHostTest.clock.AddMinutes(1)
    return $global:GuestHostTest.clock
}
function Invoke-Command {
    param($Session, [scriptblock]$ScriptBlock, [object[]]$ArgumentList)
    if ($ScriptBlock.ToString().Contains('$ExpectedDnsName')) {
        Assert ($ArgumentList[0] -eq $global:GuestHostTest.expected.name) 'Readiness did not use full DNS identity.'
        if ($global:GuestHostTest.transientFirstBoot) { $global:GuestHostTest.transientFirstBoot = $false; return $false }
        return $global:GuestHostTest.guest.firstBoot
    }
    return $global:GuestHostTest.guest
}
function Remove-PSSession { param($Session); $global:GuestHostTest.closed++ }
function Reset-Mocks {
    $global:GuestHostTest.expected = @{
        name = 'WIN2022-GUEST'; iso = 'WindowsServer2022.iso'; ip = '192.168.100.12'; memory = 8
        shortName = 'WIN2022-GUEST'; dnsOverride = ''
        url = 'https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US'
    }
    $global:GuestHostTest.files = @('F:\VMs', 'F:\ISO', 'F:\Build', 'J:\sources\install.wim')
    foreach ($flag in 'exists', 'staleDisk', 'ipOccupied', 'attached', 'downloadFails', 'transientConnection', 'transientFirstBoot') { $global:GuestHostTest[$flag] = $false }
    foreach ($counter in 'builds', 'downloads', 'mounts', 'dismounts', 'renames', 'sessions', 'closed', 'sleeps') { $global:GuestHostTest[$counter] = 0 }
    $global:GuestHostTest.freeDisk = 400GB
    $global:GuestHostTest.freeMemory = 48GB
    $global:GuestHostTest.imageVersion = '10.0.20348.1'
    $global:GuestHostTest.clock = [datetime]'2026-12-08T03:00:00'
    $global:GuestHostTest.vm = @{
        Name = 'WIN2022-GUEST'; Generation = 2; State = 'Running'; ProcessorCount = 4; MemoryStartup = 8GB
        DynamicMemoryEnabled = $false; AutomaticStartAction = 'Start'; AutomaticStartDelay = 30; AutomaticStopAction = 'Save'; AutomaticCheckpointsEnabled = $false
    }
    $global:GuestHostTest.guest = @{
        computerName = 'WIN2022-GUEST'; dnsHostName = 'WIN2022-GUEST'; build = '20348'; caption = 'Microsoft Windows Server 2022 Standard Evaluation'
        ipv4 = @('192.168.100.12'); prefix = @(24); gateway = @('192.168.100.1'); dns = @('8.8.8.8', '1.1.1.1')
        internet443 = $true; firstBoot = $true; answerFiles = 0; userEnabled = $true
        passwordNeverExpires = $true; isAdmin = $true; updateMode = 2; noAutoUpdate = 0; noAutoReboot = 1; timeZone = 'SE Asia Standard Time'
    }
}
function Invoke-Payload {
    $output = @(& $payload -ExpectedComputerName $env:COMPUTERNAME -RunId 'offline-run' -GuestPassword $global:GuestHostTest.secret -GuestName $global:GuestHostTest.expected.name)
    $lines = @($output | Where-Object { "$_".StartsWith('ARCMONITOR_GUEST_RESULT=') })
    Assert ($lines.Count -eq 1) 'No unique guest result.'
    return ($lines[0].Substring('ARCMONITOR_GUEST_RESULT='.Length) | ConvertFrom-Json)
}
function Test([string]$Name, [scriptblock]$Action) {
    Reset-Mocks
    try { & $Action; $global:GuestHostTest.passed++; Write-Host "PASS $Name" }
    catch { $global:GuestHostTest.failed++; Write-Host "FAIL $Name : $($_.Exception.Message)" -ForegroundColor Red }
}
Test 'New guest uses validated evaluation media and the protected repository builder, then verifies over PowerShell Direct' {
    $result = Invoke-Payload
    Assert ($result.ok -and -not $result.existingGuest -and $result.mediaSha256 -eq ('A' * 64)) 'New guest did not report verified media/output.'
    Assert ($global:GuestHostTest.builds -eq 1 -and $global:GuestHostTest.downloads -eq 1 -and $global:GuestHostTest.renames -eq 1) 'Build/download flow was not executed exactly once.'
    Assert ($global:GuestHostTest.closed -eq 1) 'PowerShell Direct session was not closed.'
}
Test 'Existing guest is verified without downloading, rebuilding, starting or resizing' {
    $global:GuestHostTest.exists = $true
    $result = Invoke-Payload
    Assert ($result.ok -and $result.existingGuest) 'Existing guest was not verified.'
    Assert ($global:GuestHostTest.builds -eq 0 -and $global:GuestHostTest.downloads -eq 0) 'Existing guest was rebuilt or media downloaded.'
}
Test 'WIN2019 WIN2025 and SQL OS use their documented identities media CPU and static memory' {
    $cases = @(
        @{ name = 'WIN2019-GUEST'; year = '2019'; build = '17763'; ip = '192.168.100.11'; memory = 8; short = 'WIN2019-GUEST'; dns = ''; url = 'https://go.microsoft.com/fwlink/p/?LinkID=2195167&clcid=0x409&culture=en-us&country=US' }
        @{ name = 'WIN2025-GUEST-01'; year = '2025'; build = '26100'; ip = '192.168.100.13'; memory = 8; short = 'WIN2025-GUEST-0'; dns = 'WIN2025-GUEST-01'; url = 'https://go.microsoft.com/fwlink/?linkid=2345730&clcid=0x409&culture=en-us&country=us' }
        @{ name = 'SQL2019-GUEST'; year = '2022'; build = '20348'; ip = '192.168.100.15'; memory = 12; short = 'SQL2019-GUEST'; dns = ''; url = 'https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US' }
    )
    foreach ($case in $cases) {
        Reset-Mocks
        $global:GuestHostTest.expected = @{
            name = $case.name; iso = "WindowsServer$($case.year).iso"; ip = $case.ip; memory = $case.memory
            shortName = $case.short; dnsOverride = $case.dns; url = $case.url
        }
        $global:GuestHostTest.imageVersion = "10.0.$($case.build).1"
        $global:GuestHostTest.vm.Name = $case.name
        $global:GuestHostTest.vm.MemoryStartup = $case.memory * 1GB
        $global:GuestHostTest.guest.computerName = $case.short
        $global:GuestHostTest.guest.dnsHostName = $case.name
        $global:GuestHostTest.guest.build = $case.build
        $global:GuestHostTest.guest.caption = "Microsoft Windows Server $($case.year) Standard Evaluation"
        $global:GuestHostTest.guest.ipv4 = @($case.ip)
        if ($case.name -eq 'SQL2019-GUEST') {
            $global:GuestHostTest.freeMemory = 15GB
            Assert-Throws { Invoke-Payload } '16 GiB'
            $global:GuestHostTest.freeMemory = 16GB
            $global:GuestHostTest.files += 'F:\ISO\WindowsServer2022.iso'
        }
        $result = Invoke-Payload
        Assert ($result.ok -and $result.guestName -eq $case.name -and $result.memoryGB -eq $case.memory -and $result.cpu -eq 4 -and $result.ipv4 -eq $case.ip) 'New guest result differs from the documented estate.'
        Assert ($global:GuestHostTest.builds -eq 1) 'Selected guest was not built.'
        if ($case.name -eq 'SQL2019-GUEST') { Assert ($global:GuestHostTest.downloads -eq 0) 'SQL OS failed to reuse Windows 2022 media.' }
        if ($case.year -eq '2025') {
            $global:GuestHostTest.guest.dnsHostName = 'WIN2025-GUEST-0'
            Assert-Throws { Invoke-Payload } 'verification failed'
        }
    }
}
Test 'Wrong host, orphan VHDX and insufficient capacity stop before downloading or building' {
    Assert-Throws { & $payload -ExpectedComputerName 'not-this-computer' -RunId 'offline-run' -GuestPassword $global:GuestHostTest.secret } 'intended Hyper-V host'
    $global:GuestHostTest.staleDisk = $true
    Assert-Throws { Invoke-Payload } 'VHDX already exists'
    $global:GuestHostTest.staleDisk = $false
    $global:GuestHostTest.freeDisk = 149GB
    Assert-Throws { Invoke-Payload } '150 GiB'
    $global:GuestHostTest.freeDisk = 400GB
    $global:GuestHostTest.freeMemory = 11GB
    Assert-Throws { Invoke-Payload } '12 GiB'
    Assert ($global:GuestHostTest.downloads -eq 0 -and $global:GuestHostTest.builds -eq 0) 'Unsafe preflight downloaded or built.'
}
Test 'An occupied guest IP stops creation' {
    $global:GuestHostTest.ipOccupied = $true
    Assert-Throws { Invoke-Payload } 'guest IP is already in use'
    Assert ($global:GuestHostTest.builds -eq 0) 'IP collision built a guest.'
}
Test 'Bad download or wrong OS media never becomes the cached ISO or starts a guest build' {
    $global:GuestHostTest.downloadFails = $true
    Assert-Throws { Invoke-Payload } 'download failed'
    $global:GuestHostTest.downloadFails = $false
    $global:GuestHostTest.imageVersion = '10.0.26100.1'
    Assert-Throws { Invoke-Payload } 'not the expected x64 Windows Server 2022'
    Assert ($global:GuestHostTest.dismounts -eq 1 -and $global:GuestHostTest.renames -eq 0 -and $global:GuestHostTest.builds -eq 0) 'Invalid media was cached, left mounted or used.'
}
Test 'An already mounted ISO is not dismounted by this checkpoint' {
    $global:GuestHostTest.files += 'F:\ISO\WindowsServer2022.iso'
    $global:GuestHostTest.attached = $true
    Assert-Throws { Invoke-Payload } 'already mounted'
    Assert ($global:GuestHostTest.downloads -eq 0 -and $global:GuestHostTest.dismounts -eq 0) 'Existing mounted media was changed.'
}
Test 'Existing guest hardware drift and stopped guests are rejected without starting or rebuilding' {
    $global:GuestHostTest.exists = $true
    $global:GuestHostTest.vm.MemoryStartup = 4GB
    Assert-Throws { Invoke-Payload } 'hardware/state differs'
    $global:GuestHostTest.vm.MemoryStartup = 8GB
    $global:GuestHostTest.vm.State = 'Off'
    Assert-Throws { Invoke-Payload } 'hardware/state differs'
    Assert ($global:GuestHostTest.builds -eq 0 -and $global:GuestHostTest.sessions -eq 0) 'Drifted/stopped guest was changed or queried through a session.'
}
Test 'PowerShell Direct tolerates expected setup-readiness errors and then verifies' {
    $global:GuestHostTest.exists = $true
    $global:GuestHostTest.transientConnection = $true
    $result = Invoke-Payload
    Assert ($result.ok -and $global:GuestHostTest.sessions -eq 2 -and $global:GuestHostTest.sleeps -eq 1) 'Guest readiness was not retried.'
}
Test 'An available PowerShell Direct endpoint is not mistaken for completed first boot' {
    $global:GuestHostTest.exists = $true
    $global:GuestHostTest.transientFirstBoot = $true
    $result = Invoke-Payload
    Assert ($result.ok -and $global:GuestHostTest.sessions -eq 2 -and $global:GuestHostTest.closed -eq 2) 'First-boot readiness was not awaited.'
}
Test 'Ping/build completion cannot substitute for first-boot, network or answer-file verification' {
    $global:GuestHostTest.exists = $true
    $global:GuestHostTest.guest.firstBoot = $false
    Assert-Throws { Invoke-Payload } 'first-boot setup did not become ready'
    $closed = $global:GuestHostTest.closed
    $global:GuestHostTest.guest.firstBoot = $true
    $global:GuestHostTest.guest.answerFiles = 1
    Assert-Throws { Invoke-Payload } 'verification failed'
    $global:GuestHostTest.guest.answerFiles = 0
    $global:GuestHostTest.guest.internet443 = $false
    Assert-Throws { Invoke-Payload } 'verification failed'
    Assert ($global:GuestHostTest.closed -eq ($closed + 2)) 'Failed verification left a PowerShell Direct session.'
}
Write-Host "OFFLINE ONLY: $($global:GuestHostTest.passed) passed; $($global:GuestHostTest.failed) failed. No host changes occurred."
$failed = $global:GuestHostTest.failed
Remove-Variable -Name GuestHostTest -Scope Global
if ($failed) { throw "$failed Windows guest host-payload test(s) failed." }
