param(
    [string]$MediaIso,
    [Security.SecureString]$CollectorPassword,
    [ValidateSet('EnterpriseCore', 'Developer')][string]$SqlEdition = 'EnterpriseCore'
)
$ErrorActionPreference = 'Stop'
if ($env:COMPUTERNAME -ne 'SQL2019-GUEST') { throw 'SQL workload may run only on SQL2019-GUEST.' }
. "$PSScriptRoot\assets\guest-sql.ps1"
if (Get-Service MSSQLSERVER -ErrorAction SilentlyContinue) {
    $existing = Invoke-LabSql "SELECT SERVERPROPERTY('Edition') AS Edition,SERVERPROPERTY('ProductMajorVersion') AS Major;"
    Assert-LabSql2019Edition -Edition $existing.Edition -Major $existing.Major -SqlEdition $SqlEdition
}
$restartMarker = Join-Path $PSScriptRoot 'sql-restart.json'
if (Test-Path -LiteralPath $restartMarker) {
    $previous = Get-Content -LiteralPath $restartMarker -Raw | ConvertFrom-Json
    if ($previous.bootUtc -eq (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')) {
        throw 'SQL setup requested a restart. Perform a planned guest-only restart before retrying.'
    }
    Remove-Item -LiteralPath $restartMarker -Force
}
foreach ($diskPlan in @(@('E', 'SQLDATA', 64), @('L', 'SQLLOG', 32))) {
    $letter = $diskPlan[0]
    $volume = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
    if (-not $volume) {
        $candidates = @(Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem -and $_.PartitionStyle -eq 'RAW' -and $_.Size -eq ($diskPlan[2] * 1GB) })
        if ($candidates.Count -ne 1) { throw "Expected exactly one blank $($diskPlan[2])-GiB disk for ${letter}:. No disk selected." }
        $disk = $candidates[0]
        Write-Host "Preparing blank SQL disk $($disk.Number) ($($diskPlan[2]) GiB) for ${letter}:."
        if ($disk.IsOffline) { Set-Disk -Number $disk.Number -IsOffline $false }
        if ($disk.IsReadOnly) { Set-Disk -Number $disk.Number -IsReadOnly $false }
        $ready = Get-Disk -Number $disk.Number
        if ($ready.IsOffline -or $ready.IsReadOnly -or $ready.IsBoot -or $ready.IsSystem -or
            $ready.PartitionStyle -ne 'RAW' -or $ready.Size -ne ($diskPlan[2] * 1GB) -or $ready.UniqueId -ne $disk.UniqueId) {
            throw "SQL disk $($disk.Number) is not the expected blank, online, writable disk. No initialization performed."
        }
        Initialize-Disk -Number $disk.Number -PartitionStyle GPT | Out-Null
        $partition = New-Partition -DiskNumber $disk.Number -UseMaximumSize -DriveLetter $letter
        $volume = Format-Volume -Partition $partition -FileSystem NTFS -AllocationUnitSize 65536 `
            -NewFileSystemLabel $diskPlan[1] -Confirm:$false
    }
    $partition = Get-Partition -DriveLetter $letter
    $disk = $partition | Get-Disk
    if ($volume.FileSystem -ne 'NTFS' -or $volume.FileSystemLabel -ne $diskPlan[1] -or
        $volume.AllocationUnitSize -ne 65536 -or $disk.Size -ne ($diskPlan[2] * 1GB) -or
        $disk.PartitionStyle -ne 'GPT' -or $disk.IsBoot -or $disk.IsSystem -or
        $disk.LogicalSectorSize -gt 4096 -or $disk.PhysicalSectorSize -gt 4096) {
        throw "Existing ${letter}: disk layout, label, filesystem or sector size differs. No reformat is permitted."
    }
}
& powercfg.exe /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c
if ($LASTEXITCODE -ne 0) { throw 'Cannot set SQL guest high-performance power plan.' }
if (-not (Get-Service MSSQLSERVER -ErrorAction SilentlyContinue)) {
    if (-not (Test-Path -LiteralPath $MediaIso)) { throw "Authorized SQL Server 2019 or newer $SqlEdition ISO has not been staged in the guest." }
    $mountedHere = $false
    try {
        $image = Get-DiskImage -ImagePath $MediaIso
        if (-not $image.Attached) { $image = Mount-DiskImage -ImagePath $MediaIso -PassThru; $mountedHere = $true }
        $media = @($image | Get-Volume | Where-Object DriveLetter)
        if ($media.Count -ne 1) { throw 'SQL ISO has no unique mounted volume.' }
        $installation = & "$PSScriptRoot\assets\Install-LabSql2019.ps1" -MediaPath "$($media[0].DriveLetter):\" -SqlEdition $SqlEdition
        if ($installation.RestartRequired -contains $true) {
            $marker = @{ bootUtc = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o') } | ConvertTo-Json
            [IO.File]::WriteAllText($restartMarker, $marker, (New-Object Text.UTF8Encoding($false)))
            throw 'SQL setup requested a restart. Perform a planned guest-only restart before retrying.'
        }
    }
    finally { if ($mountedHere) { Dismount-DiskImage -ImagePath $MediaIso | Out-Null } }
}
$sql = Invoke-LabSql "SELECT SERVERPROPERTY('Edition') AS Edition,SERVERPROPERTY('ProductMajorVersion') AS Major;"
Assert-LabSql2019Edition -Edition $sql.Edition -Major $sql.Major -SqlEdition $SqlEdition
if ((Get-Service MSSQLSERVER).Status -ne 'Running' -or (Get-Service SQLSERVERAGENT).Status -ne 'Running') {
    throw 'SQL engine and Agent must both be running.'
}
& "$PSScriptRoot\assets\Install-LabSqlMemoryCollector.ps1" -CollectorPassword $CollectorPassword
$latest = Get-ChildItem 'C:\HV-Demo\logs\sql-memory-*.json' | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
if (-not $latest -or $latest.LastWriteTimeUtc -lt [datetime]::UtcNow.AddMinutes(-2)) { throw 'SQL memory collector has no fresh log.' }
$null = (Get-Content -LiteralPath $latest.FullName -Tail 1) | ConvertFrom-Json
$pending = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
$pending = $pending -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
if ($pending -or (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager').PendingFileRenameOperations) {
    throw 'SQL guest has a pending restart. Schedule a guest-only maintenance restart, then rerun checkpoint 8. No automatic reboot performed.'
}
