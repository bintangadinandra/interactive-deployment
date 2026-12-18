[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ExpectedComputerName,
    [Parameter(Mandatory = $true)][string]$RunId,
    [Parameter(Mandatory = $true)][string]$GuestPassword,
    [ValidateSet('WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'SQL2019-GUEST')]
    [string]$GuestName = 'WIN2022-GUEST'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$planScript = [scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__GUEST_PLAN_BASE64__')))
$plan = & $planScript -GuestName $GuestName
$GuestName = $plan.name
$isoPath = "F:\ISO\$($plan.isoFile)"
$vhdPath = "F:\VMs\$guestName.vhdx"
$session = $null
$securePassword = $null

function Assert-GuestHardware {
    $vm = Get-VM -Name $guestName
    $drives = @(Get-VMHardDiskDrive -VMName $guestName)
    $adapters = @(Get-VMNetworkAdapter -VMName $guestName)
    $vhd = if ($drives.Count -eq 1) { Get-VHD -Path $drives[0].Path }
    if ($vm.Generation -ne 2 -or $vm.State -ne 'Running' -or $vm.ProcessorCount -ne 4 -or
        $vm.MemoryStartup -ne ($plan.memoryGB * 1GB) -or $vm.DynamicMemoryEnabled -ne $false -or
        $vm.AutomaticStartAction -ne 'Start' -or $vm.AutomaticStartDelay -ne 30 -or
        $vm.AutomaticStopAction -ne 'Save' -or $vm.AutomaticCheckpointsEnabled -ne $false -or
        $drives.Count -ne 1 -or $drives[0].Path -ne $vhdPath -or
        $vhd.Size -ne 127GB -or $vhd.VhdType -ne 'Dynamic' -or
        $adapters.Count -ne 1 -or $adapters[0].SwitchName -ne 'VmNAT' -or
        @(Get-VMSnapshot -VMName $guestName).Count) {
        throw 'Existing guest hardware/state differs from the plan. No rebuild, start, resize, checkpoint removal or restart is performed.'
    }
}

function Get-WindowsMedia {
    $partial = "F:\ISO\WindowsServer$($plan.year).partial.iso"
    if (-not (Test-Path -LiteralPath $isoPath)) {
        Write-Host "Downloading official Windows Server $($plan.year) evaluation media."
        & curl.exe --location --fail --retry 3 --silent --show-error --output $partial $plan.mediaUrl
        if ($LASTEXITCODE -ne 0) { throw 'Windows evaluation download failed. Only the .partial.iso file may exist; rerun to retry.' }
    }
    $candidate = if (Test-Path -LiteralPath $isoPath) { $isoPath } else { $partial }
    if ((Get-DiskImage -ImagePath $candidate).Attached) { throw 'The Windows ISO is already mounted. Inspect it manually before continuing.' }
    $image = Mount-DiskImage -ImagePath $candidate -StorageType ISO -PassThru
    try {
        $letters = @($image | Get-Volume | Where-Object DriveLetter | ForEach-Object DriveLetter)
        if ($letters.Count -ne 1) { throw 'The Windows ISO has no unique mounted volume.' }
        $wim = "$($letters[0]):\sources\install.wim"
        if (-not (Test-Path -LiteralPath $wim)) { $wim = "$($letters[0]):\sources\install.esd" }
        $images = @(Get-WindowsImage -ImagePath $wim | Where-Object {
            $_.ImageName -like '*Standard*' -and $_.ImageName -like '*Desktop Experience*'
        })
        if ($images.Count -ne 1) { throw 'Expected one Standard Evaluation Desktop Experience image.' }
        $details = Get-WindowsImage -ImagePath $wim -Index $images[0].ImageIndex
        if (([version]$details.Version).Build -ne [int]$plan.build -or $details.Architecture -ne 9 -or $details.EditionId -ne 'ServerStandardEval') {
            throw "The media is not the expected x64 Windows Server $($plan.year) Standard Evaluation image."
        }
    }
    finally { Dismount-DiskImage -ImagePath $candidate | Out-Null }
    if ($candidate -eq $partial) { Move-Item -LiteralPath $partial -Destination $isoPath }
    return (Get-FileHash -LiteralPath $isoPath -Algorithm SHA256).Hash
}

try {
    if ($env:COMPUTERNAME -ne $ExpectedComputerName) { throw 'Run only on the intended Hyper-V host.' }
    if (-not (Get-WindowsFeature -Name Hyper-V).Installed -or (Get-Service -Name vmms).Status -ne 'Running') {
        throw 'Hyper-V is not ready. Complete checkpoint 03 and its reboot first.'
    }
    $volume = Get-Volume -DriveLetter F
    if ($volume.FileSystem -ne 'NTFS' -or $volume.FileSystemLabel -ne 'HyperV') { throw 'F: is not the expected HyperV NTFS volume.' }
    foreach ($path in 'F:\VMs', 'F:\ISO', 'F:\Build') {
        if (-not (Test-Path -LiteralPath $path -PathType Container)) { throw "Missing $path. Revalidate checkpoint 03." }
    }
    $switches = @(Get-VMSwitch | Where-Object { $_.Name -eq 'VmNAT' -and $_.SwitchType -eq 'Internal' })
    $nats = @(Get-NetNat | Where-Object { $_.Name -eq 'LocalNAT' -and $_.InternalIPInterfaceAddressPrefix -eq '192.168.100.0/24' })
    $addresses = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
        $_.InterfaceAlias -eq 'vEthernet (VmNAT)' -and $_.IPAddress -eq '192.168.100.1' -and $_.PrefixLength -eq 24
    })
    if ($switches.Count -ne 1 -or $nats.Count -ne 1 -or $addresses.Count -ne 1) { throw 'Guest switch/NAT/gateway differs from checkpoint 03.' }
    $existing = @(Get-VM | Where-Object Name -eq $guestName)
    $mediaHash = $null
    if ($existing.Count) {
        Write-Host "Existing $GuestName is preserved; verifying only."
        Assert-GuestHardware
    }
    else {
        if (Test-Path -LiteralPath $vhdPath) { throw 'A guest VHDX already exists without its VM. Preserve it and investigate; no stale disk is deleted.' }
        if ($volume.SizeRemaining -lt 150GB) { throw 'At least 150 GiB free on F: is required before a new guest build.' }
        $requiredMemoryGB = $plan.memoryGB + 4
        if ((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB -lt ($requiredMemoryGB * 1GB)) {
            throw "At least $requiredMemoryGB GiB free host RAM is required ($($plan.memoryGB) GiB guest plus 4 GiB headroom)."
        }
        if (@(Get-VM | Get-VMNetworkAdapter | Where-Object { $_.IPAddresses -contains $plan.ip }).Count -or
            (Test-Connection -ComputerName $plan.ip -Count 1 -Quiet)) {
            throw 'The planned guest IP is already in use. No guest created.'
        }
        $mediaHash = Get-WindowsMedia
        # Bicep injects the existing repository builder, not code downloaded from the internet.
        $builder = [scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__BUILDER_BASE64__')))
        & $builder -ExpectedHostName $ExpectedComputerName -GuestName $guestName -IsoFile $plan.isoFile `
            -IpAddress $plan.ip -Cpu 4 -MemoryGB $plan.memoryGB -GuestPassword $GuestPassword -ProtectBuildFiles `
            -UnattendName $plan.unattendName -DnsHostName $plan.dnsHostName -CompleteDnsNameRestart
        Assert-GuestHardware
    }
    $securePassword = ConvertTo-SecureString $GuestPassword -AsPlainText -Force
    $credential = New-Object System.Management.Automation.PSCredential('labadmin', $securePassword)
    $deadline = (Get-Date).AddMinutes(15)
    while (-not $session -and (Get-Date) -lt $deadline) {
        try {
            $session = New-PSSession -VMName $guestName -Credential $credential
            $firstBootReady = Invoke-Command -Session $session -ArgumentList $plan.name -ScriptBlock {
                param($ExpectedDnsName)
                (Test-Path -LiteralPath 'C:\Windows\Setup\Scripts\firstboot.done') -and
                    [Net.Dns]::GetHostName() -eq $ExpectedDnsName
            }
            if ($firstBootReady -ne $true) {
                Remove-PSSession -Session $session
                $session = $null
                Write-Host 'Waiting for first-boot configuration and credential cleanup.'
                Start-Sleep -Seconds 20
            }
        }
        catch [System.Management.Automation.Remoting.PSRemotingTransportException] {
            if ($session) { Remove-PSSession -Session $session; $session = $null }
            Write-Host 'Waiting for PowerShell Direct / guest setup (or check the supplied existing-guest password).'
            Start-Sleep -Seconds 20
        }
    }
    if (-not $session) { throw 'PowerShell Direct / first-boot setup did not become ready in 15 minutes. Guest is preserved; inspect setup and retry with the correct password.' }
    $guest = Invoke-Command -Session $session -ArgumentList $plan.ip -ScriptBlock {
        param($ExpectedIp)
        $ErrorActionPreference = 'Stop'
        $os = Get-CimInstance Win32_OperatingSystem
        $ip = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object IPAddress -eq $ExpectedIp)
        $gateway = @(Get-NetRoute -AddressFamily IPv4 | Where-Object DestinationPrefix -eq '0.0.0.0/0')
        $dns = @(Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object InterfaceIndex -eq $ip[0].InterfaceIndex)
        $user = Get-LocalUser -Name labadmin
        $administrators = @(Get-LocalGroupMember -SID 'S-1-5-32-544')
        $policy = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
        [pscustomobject]@{
            computerName = $env:COMPUTERNAME; dnsHostName = [Net.Dns]::GetHostName(); build = $os.BuildNumber; caption = $os.Caption
            ipv4 = @($ip | ForEach-Object IPAddress); prefix = @($ip | ForEach-Object PrefixLength)
            gateway = @($gateway | ForEach-Object NextHop); dns = @($dns | ForEach-Object ServerAddresses)
            internet443 = (Test-NetConnection -ComputerName login.microsoftonline.com -Port 443 -InformationLevel Quiet -WarningAction SilentlyContinue)
            firstBoot = (Test-Path -LiteralPath 'C:\Windows\Setup\Scripts\firstboot.done')
            answerFiles = @(Get-ChildItem -LiteralPath 'C:\Windows\Panther' -Filter '*unattend*.xml' -Recurse -File).Count
            userEnabled = $user.Enabled; passwordNeverExpires = ($null -eq $user.PasswordExpires)
            isAdmin = ($user.SID.Value -in @($administrators | ForEach-Object { $_.SID.Value }))
            updateMode = $policy.AUOptions; noAutoUpdate = $policy.NoAutoUpdate
            noAutoReboot = $policy.NoAutoRebootWithLoggedOnUsers; timeZone = (Get-TimeZone).Id
        }
    }
    if ($guest.computerName -ne $plan.unattendName -or $guest.dnsHostName -ne $plan.name -or
        $guest.build -ne $plan.build -or $guest.caption -notlike "*Windows Server $($plan.year) Standard Evaluation*" -or
        @($guest.ipv4).Count -ne 1 -or $guest.ipv4[0] -ne $plan.ip -or @($guest.prefix).Count -ne 1 -or $guest.prefix[0] -ne 24 -or
        @($guest.gateway).Count -ne 1 -or $guest.gateway[0] -ne '192.168.100.1' -or
        (@($guest.dns) -join ',') -ne '8.8.8.8,1.1.1.1' -or $guest.internet443 -ne $true -or
        $guest.firstBoot -ne $true -or $guest.answerFiles -ne 0 -or $guest.userEnabled -ne $true -or
        $guest.passwordNeverExpires -ne $true -or $guest.isAdmin -ne $true -or
        $guest.updateMode -ne 2 -or $guest.noAutoUpdate -ne 0 -or $guest.noAutoReboot -ne 1 -or $guest.timeZone -ne 'SE Asia Standard Time') {
        throw 'Guest OS/network/policy/credential-cleanup verification failed. VM is preserved, not rebuilt. Inspect it through Hyper-V Manager / PowerShell Direct.'
    }
    Write-Output ('ARCMONITOR_GUEST_RESULT=' + (@{
        ok = $true; runId = $RunId; hostName = $ExpectedComputerName; guestName = $guestName
        ipv4 = $plan.ip; memoryGB = $plan.memoryGB; cpu = 4; mediaSha256 = $mediaHash; existingGuest = [bool]$existing.Count
    } | ConvertTo-Json -Compress))
}
catch {
    $message = $_.Exception.Message
    if ($GuestPassword) {
        $message = $message.Replace($GuestPassword, '[redacted]').Replace([Security.SecurityElement]::Escape($GuestPassword), '[redacted]')
    }
    Write-Output ('ARCMONITOR_GUEST_RESULT=' + (@{ ok = $false; runId = $RunId; error = $message } | ConvertTo-Json -Compress))
    throw $message
}
finally {
    try {
        if ($session) { Remove-PSSession -Session $session }
    }
    finally {
        if ($securePassword) { $securePassword.Dispose() }
        $credential = $null
        $GuestPassword = $null
    }
}
