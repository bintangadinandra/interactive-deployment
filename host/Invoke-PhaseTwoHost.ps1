[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet(6, 7, 8, 10)][int]$Checkpoint,
    [string]$PlanPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'plan.json'),
    [ValidateSet('All', 'SQL', 'RHEL')][string]$Workload = 'All',
    [ValidateSet('EnterpriseCore', 'Developer')][string]$SqlEdition = 'EnterpriseCore',
    [switch]$UseServicePrincipal,
    [switch]$MeasureSqlLatency,
    [ValidateRange(30, 900)][int]$Seconds = 240
)
$ErrorActionPreference = 'Stop'
if ($UseServicePrincipal -and $Checkpoint -ne 7) { throw '-UseServicePrincipal applies only to host checkpoint 7.' }
if ($MeasureSqlLatency -and $Checkpoint -ne 10) { throw '-MeasureSqlLatency applies only to host checkpoint 10.' }
$bundle = Split-Path -Parent $PSScriptRoot
. "$bundle\shared\Common.ps1"
. "$bundle\shared\PhaseTwo.ps1"
$plan = Get-Content -LiteralPath $PlanPath -Raw | ConvertFrom-Json
if ($MeasureSqlLatency -and (Get-PhaseTwoWorkloadMode $plan) -eq 'CpuOnly') {
    throw '-MeasureSqlLatency is not supported in CpuOnly mode; it requires the existing Full SQL workload.'
}
if ($MeasureSqlLatency) { . "$PSScriptRoot\assets\Measure-LabSqlLatency.ps1" }
if (-not $plan.requests."$Checkpoint") { throw 'First run this checkpoint on your PC and copy the refreshed bundle.' }
if ($env:COMPUTERNAME -ne $plan.hostName) { throw "Run inside $($plan.hostName), not this computer." }
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Use an elevated Windows PowerShell console.' }
foreach ($key in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
    if (-not (Test-DeploymentInput $key $plan.$key)) { throw "Invalid plan setting: $key." }
}
if ($plan.hostName -ne "vm-$($plan.resourcePrefix)" -or $plan.sqlArcRegion -notin 'malaysiawest', 'southeastasia') { throw 'Unexpected host or SQL Arc region.' }
if (-not (Test-DeploymentInput subscriptionId $plan.tenantId) -or $plan.bundleId -cnotmatch '^[a-f0-9]{32}$') { throw 'Invalid bundle or tenant identity.' }
$results = Join-Path $bundle 'results'
$receiptPath = Join-Path $results "$Checkpoint.json"
$receipt = [ordered]@{
    checkpoint = $Checkpoint; status = 'InProgress'; bundleId = $plan.bundleId
    requestId = $plan.requests."$Checkpoint"; hostName = $plan.hostName
    machines = @(Get-PhaseTwoMachines $plan); completedUtc = $null; parts = @{}
}
if ($plan.selectionRevision) { $receipt.selectionRevision = $plan.selectionRevision }
$workloads = @(Get-PhaseTwoWorkloads $plan)
if ($Checkpoint -eq 8 -and (Test-Path -LiteralPath $receiptPath)) {
    $prior = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
    if ($prior.requestId -eq $receipt.requestId -and $prior.bundleId -eq $plan.bundleId -and
        $prior.selectionRevision -ceq $plan.selectionRevision) {
        foreach ($part in $workloads) {
            if ($prior.parts.$part -and ([datetime]::UtcNow - [datetime]$prior.parts.$part).TotalHours -lt 24) {
                $receipt.parts[$part] = $prior.parts.$part
                if ($part -eq 'SQL') { $receipt.sqlEdition = if ($prior.sqlEdition) { $prior.sqlEdition } else { 'EnterpriseCore' } }
            }
        }
    }
}
$credentials = @{}
$servicePrincipalCredential = $null
$servicePrincipalSecret = $null
function Get-PhaseTwoCredential([string]$Machine) {
    if (-not $credentials.ContainsKey($Machine)) {
        $credentials[$Machine] = Get-Credential -UserName labadmin -Message "Existing password for $Machine (not stored)"
        if (-not $credentials[$Machine]) { throw 'Guest credential prompt cancelled.' }
    }
    return $credentials[$Machine]
}
function Invoke-WindowsAction([string]$Machine, [string]$Action) {
    $ip = switch ($Machine) {
        'WIN2019-GUEST' { '192.168.100.11' }; 'WIN2022-GUEST' { '192.168.100.12' }
        'WIN2025-GUEST-01' { '192.168.100.13' }; 'SQL2019-GUEST' { '192.168.100.15' }
        default { '' }
    }
    $location = if ($Machine -eq 'SQL2019-GUEST') { $plan.sqlArcRegion } else { $plan.region }
    $arguments = @($Action, $Machine, $ip, $plan.subscriptionId, $plan.tenantId, $plan.resourceGroup, $location, $plan.resourcePrefix)
    if ($Action -eq 'Arc' -and $servicePrincipalCredential) { $arguments += $servicePrincipalCredential }
    if ($Machine -eq $plan.hostName) {
        & "$PSScriptRoot\PhaseTwoWindows.ps1" @arguments
    }
    else {
        Invoke-Command -VMName $Machine -Credential (Get-PhaseTwoCredential $Machine) `
            -FilePath "$PSScriptRoot\PhaseTwoWindows.ps1" -ArgumentList $arguments | Out-Host
    }
}
function Invoke-LinuxAction([string]$Action) {
    if (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue) -or -not (Get-Command scp.exe -ErrorAction SilentlyContinue)) {
        throw 'Install the Windows OpenSSH Client optional capability on this host, then retry.'
    }
    $remote = ".arcmonitor-$($plan.bundleId)"
    Write-Host 'Verify the SSH host-key fingerprint against the RHEL console before accepting it. SSH and sudo may request credentials.'
    & ssh.exe -o StrictHostKeyChecking=ask labadmin@192.168.100.14 "mkdir -p $remote/assets"
    if ($LASTEXITCODE -ne 0) { throw 'RHEL SSH directory preparation failed.' }
    & scp.exe -o StrictHostKeyChecking=yes "$PSScriptRoot\PhaseTwoLinux.sh" "labadmin@192.168.100.14:${remote}/"
    if ($LASTEXITCODE -ne 0) { throw 'RHEL script copy failed.' }
    foreach ($asset in 'install-rhel-observers.sh', 'hv-storage-collector.py', 'hv-storage-collector.service') {
        & scp.exe -o StrictHostKeyChecking=yes "$PSScriptRoot\assets\$asset" "labadmin@192.168.100.14:${remote}/assets/"
        if ($LASTEXITCODE -ne 0) { throw "RHEL asset copy failed: $asset." }
    }
    # Resource group names allow shell metacharacters, so quote every positional value.
    $linuxArgs = (@($Action, $plan.subscriptionId, $plan.tenantId, $plan.resourceGroup, $plan.region, $plan.resourcePrefix) | ForEach-Object { "'$_'" }) -join ' '
    & ssh.exe -t -o StrictHostKeyChecking=yes labadmin@192.168.100.14 "sudo bash $remote/PhaseTwoLinux.sh $linuxArgs"
    if ($LASTEXITCODE -ne 0) { throw "RHEL $Action failed. No successful receipt will be written." }
}
function Assert-HostEstate {
    if (-not (Get-WindowsFeature Hyper-V).Installed) { throw 'Hyper-V is not installed.' }
    if ((Get-VMSwitch VmNAT).SwitchType -ne 'Internal' -or (Get-NetNat LocalNAT).InternalIPInterfaceAddressPrefix -ne '192.168.100.0/24') {
        throw 'Hyper-V switch/NAT differs from the lab plan.'
    }
    foreach ($machine in (Get-PhaseTwoMachines $plan | Where-Object { $_ -ne $plan.hostName })) {
        $vm = Get-VM -Name $machine
        $ram = if ($machine -eq 'SQL2019-GUEST') { 12GB } else { 8GB }
        if ($vm.State -ne 'Running' -or $vm.Generation -ne 2 -or $vm.ProcessorCount -ne 4 -or
            $vm.MemoryStartup -ne $ram -or $vm.DynamicMemoryEnabled -or $vm.AutomaticStopAction -ne 'Save' -or
            $vm.AutomaticStartAction -ne 'Start' -or
            @(Get-VMNetworkAdapter -VMName $machine).Count -ne 1 -or
            @(Get-VMNetworkAdapter -VMName $machine | Where-Object SwitchName -ne 'VmNAT').Count) {
            throw "$machine differs from the running, static-memory lab configuration. No automatic repair is performed."
        }
    }
}
function Install-SqlWorkload {
    $machine = 'SQL2019-GUEST'
    $credential = Get-PhaseTwoCredential $machine
    $session = New-PSSession -VMName $machine -Credential $credential
    try {
        $drives = @(Get-VMHardDiskDrive -VMName $machine)
        foreach ($drive in $drives) {
            if ($drive.Path -notin @('F:\VMs\SQL2019-GUEST.vhdx', 'F:\VMs\SQL2019-GUEST-data.vhdx', 'F:\VMs\SQL2019-GUEST-log.vhdx')) {
                throw 'Unexpected attached SQL disk. Inspect before any disk preparation.'
            }
        }
        if ((Get-Volume -DriveLetter F).SizeRemaining -lt 110GB) { throw 'Need at least 110 GiB free on host F: for SQL data/log/media headroom.' }
        foreach ($item in @(@('data', 64, 1), @('log', 32, 2))) {
            $path = "F:\VMs\SQL2019-GUEST-$($item[0]).vhdx"
            $attached = @($drives | Where-Object Path -eq $path)
            if (Test-Path -LiteralPath $path) {
                if ($attached.Count -ne 1 -or (Get-VHD $path).Size -ne ($item[1] * 1GB)) {
                    throw "Existing or orphan SQL disk $path differs. No automatic attachment or replacement."
                }
            }
            else {
                if (@($drives | Where-Object { $_.ControllerType -eq 'SCSI' -and $_.ControllerNumber -eq 0 -and $_.ControllerLocation -eq $item[2] }).Count) {
                    throw 'Planned SQL SCSI slot is occupied.'
                }
                New-VHD -Path $path -Dynamic -SizeBytes ($item[1] * 1GB) | Out-Null
                Add-VMHardDiskDrive -VMName $machine -ControllerType SCSI -ControllerNumber 0 -ControllerLocation $item[2] -Path $path
            }
        }
        $guestRoot = 'C:\ArcMonitorPhaseTwo'
        Invoke-Command -Session $session -ScriptBlock { New-Item C:\ArcMonitorPhaseTwo\assets -ItemType Directory -Force | Out-Null }
        Copy-Item -LiteralPath "$PSScriptRoot\PhaseTwoSql.ps1" -Destination $guestRoot -ToSession $session -Force
        foreach ($asset in 'guest-sql.ps1', 'Install-LabSql2019.ps1', 'Install-LabSqlMemoryCollector.ps1', 'memory-collector.ps1') {
            Copy-Item -LiteralPath "$PSScriptRoot\assets\$asset" -Destination "$guestRoot\assets" -ToSession $session -Force
        }
        $installed = Invoke-Command -Session $session -ScriptBlock { [bool](Get-Service MSSQLSERVER -ErrorAction SilentlyContinue) }
        if (-not $installed) {
            $media = Read-Host "Full host path to your authorized SQL Server 2019 or newer $SqlEdition ISO"
            if ([IO.Path]::GetExtension($media) -ne '.iso' -or -not (Test-Path -LiteralPath $media -PathType Leaf)) { throw 'SQL ISO not found.' }
            $hash = (Get-FileHash -LiteralPath $media -Algorithm SHA256).Hash
            $guestHash = Invoke-Command -Session $session -ScriptBlock {
                if (Test-Path C:\ArcMonitorPhaseTwo\sql2019.iso) { (Get-FileHash C:\ArcMonitorPhaseTwo\sql2019.iso -Algorithm SHA256).Hash }
            }
            if ($hash -ne $guestHash) {
                Copy-Item -LiteralPath $media -Destination "$guestRoot\sql2019.iso" -ToSession $session -Force
                $copiedHash = Invoke-Command -Session $session -ScriptBlock { (Get-FileHash C:\ArcMonitorPhaseTwo\sql2019.iso -Algorithm SHA256).Hash }
                if ($copiedHash -ne $hash) { throw 'SQL media copy hash differs.' }
            }
        }
        $password = Read-Host 'HvSqlCollector password (use the EXISTING password on a rerun)' -AsSecureString
        try {
            Invoke-Command -Session $session -ScriptBlock {
                param($Password, $Edition)
                & C:\ArcMonitorPhaseTwo\PhaseTwoSql.ps1 -MediaIso C:\ArcMonitorPhaseTwo\sql2019.iso -CollectorPassword $Password -SqlEdition $Edition
            } -ArgumentList $password, $SqlEdition | Out-Host
        }
        finally { if ($password) { $password.Dispose() } }
    }
    finally { Remove-PSSession $session }
}
try {
    Assert-HostEstate
    switch ($Checkpoint) {
        6 {
            foreach ($machine in (Get-PhaseTwoMachines $plan | Where-Object { $_ -ne 'RHEL94-GUEST' })) { Invoke-WindowsAction $machine Verify }
            if ('RHEL94-GUEST' -in @(Get-PhaseTwoMachines $plan)) { Invoke-LinuxAction Verify }
            Write-Host 'Outer-host Arc is evaluation-only. This applies IMDS egress blocks on the selected participants; no agent disable or restart.'
            if ((Read-Host 'Type PREPARE to approve metadata protection') -cne 'PREPARE') { throw 'Preparation not approved.' }
            foreach ($machine in (Get-PhaseTwoMachines $plan | Where-Object { $_ -ne 'RHEL94-GUEST' })) { Invoke-WindowsAction $machine Prepare }
            if ('RHEL94-GUEST' -in @(Get-PhaseTwoMachines $plan)) { Invoke-LinuxAction Prepare }
        }
        7 {
            $previous = Get-Content -LiteralPath (Join-Path $results '6.json') -Raw | ConvertFrom-Json
            Assert-PhaseTwoReceipt $previous $plan 6
            if ($UseServicePrincipal -and 'RHEL94-GUEST' -in @(Get-PhaseTwoMachines $plan)) {
                throw '-UseServicePrincipal currently supports Windows participants only. Keep the existing device-code flow for RHEL or onboard it separately using an approved method.'
            }
            $authentication = if ($UseServicePrincipal) { 'an approved service principal' } else { 'interactive device-code sign-in' }
            if ((Read-Host "Type ONBOARD to install/connect selected Arc agents using $authentication") -cne 'ONBOARD') { throw 'Onboarding not approved.' }
            if ($UseServicePrincipal) {
                $clientId = ([string](Read-Host 'Service principal Application (client) ID, not a managed identity')).Trim()
                if (-not (Test-DeploymentInput subscriptionId $clientId)) { throw 'Service principal Application (client) ID must be a GUID.' }
                $servicePrincipalSecret = Read-Host 'Service principal client secret VALUE (not Secret ID; not stored in the bundle)' -AsSecureString
                if (-not $servicePrincipalSecret -or $servicePrincipalSecret.Length -eq 0) { throw 'A non-empty service principal client secret is required.' }
                $servicePrincipalCredential = New-Object Management.Automation.PSCredential($clientId, $servicePrincipalSecret)
            }
            foreach ($machine in (Get-PhaseTwoMachines $plan | Where-Object { $_ -ne 'RHEL94-GUEST' })) { Invoke-WindowsAction $machine Prepare }
            if ('RHEL94-GUEST' -in @(Get-PhaseTwoMachines $plan)) { Invoke-LinuxAction Prepare }
            foreach ($machine in (Get-PhaseTwoMachines $plan | Where-Object { $_ -ne 'RHEL94-GUEST' })) { Invoke-WindowsAction $machine Arc }
            if ('RHEL94-GUEST' -in @(Get-PhaseTwoMachines $plan)) { Invoke-LinuxAction Arc }
        }
        8 {
            if (-not $plan.arcVerifiedUtc -or ([datetime]::UtcNow - [datetime]$plan.arcVerifiedUtc).TotalHours -gt 24) {
                throw 'First complete local checkpoint 7 and copy its refreshed bundle (Arc verification expires after 24 hours).'
            }
            if ($Workload -ne 'All' -and $Workload -notin $workloads) { throw "Workload $Workload is not selected in this bundle." }
            if ($workloads.Count -eq 0) {
                if ((Get-PhaseTwoWorkloadMode $plan) -eq 'CpuOnly') {
                    $receipt.workloads = 'Skipped'
                    Write-Host 'CPU-only mode: application workloads are skipped; no SQL engine or RHEL workload is claimed.'
                }
                else {
                    $receipt.workloads = 'NotApplicable'
                    Write-Host 'No SQL or RHEL participants selected. No workload installation required.'
                }
                break
            }
            Write-Host "Uses authorized SQL Server 2019 or newer $SqlEdition media and your configured RHEL repositories. SQL licensing is your responsibility. No SQL Arc PAYG enrollment is performed."
            if ('SQL' -in $workloads -and $SqlEdition -eq 'Developer' -and $Workload -in 'All', 'SQL') {
                Write-Warning 'Developer Edition is restricted to non-production development/testing. This is not an Enterprise Core licensing demonstration.'
            }
            if ('SQL' -in $workloads -and $Workload -in 'All', 'SQL') {
                Write-Host 'WORKLOADS also approves ensuring Log on as a batch job for SQL2019-GUEST\HvSqlCollector only; existing rights and deny policies are preserved.'
            }
            if ((Read-Host 'Type WORKLOADS to approve package installation, SQL disks, SQL license terms, and collectors') -cne 'WORKLOADS') { throw 'Workloads not approved.' }
            if ('SQL' -in $workloads -and $Workload -in 'All', 'SQL') {
                $receipt.parts.Remove('SQL')
                $receipt.Remove('sqlEdition')
                Install-SqlWorkload
                $receipt.parts.SQL = [datetime]::UtcNow.ToString('o')
                $receipt.sqlEdition = $SqlEdition
            }
            if ('RHEL' -in $workloads -and $Workload -in 'All', 'RHEL') { Invoke-LinuxAction Workload; $receipt.parts.RHEL = [datetime]::UtcNow.ToString('o') }
            if (@($workloads | Where-Object { -not $receipt.parts[$_] }).Count) {
                $receipt.status = 'AwaitingWorkloads'
                Write-Host 'Selected workload verified. Run the other workload with the same bundle before returning the receipt.'
                return
            }
        }
        10 {
            Assert-PhaseTwoCpuParticipants $plan
            if (-not $plan.monitoringVerifiedUtc) {
                throw 'Monitoring has not been verified in this bundle. Complete local checkpoint 9, then prepare checkpoint 10 and copy the bundle.'
            }
            $logical = (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
            if ($plan.hostVmSize -notin 'Standard_E8s_v6', 'Standard_E8s_v7' -or $logical -ne 8) { throw 'This 12-worker scene requires the planned E8 host with eight logical processors. No automatic resize or heavier scene.' }
            $cpuOnly = (Get-PhaseTwoWorkloadMode $plan) -eq 'CpuOnly'
            if ($MeasureSqlLatency -and $cpuOnly) { throw '-MeasureSqlLatency is not supported in CpuOnly mode.' }
            $hasRhel = 'RHEL94-GUEST' -in @(Get-PhaseTwoMachines $plan)
            $receipt.workloadMode = Get-PhaseTwoWorkloadMode $plan
            $verifyObserver = {
                param([bool]$CpuOnly)
                if ($env:COMPUTERNAME -ne 'SQL2019-GUEST') { throw 'The passive observer must be SQL2019-GUEST.' }
                if (-not $CpuOnly -and (Get-Service MSSQLSERVER).Status -ne 'Running') {
                    throw 'SQL must remain running during the demonstration.'
                }
            }
            $sqlSession = New-PSSession -VMName SQL2019-GUEST -Credential (Get-PhaseTwoCredential SQL2019-GUEST)
            try {
                Invoke-Command -Session $sqlSession -ScriptBlock $verifyObserver -ArgumentList $cpuOnly
                if ($cpuOnly) {
                    Write-Host "Runs four bounded workers on each of three Windows guests for $Seconds seconds. SQL2019-GUEST is a passive Windows observer, not a verified SQL server. No RHEL workload is required."
                }
                else {
                    if ($hasRhel) {
                        Invoke-LinuxAction VerifyWorkload
                        if (-not $MeasureSqlLatency) { Write-Host "Runs four bounded workers on each of three Windows guests for $Seconds seconds. SQL is not loaded; RHEL stays the light victim." }
                    }
                    else {
                        if (-not $MeasureSqlLatency) { Write-Host "Runs four bounded workers on each of three Windows guests for $Seconds seconds. SQL stays running as a passive observer; no RHEL is selected." }
                    }
                }
                if ((Read-Host "Type LOAD to approve CPU contention for $Seconds seconds") -cne 'LOAD') { throw 'CPU scene not approved.' }
                $receipt.startedUtc = [datetime]::UtcNow.ToString('o')
                if ($MeasureSqlLatency) {
                    Write-Host 'Opt-in synthetic SQL latency: warm-up excluded, quiet baseline, verified neighbouring load, then recovery. No guaranteed slowdown.'
                    try {
                        Initialize-LabSqlLatency -Session $sqlSession
                        Invoke-LabSqlLatencyPhase -Session $sqlSession -Phase Baseline
                        & "$PSScriptRoot\assets\Start-LabCpuScene.ps1" -ExpectedHostName $plan.hostName -Seconds $Seconds -LoadStarted {
                            param([datetime]$DeadlineUtc)
                            Invoke-LabSqlLatencyPhase -Session $sqlSession -Phase Contention -DeadlineUtc $DeadlineUtc
                        }
                        Invoke-LabSqlLatencyPhase -Session $sqlSession -Phase Recovery
                    }
                    finally { $receipt.sqlLatency = Complete-LabSqlLatency -Session $sqlSession }
                }
                else {
                    & "$PSScriptRoot\assets\Start-LabCpuScene.ps1" -ExpectedHostName $plan.hostName -Seconds $Seconds
                }
                if (-not $cpuOnly -and $hasRhel) { Invoke-LinuxAction VerifyWorkload }
                Invoke-Command -Session $sqlSession -ScriptBlock $verifyObserver -ArgumentList $cpuOnly
                $receipt.seconds = $Seconds
            }
            finally { Remove-PSSession $sqlSession }
        }
    }
    $receipt.status = 'Completed'
    $receipt.completedUtc = [datetime]::UtcNow.ToString('o')
}
catch {
    $receipt.status = 'Failed'
    $receipt.error = $_.Exception.Message
    throw
}
finally {
    if ($servicePrincipalSecret) { $servicePrincipalSecret.Dispose() }
    foreach ($credential in $credentials.Values) { $credential.Password.Dispose() }
    Write-DeploymentJson -Path $receiptPath -Value $receipt
    Write-Host "Receipt: $receiptPath. Copy only this result file back to your PC bundle\results folder, then rerun the local checkpoint."
    Write-Host "For Blob transfers, instead use your bootstrap Sync-DeploymentBundle.ps1 -Mode Upload -Checkpoint $Checkpoint -PlanPath `"$bundle\plan.json`" -StorageAccount <published account>, then rerun the local checkpoint with -UseBlobTransfer."
    Write-Host 'For Run Command transfers, leave this receipt in place and rerun the local checkpoint with -UseRunCommandTransfer; no manual copy or Upload is needed.'
}
