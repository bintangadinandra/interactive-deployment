[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Configuration,
    [Parameter(Mandatory = $true)][ValidateRange(6, 10)][int]$Checkpoint,
    [switch]$RefreshHostStep,
    [switch]$SkipArcProbe,
    [switch]$SelectGuests,
    [switch]$UseBlobTransfer,
    [switch]$UseRunCommandTransfer,
    [ValidateSet('Full', 'CpuOnly')][string]$WorkloadMode,
    [ValidateSet('malaysiawest', 'southeastasia')][string]$SqlArcRegion
)
$ErrorActionPreference = 'Stop'
if ($SkipArcProbe -and $Checkpoint -ne 7) { throw '-SkipArcProbe is supported only for checkpoint 7.' }
if ($SelectGuests -and $Checkpoint -ne 6) { throw '-SelectGuests is supported only for checkpoint 6.' }
if ($WorkloadMode -and $Checkpoint -ne 8) { throw '-WorkloadMode is supported only for checkpoint 8.' }
if ($UseBlobTransfer -and $Checkpoint -notin 6, 7, 8, 10) { throw '-UseBlobTransfer applies only to host checkpoints 6, 7, 8 and 10.' }
if ($UseRunCommandTransfer -and $Checkpoint -notin 6, 7, 8, 10) { throw '-UseRunCommandTransfer applies only to host checkpoints 6, 7, 8 and 10.' }
if ($UseBlobTransfer -and $UseRunCommandTransfer) { throw 'Choose either -UseBlobTransfer or -UseRunCommandTransfer, not both.' }
$root = Split-Path -Parent $PSScriptRoot
. "$root\shared\Common.ps1"
. "$root\shared\PhaseTwo.ps1"
. "$root\shared\Monitoring.ps1"
foreach ($key in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
    if (-not (Test-DeploymentInput $key $Configuration[$key])) { throw "Invalid phase-two configuration: $key." }
}
$sub = $Configuration.subscriptionId
$rg = $Configuration.resourceGroup
$prefix = $Configuration.resourcePrefix
$base = Join-Path $root ".local\$sub\$rg\$prefix"
$phaseRoot = Join-Path $base 'phase-two'
$bundle = Join-Path $phaseRoot 'bundle'
$planPath = Join-Path $bundle 'plan.json'
$statePath = Join-Path $phaseRoot "$Checkpoint-state.json"
$state = [ordered]@{ checkpoint = $Checkpoint; status = 'InProgress'; updatedUtc = [datetime]::UtcNow.ToString('o') }
$groupId = "/subscriptions/$sub/resourceGroups/$rg"
function Assert-PreviousCheckpoint([int]$Number) {
    $path = Join-Path $phaseRoot "$Number-state.json"
    if (-not (Test-Path -LiteralPath $path)) { throw "Complete local checkpoint $Number first." }
    $previous = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    if ($previous.status -ne 'Completed' -or $previous.bundleId -ne $plan.bundleId) { throw "Local checkpoint $Number is not Completed for this bundle." }
    Assert-PhaseTwoSelection $previous $plan
}
try {
    Write-Host "Checkpoint ${Checkpoint}: checking Azure sign-in and live host configuration..."
    $account = Invoke-DeploymentAz $sub @('account', 'show', '-o', 'json') | ConvertFrom-Json
    if ($account.id -ne $sub -or $account.state -ne 'Enabled') { throw 'Wrong or disabled Azure subscription.' }
    $hostId = "$groupId/providers/Microsoft.Compute/virtualMachines/vm-$prefix"
    $hostVm = Get-DeploymentVmResource $sub $hostId
    if ($hostVm.id -ne $hostId -or $hostVm.location -ne $Configuration.region -or
        $hostVm.tags.managedBy -ne 'interactive-deployment' -or $hostVm.tags.labPrefix -ne $prefix -or
        $hostVm.properties.hardwareProfile.vmSize -ne $Configuration.hostVmSize -or
        $hostVm.properties.osProfile.computerName -ne "vm-$prefix") { throw 'Live host identity, ownership, region or size differs from the configuration.' }
    if (Test-Path -LiteralPath $planPath) {
        $plan = Get-Content -LiteralPath $planPath -Raw | ConvertFrom-Json
        foreach ($key in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
            if ($plan.$key -ne $Configuration[$key]) { throw "Existing phase-two bundle configuration mismatch: $key." }
        }
        if ($plan.tenantId -ne $account.tenantId) { throw 'Bundle belongs to another tenant.' }
    }
    else {
        if ($Checkpoint -ne 6) { throw 'Start with checkpoint 6 to prepare the host bundle.' }
        $plan = [pscustomobject]@{
            bundleId = [guid]::NewGuid().ToString('N'); subscriptionId = $sub; resourceGroup = $rg
            region = $Configuration.region; resourcePrefix = $prefix; hostVmSize = $Configuration.hostVmSize
            tenantId = $account.tenantId; hostName = "vm-$prefix"; sqlArcRegion = $(if ($SqlArcRegion) { $SqlArcRegion } else { 'malaysiawest' })
            requests = [pscustomobject]@{}; arcVerifiedUtc = $null; monitoringVerifiedUtc = $null
        }
    }
    $state.bundleId = $plan.bundleId
    $isNewPlan = -not (Test-Path -LiteralPath $planPath)
    if ($plan.selectionRevision) { $state.selectionRevision = $plan.selectionRevision }
    $null = @(Get-PhaseTwoMachines $plan)
    if ($Checkpoint -gt 6) { Assert-PreviousCheckpoint ($Checkpoint - 1) }
    $mode = if ($WorkloadMode) {
        if ($WorkloadMode -eq 'CpuOnly') { 'CpuOnly' } else { 'Full' }
    } else { Get-PhaseTwoWorkloadMode $plan }
    if ($Checkpoint -ge 8 -and $mode -eq 'CpuOnly' -and 'RHEL94-GUEST' -in @(Get-PhaseTwoMachines $plan)) {
        throw 'CPU-only mode supports Windows guests only. Exclude RHEL using checkpoint 6 -SelectGuests, or use checkpoint 8 -WorkloadMode Full.'
    }
    if ($WorkloadMode -and $mode -ne (Get-PhaseTwoWorkloadMode $plan)) {
        $plan | Add-Member -NotePropertyName workloadMode -NotePropertyValue $mode -Force
        $RefreshHostStep = $true
    }
    $state.workloadMode = $mode
    if ($SqlArcRegion -and $SqlArcRegion -ne $plan.sqlArcRegion) {
        if ($Checkpoint -ne 7 -or -not $RefreshHostStep) {
            throw 'Changing an existing SQL Arc region requires checkpoint 7 with -SqlArcRegion and -RefreshHostStep. No plan change was saved.'
        }
        $machines = Invoke-DeploymentAz $sub @('connectedmachine', 'list', '-g', $rg, '-o', 'json') | ConvertFrom-Json
        if (@($machines | Where-Object name -eq 'SQL2019-GUEST').Count) {
            throw 'SQL2019-GUEST already has an Arc resource. Region changes require a separate reviewed migration; no disconnect, deletion or plan change was performed.'
        }
        $plan.sqlArcRegion = $SqlArcRegion
    }
    if ($Checkpoint -eq 6) {
        $hyperV = Get-Content -LiteralPath (Join-Path $base 'hyperv\state.json') -Raw | ConvertFrom-Json
        if ($hyperV.status -ne 'Completed' -or $hyperV.outputs.vmId -ne $hostId) { throw 'Complete checkpoint 3 for this host first.' }
        $jobs = Invoke-DeploymentAz $sub @('rest', '--method', 'get', '--url', "$hostId/runCommands?api-version=2024-07-01", '--query', 'value[].id', '-o', 'json') | ConvertFrom-Json
        foreach ($job in @($jobs)) {
            if (-not $job) { continue }
            $execution = Invoke-DeploymentAz $sub @('rest', '--method', 'get', '--url', $job, '--url-parameters', 'api-version=2024-07-01', '$expand=instanceView', '--query', 'properties.instanceView.executionState', '-o', 'tsv')
            if ($execution -notin 'Succeeded', 'Failed', 'TimedOut', 'Canceled') { throw 'A managed guest build is active or unknown. Finish it before checkpoint 6.' }
        }
        if ($isNewPlan -or $SelectGuests) {
            $response = Invoke-DeploymentAz $sub @('vm', 'run-command', 'invoke', '--resource-group', $rg, '--name', "vm-$prefix",
                '--command-id', 'RunPowerShellScript', '--scripts', "@$(Join-Path $root 'host\Get-PhaseTwoGuestInventory.ps1')",
                '--parameters', "ExpectedComputerName=vm-$prefix", '-o', 'json') | ConvertFrom-Json
            $lines = @($response.value | ForEach-Object { $_.message -split '\r?\n' } | Where-Object { $_.StartsWith('ARCMONITOR_INVENTORY=') })
            if ($lines.Count -ne 1 -or @($response.value | Where-Object { $_.code -notlike '*/succeeded' }).Count) { throw 'Guest discovery failed to return one successful inventory.' }
            $inventory = $lines[0].Substring('ARCMONITOR_INVENTORY='.Length) | ConvertFrom-Json
            if ($inventory.ok -ne $true -or $inventory.hostName -ne $plan.hostName) { throw "Guest discovery failed: $($inventory.error)" }
            $guests = @(Select-PhaseTwoGuests $inventory | Sort-Object)
            $current = @(Get-PhaseTwoMachines $plan | Where-Object { $_ -ne $plan.hostName } | Sort-Object)
            if ($isNewPlan -or -not $plan.selectionRevision -or @(Compare-Object $current $guests).Count) {
                $plan | Add-Member -NotePropertyName guests -NotePropertyValue $guests -Force
                $plan | Add-Member -NotePropertyName selectionRevision -NotePropertyValue ([guid]::NewGuid().ToString('N')) -Force
                $state.selectionRevision = $plan.selectionRevision
                $RefreshHostStep = $true
            }
        }
    }
    $state.machines = @(Get-PhaseTwoMachines $plan)
    if ($Checkpoint -eq 10) { Assert-PhaseTwoCpuParticipants $plan }
    if ($Checkpoint -in 7, 9) {
        foreach ($provider in 'Microsoft.HybridCompute', 'Microsoft.GuestConfiguration', 'Microsoft.HybridConnectivity', 'Microsoft.Insights') {
            Write-Host "Checking provider $provider..."
            $registration = Invoke-DeploymentAz $sub @('provider', 'show', '--namespace', $provider, '--query', 'registrationState', '-o', 'tsv')
            if ($registration -ne 'Registered') { throw "$provider must be registered by a subscription administrator. No provider/RBAC changes are automatic." }
        }
    }
    if ($Checkpoint -eq 7) {
        Write-Host "Arc participants: $($state.machines -join ', '). Primary region: $($plan.region); selected SQL uses $($plan.sqlArcRegion). Interactive device-code sign-ins may be required. No SQL PAYG, host reboot or VM-agent disable."
    }
    if ($Checkpoint -eq 9) {
        Invoke-PhaseTwoMonitoring -Plan $plan -Root $root -OutputDirectory $phaseRoot
        $plan.monitoringVerifiedUtc = [datetime]::UtcNow.ToString('o')
        Write-DeploymentJson $planPath $plan
        $state.status = 'Completed'
        return
    }
    $request = $plan.requests.PSObject.Properties["$Checkpoint"]
    $newRequest = -not $request -or $RefreshHostStep
    if ($newRequest) {
        $plan.requests | Add-Member -MemberType NoteProperty -Name "$Checkpoint" -Value ([guid]::NewGuid().ToString('N')) -Force
        if ($Checkpoint -le 7) {
            $plan.arcVerifiedUtc = $null; $plan.monitoringVerifiedUtc = $null
            $plan | Add-Member -NotePropertyName arcRunCommandVerification -NotePropertyValue 'NotVerified' -Force
        }
        if ($Checkpoint -eq 8) { $plan.monitoringVerifiedUtc = $null }
        # A fresh host request invalidates later local acceptance, without touching earlier deployment state.
        foreach ($later in (($Checkpoint + 1)..10 | Where-Object { $_ -gt $Checkpoint -and $_ -le 10 })) {
            $plan.requests.PSObject.Properties.Remove("$later")
            $laterPath = Join-Path $phaseRoot "$later-state.json"
            if (Test-Path -LiteralPath $laterPath) {
                $laterState = Get-Content -LiteralPath $laterPath -Raw | ConvertFrom-Json
                $laterState.status = 'NeedsReverification'
                Write-DeploymentJson $laterPath $laterState
            }
        }
        $alertStatePath = Join-Path $base 'alerts\state.json'
        if ($Checkpoint -le 8 -and (Test-Path -LiteralPath $alertStatePath)) {
            $alertState = Get-Content -LiteralPath $alertStatePath -Raw | ConvertFrom-Json
            $alertState.status = 'NeedsReverification'
            Write-DeploymentJson $alertStatePath $alertState
            Write-Warning 'Existing Azure alert rules remain active. Reverify monitoring and rerun checkpoint 11 to reconcile the selected participants; no alert resources are deleted automatically.'
        }
    }
    foreach ($directory in 'host', 'host\assets', 'shared', 'results') {
        New-Item -ItemType Directory -Path (Join-Path $bundle $directory) -Force | Out-Null
    }
    foreach ($file in 'Invoke-PhaseTwoHost.ps1', 'PhaseTwoWindows.ps1', 'PhaseTwoLinux.sh', 'PhaseTwoSql.ps1') {
        Copy-Item -LiteralPath (Join-Path $root "host\$file") -Destination (Join-Path $bundle "host\$file") -Force
    }
    foreach ($file in 'Common.ps1', 'PhaseTwo.ps1') {
        Copy-Item -LiteralPath (Join-Path $root "shared\$file") -Destination (Join-Path $bundle "shared\$file") -Force
    }
    $assets = Join-Path $root 'assets'
    foreach ($file in 'guest-sql.ps1', 'Install-LabSql2019.ps1', 'Install-LabSqlMemoryCollector.ps1', 'memory-collector.ps1',
        'Start-LabCpuScene.ps1', 'Measure-LabSqlLatency.ps1', 'install-rhel-observers.sh', 'storage\hv-storage-collector.py', 'storage\hv-storage-collector.service') {
        Copy-Item -LiteralPath (Join-Path $assets $file) -Destination (Join-Path $bundle 'host\assets') -Force
    }
    foreach ($linuxFile in Get-ChildItem (Join-Path $bundle 'host') -Recurse -File | Where-Object { $_.Extension -in '.sh', '.py', '.service' }) {
        $text = [IO.File]::ReadAllText($linuxFile.FullName).Replace("`r`n", "`n")
        [IO.File]::WriteAllText($linuxFile.FullName, $text, (New-Object Text.UTF8Encoding($false)))
    }
    Write-DeploymentJson $planPath $plan
    if ($Checkpoint -eq 8 -and @(Get-PhaseTwoWorkloads $plan).Count -eq 0) {
        $state.status = 'Completed'
        if ($mode -eq 'CpuOnly') {
            $state.workloads = 'Skipped'
            Write-Host 'CPU-only mode: application workloads are skipped. Selected Windows machines retain OS-level monitoring; no SQL engine or RHEL workload is claimed. Proceed to checkpoint 9.'
        }
        else {
            $state.workloads = 'NotApplicable'
            Write-Host 'No SQL or RHEL participants selected. Workload installation is NotApplicable; proceed to checkpoint 9.'
        }
        return
    }
    $receiptPath = Join-Path $bundle "results\$Checkpoint.json"
    if ($newRequest -and (Test-Path -LiteralPath $receiptPath)) {
        Move-Item -LiteralPath $receiptPath -Destination "$receiptPath.$([guid]::NewGuid().ToString('N')).previous"
    }
    if ($UseBlobTransfer) {
        $transfer = & (Join-Path $root 'Sync-DeploymentBundle.ps1') -Mode Receive -Checkpoint $Checkpoint -PlanPath $planPath -AllowMissing
        if ($transfer.status -in 'NotPublished', 'NotAvailable') { Write-Host "Blob receipt: $($transfer.status)." }
    }
    if ($UseRunCommandTransfer) {
        . "$root\shared\BundleTransfer.ps1"
        . "$root\shared\RunCommandTransfer.ps1"
        $transfer = Sync-RunCommandBundleTransfer $plan $Checkpoint $bundle $root (Join-Path $phaseRoot 'run-command-transfer')
        if ($transfer.status -eq 'NotAvailable') {
            $state.status = 'AwaitingHost'
            $state.transfer = @{ method = 'RunCommand'; bundlePath = $transfer.bundlePath }
            $hostPath = $transfer.bundlePath.Replace("'", "''")
            Write-Host 'Bundle is on the host. In its elevated, interactive Windows PowerShell console, run:'
            Write-Host "Set-Location '$hostPath'"
            Write-Host ".\host\Invoke-PhaseTwoHost.ps1 -Checkpoint $Checkpoint"
            Write-Host "Then rerun local checkpoint $Checkpoint with -UseRunCommandTransfer. Its receipt will be retrieved automatically; no Upload command is needed."
            return
        }
    }
    if (-not (Test-Path -LiteralPath $receiptPath)) {
        $state.status = 'AwaitingHost'
        if ($UseBlobTransfer) {
            $published = & (Join-Path $root 'Sync-DeploymentBundle.ps1') -Mode Publish -Checkpoint $Checkpoint -PlanPath $planPath
            $state.transfer = @{ accountName = $published.accountName; version = $published.version; manifestHash = $published.manifestHash }
            Write-Host "After the interactive host checkpoint, upload its receipt with Sync-DeploymentBundle.ps1 -Mode Upload -Checkpoint $Checkpoint -PlanPath <downloaded bundle>\plan.json -StorageAccount $($published.accountName)."
            Write-Host "Then rerun local checkpoint $Checkpoint with -UseBlobTransfer to retrieve and validate it."
            return
        }
        Write-Host "Copy this NON-SECRET bundle folder to the Hyper-V host via your approved transfer method: $bundle"
        Write-Host "On the host, elevated Windows PowerShell, from the bundle folder: .\host\Invoke-PhaseTwoHost.ps1 -Checkpoint $Checkpoint"
        Write-Host "Copy host results\$Checkpoint.json back to: $receiptPath"
        Write-Host "Then rerun local checkpoint $Checkpoint. Use -RefreshHostStep only to intentionally request a fresh host execution."
        return
    }
    $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
    Assert-PhaseTwoReceipt $receipt $plan $Checkpoint
    if ($Checkpoint -eq 8) {
        foreach ($part in (Get-PhaseTwoWorkloads $plan)) {
            if (-not $receipt.parts.$part) { throw "$part workload verification is required for this selection." }
        }
    }
    if ($Checkpoint -eq 7) {
        $state.arcRunCommandVerification = 'NotVerified'
        if ($SkipArcProbe) {
            Write-Warning 'Arc Run Command probes are explicitly skipped and will NOT be marked verified. Registration, scope, ownership and tag checks still apply to every selected participant.'
        }
        Write-Host 'Reading selected Arc registrations. Each participant will be checked in turn.'
        $cloud = Invoke-DeploymentAz $sub @('connectedmachine', 'list', '-g', $rg, '-o', 'json') | ConvertFrom-Json
        foreach ($machine in (Get-PhaseTwoMachines $plan)) {
            Write-Host "[$machine] Verifying registration and applying required tags..."
            $resource = @($cloud | Where-Object name -eq $machine)
            $location = if ($machine -eq 'SQL2019-GUEST') { $plan.sqlArcRegion } else { $plan.region }
            if ($resource.Count -ne 1 -or $resource[0].location -ne $location -or $resource[0].status -ne 'Connected' -or
                $resource[0].id -ne "$groupId/providers/Microsoft.HybridCompute/machines/$machine") { throw "$machine is not Connected in its intended Azure scope/region." }
            Assert-PhaseTwoOwnedResource $resource[0] $plan
            $tags = Get-PhaseTwoTags $plan
            if ($machine -in 'WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01') { $tags.cluster = 'WIN-CLUSTER-01' }
            $tagArgs = @($tags.Keys | ForEach-Object { "$_=$($tags[$_])" })
            $tagged = Invoke-DeploymentAz $sub (@('tag', 'update', '--resource-id', $resource[0].id, '--operation', 'Merge', '--tags') + $tagArgs + @('-o', 'json')) | ConvertFrom-Json
            foreach ($key in $tags.Keys) {
                if ($tagged.properties.tags.$key -cne $tags[$key]) { throw "Arc tag read-back failed for $machine / $key." }
            }
            if (-not $SkipArcProbe) { Invoke-PhaseTwoArcProbe $plan $machine }
        }
        $state.arcRunCommandVerification = if ($SkipArcProbe) { 'Skipped' } else { 'Verified' }
        $plan | Add-Member -MemberType NoteProperty -Name arcRunCommandVerification -Value $state.arcRunCommandVerification -Force
        $plan.arcVerifiedUtc = [datetime]::UtcNow.ToString('o')
        Write-DeploymentJson $planPath $plan
    }
    if ($Checkpoint -eq 10) {
        if ($receipt.seconds -lt 30 -or $receipt.seconds -gt 900 -or -not $receipt.startedUtc) { throw 'CPU scene receipt lacks a bounded observation window.' }
        Write-Host "CPU observation window: $($receipt.startedUtc) through $($receipt.completedUtc). This proves execution/cleanup, not a particular contention threshold."
    }
    $state.status = 'Completed'
    $state.receipt = $receipt
    Write-Host "Checkpoint $Checkpoint verified and saved for: $($state.machines -join ', ')."
}
catch { $state.status = 'Failed'; $state.error = $_.Exception.Message; throw }
finally {
    $state.updatedUtc = [datetime]::UtcNow.ToString('o')
    Write-DeploymentJson $statePath $state
}
