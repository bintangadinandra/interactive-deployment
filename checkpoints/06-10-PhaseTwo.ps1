[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Configuration,
    [Parameter(Mandatory = $true)][ValidateRange(6, 10)][int]$Checkpoint,
    [switch]$RefreshHostStep,
    [switch]$SkipArcProbe,
    [ValidateSet('malaysiawest', 'southeastasia')][string]$SqlArcRegion
)
$ErrorActionPreference = 'Stop'
if ($SkipArcProbe -and $Checkpoint -ne 7) { throw '-SkipArcProbe is supported only for checkpoint 7.' }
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
    if ($Checkpoint -gt 6) { Assert-PreviousCheckpoint ($Checkpoint - 1) }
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
    }
    if ($Checkpoint -in 7, 9) {
        foreach ($provider in 'Microsoft.HybridCompute', 'Microsoft.GuestConfiguration', 'Microsoft.HybridConnectivity', 'Microsoft.Insights') {
            Write-Host "Checking provider $provider..."
            $registration = Invoke-DeploymentAz $sub @('provider', 'show', '--namespace', $provider, '--query', 'registrationState', '-o', 'tsv')
            if ($registration -ne 'Registered') { throw "$provider must be registered by a subscription administrator. No provider/RBAC changes are automatic." }
        }
    }
    if ($Checkpoint -eq 7) {
        Write-Host "Arc target: five machines in $($plan.region); SQL2019-GUEST in $($plan.sqlArcRegion). Six device-code sign-ins may be required. No SQL PAYG, host reboot or VM-agent disable."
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
        if ($Checkpoint -le 7) { $plan.arcVerifiedUtc = $null; $plan.monitoringVerifiedUtc = $null }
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
    $kit = Join-Path (Split-Path -Parent $root) 'lab-kit'
    foreach ($file in 'guest-sql.ps1', 'Install-LabSql2019.ps1', 'Install-LabSqlMemoryCollector.ps1', 'memory-collector.ps1',
        'Start-LabCpuScene.ps1', 'install-rhel-observers.sh', 'storage\hv-storage-collector.py', 'storage\hv-storage-collector.service') {
        Copy-Item -LiteralPath (Join-Path $kit $file) -Destination (Join-Path $bundle 'host\assets') -Force
    }
    foreach ($linuxFile in Get-ChildItem (Join-Path $bundle 'host') -Recurse -File | Where-Object { $_.Extension -in '.sh', '.py', '.service' }) {
        $text = [IO.File]::ReadAllText($linuxFile.FullName).Replace("`r`n", "`n")
        [IO.File]::WriteAllText($linuxFile.FullName, $text, (New-Object Text.UTF8Encoding($false)))
    }
    Write-DeploymentJson $planPath $plan
    $receiptPath = Join-Path $bundle "results\$Checkpoint.json"
    if ($newRequest -and (Test-Path -LiteralPath $receiptPath)) {
        Move-Item -LiteralPath $receiptPath -Destination "$receiptPath.$([guid]::NewGuid().ToString('N')).previous"
    }
    if (-not (Test-Path -LiteralPath $receiptPath)) {
        $state.status = 'AwaitingHost'
        Write-Host "Copy this NON-SECRET bundle folder to the Hyper-V host via your approved transfer method: $bundle"
        Write-Host "On the host, elevated Windows PowerShell, from the bundle folder: .\host\Invoke-PhaseTwoHost.ps1 -Checkpoint $Checkpoint"
        Write-Host "Copy host results\$Checkpoint.json back to: $receiptPath"
        Write-Host "Then rerun local checkpoint $Checkpoint. Use -RefreshHostStep only to intentionally request a fresh host execution."
        return
    }
    $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
    Assert-PhaseTwoReceipt $receipt $plan $Checkpoint
    if ($Checkpoint -eq 8 -and (-not $receipt.parts.SQL -or -not $receipt.parts.RHEL)) { throw 'SQL and RHEL workload verification are both required.' }
    if ($Checkpoint -eq 7) {
        $state.arcRunCommandVerification = 'NotVerified'
        if ($SkipArcProbe) {
            Write-Warning 'Arc Run Command probes are explicitly skipped and will NOT be marked verified. Registration, scope, ownership and tag checks still apply to all six machines.'
        }
        Write-Host 'Reading the six Arc registrations. Each machine will be checked in turn.'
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
    Write-Host "Checkpoint $Checkpoint verified and saved."
}
catch { $state.status = 'Failed'; $state.error = $_.Exception.Message; throw }
finally {
    $state.updatedUtc = [datetime]::UtcNow.ToString('o')
    Write-DeploymentJson $statePath $state
}
