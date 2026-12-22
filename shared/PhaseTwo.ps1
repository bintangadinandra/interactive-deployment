$ErrorActionPreference = 'Stop'

function Get-PhaseTwoMachines {
    param($Plan)
    $known = @('WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'RHEL94-GUEST', 'SQL2019-GUEST')
    if (-not $Plan.hostName) { throw 'Phase-two plan is missing its host identity.' }
    if ($Plan.selectionRevision -or $null -ne $Plan.guests) {
        $guests = @($Plan.guests)
        if ($Plan.selectionRevision -cnotmatch '^[a-f0-9]{32}$' -or $guests.Count -lt 1 -or
            @($guests | Select-Object -Unique).Count -ne $guests.Count -or
            @($guests | Where-Object { $_ -cnotin $known }).Count) {
            throw 'Invalid phase-two participant selection. Select one or more distinct known guests at checkpoint 6.'
        }
        return @($Plan.hostName) + $guests
    }
    return @($Plan.hostName) + $known
}

function Get-PhaseTwoWorkloadMode {
    param($Plan)
    if ($null -eq $Plan.workloadMode) { return 'Full' }
    if ($Plan.workloadMode -isnot [string] -or $Plan.workloadMode -cnotin 'Full', 'CpuOnly') {
        throw 'Invalid workload mode. Choose Full or CpuOnly at checkpoint 8.'
    }
    return $Plan.workloadMode
}

function Get-PhaseTwoWorkloads {
    param($Plan)
    $machines = @(Get-PhaseTwoMachines $Plan)
    if ((Get-PhaseTwoWorkloadMode $Plan) -eq 'CpuOnly') { return }
    if ('SQL2019-GUEST' -in $machines) { 'SQL' }
    if ('RHEL94-GUEST' -in $machines) { 'RHEL' }
}

function Assert-PhaseTwoSelection {
    param($Evidence, $Plan)
    if ($Plan.selectionRevision -and $Evidence.selectionRevision -cne $Plan.selectionRevision) {
        throw 'Evidence belongs to another participant selection. Repeat the checkpoint for the current selection.'
    }
}

function Assert-PhaseTwoCpuParticipants {
    param($Plan)
    $machines = @(Get-PhaseTwoMachines $Plan)
    if ((Get-PhaseTwoWorkloadMode $Plan) -eq 'CpuOnly') {
        foreach ($guest in 'WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'SQL2019-GUEST') {
            if ($guest -notin $machines) { throw 'The CPU-only scene requires all three Windows load guests and SQL2019-GUEST as a passive Windows observer. No SQL engine or RHEL is required.' }
        }
        return
    }
    foreach ($guest in 'WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'SQL2019-GUEST', 'RHEL94-GUEST') {
        if ($guest -notin $machines) { throw 'The original CPU scene requires all five selected guests, SQL/RHEL workloads and an E8 host. Monitoring smaller demos remains available at checkpoint 9.' }
    }
}

function Select-PhaseTwoGuests {
    param($Inventory)
    $known = @('WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'RHEL94-GUEST', 'SQL2019-GUEST')
    foreach ($name in $known) {
        $entry = @($Inventory.guests | Where-Object name -ceq $name)
        if ($entry.Count -ne 1 -or $entry[0].exists -isnot [bool]) { throw "Guest discovery is incomplete or ambiguous for $name." }
        Write-Host ("{0}: exists={1}; state={2}; heartbeat={3}" -f $name, $entry[0].exists, $entry[0].state, $entry[0].heartbeat)
    }
    Write-Host 'Select running guests by name, separated by commas. Heartbeat indicates VM integration readiness, not a verified OS installation; checkpoint 6 verifies the OS using guest credentials.'
    $answer = Read-Host 'Guests to include (host is always included)'
    $selected = @($answer -split ',' | ForEach-Object { $_.Trim().ToUpperInvariant() })
    if ($selected.Count -lt 1 -or @($selected | Select-Object -Unique).Count -ne $selected.Count -or
        @($selected | Where-Object { $_ -notin $known }).Count) { throw 'Select distinct names from the discovered guest list.' }
    foreach ($name in $selected) {
        $entry = @($Inventory.guests | Where-Object name -eq $name)[0]
        if (-not $entry.exists -or $entry.state -ne 'Running') { throw "Selected guest $name does not exist or is not running. Build/start it before selecting it." }
    }
    Write-Host "Participants: $($Inventory.hostName), $($selected -join ', '). Unselected guests will not be onboarded or required."
    if ((Read-Host 'Type SELECT to confirm these participants') -cne 'SELECT') { throw 'Participant selection not approved.' }
    return $selected
}

function Assert-PhaseTwoReceipt {
    param($Receipt, $Plan, [int]$Checkpoint)
    Assert-PhaseTwoSelection $Receipt $Plan
    if ($Receipt.status -ne 'Completed' -or $Receipt.checkpoint -ne $Checkpoint -or
        $Receipt.bundleId -ne $Plan.bundleId -or $Receipt.requestId -ne $Plan.requests."$Checkpoint" -or
        $Receipt.hostName -ne $Plan.hostName) {
        throw 'Host receipt does not match this bundle, request, host or checkpoint, or is not Completed.'
    }
    $age = [datetime]::UtcNow - [datetime]::Parse($Receipt.completedUtc).ToUniversalTime()
    if ($age.TotalMinutes -lt -5 -or $age.TotalHours -gt 24) { throw 'Host receipt is stale or future-dated. Repeat the host step.' }
    $expected = @(Get-PhaseTwoMachines $Plan | Sort-Object)
    if (@(Compare-Object $expected @($Receipt.machines | Sort-Object)).Count) {
        throw 'Host receipt must cover exactly the host and all selected guests.'
    }
}

function Assert-PhaseTwoOwnedResource {
    param($Resource, $Plan)
    if ($Resource.tags.managedBy -ne 'interactive-deployment' -or $Resource.tags.labPrefix -ne $Plan.resourcePrefix) {
        throw "Resource collision at $($Resource.id). Existing resource is not owned by this deployment."
    }
}

function Get-PhaseTwoTags {
    param($Plan)
    return @{ Workload = 'ArcMonitor'; Environment = 'Lab'; managedBy = 'interactive-deployment'; labPrefix = $Plan.resourcePrefix }
}

function Convert-PhaseTwoMonitoringPayload {
    param([string]$Text, $Plan)
    $text = $Text.Replace('<SUBSCRIPTION_ID>', $Plan.subscriptionId).
        Replace('<PRIMARY_REGION>', $Plan.region).
        Replace('rg-hyperv-arc-monitor-demo', $Plan.resourceGroup).
        Replace('law-arc-monitor-lab', "law-$($Plan.resourcePrefix)").
        Replace('HV-HOST-01', $Plan.hostName)
    # Serialized workbook JSON can contain escaped Unicode placeholders.
    $text = $text.Replace('\u003cSUBSCRIPTION_ID\u003e', $Plan.subscriptionId).
        Replace('\u003cPRIMARY_REGION\u003e', $Plan.region)
    if ($text -match '<[A-Z_]+>|\\u003c[A-Z_]+\\u003e') { throw 'Monitoring payload has unresolved placeholders.' }
    return ($text | ConvertFrom-Json)
}

function Invoke-PhaseTwoArcProbe {
    param($Plan, [string]$Machine, [int]$WaitSeconds = 300)
    $region = if ($Machine -eq 'SQL2019-GUEST') { $Plan.sqlArcRegion } else { $Plan.region }
    $nonce = [guid]::NewGuid().ToString('N')
    $name = "probe-$($nonce.Substring(0,16))"
    $scriptText = if ($Machine -eq 'RHEL94-GUEST') { "printf '%s\n' '$nonce'" } else { "Write-Output '$nonce'" }
    $tags = Get-PhaseTwoTags $Plan
    $tagArguments = @($tags.Keys | ForEach-Object { "$_=$($tags[$_])" })
    $created = $false
    $preserveCommand = $false
    try {
        Write-Host "[$Machine] Submitting Arc probe $name in $region (guest execution limit: 120 seconds)..."
        $created = $true
        Invoke-DeploymentAz $Plan.subscriptionId (@(
            'connectedmachine', 'run-command', 'create', '-g', $Plan.resourceGroup, '--machine-name', $Machine,
            '--location', $region, '--name', $name, '--script', $scriptText,
            '--timeout-in-seconds', '120', '--async-execution', 'true', '-o', 'none'
        ) + @('--tags') + $tagArguments) | Out-Null
        $deadline = [datetime]::UtcNow.AddSeconds($WaitSeconds)
        do {
            $view = Invoke-DeploymentAz $Plan.subscriptionId @(
                'connectedmachine', 'run-command', 'show', '-g', $Plan.resourceGroup, '--machine-name', $Machine,
                '--name', $name, '--query', 'instanceView', '-o', 'json'
            ) | ConvertFrom-Json
            $execution = if ($view.executionState) { $view.executionState } else { 'Awaiting agent status' }
            Write-Host "[$Machine] Arc probe: $execution."
            if ($execution -in 'Succeeded', 'Failed', 'TimedOut', 'Canceled') { break }
            if ([datetime]::UtcNow -ge $deadline) {
                $preserveCommand = $true
                throw "Arc probe wait exceeded $WaitSeconds seconds on $Machine. Command $name is retained for inspection in Azure Arc > Machines > $Machine > Run command. No verification success assumed."
            }
            Start-Sleep -Seconds 10
        } while ($true)
        if ($view.executionState -ne 'Succeeded' -or $null -eq $view.exitCode -or $view.exitCode -ne 0 -or
            @($view.output -split '\r?\n' | Where-Object { $_.Trim() -ceq $nonce }).Count -ne 1) {
            throw "Arc Run Command proof failed on $Machine. Inspect its execution state and output."
        }
        Write-Host "[$Machine] Arc command output verified."
    }
    finally {
        if ($created -and -not $preserveCommand) {
            Write-Host "[$Machine] Removing temporary Arc probe $name..."
            Invoke-DeploymentAz $Plan.subscriptionId @(
                'connectedmachine', 'run-command', 'delete', '-g', $Plan.resourceGroup, '--machine-name', $Machine,
                '--name', $name, '--yes', '-o', 'none'
            ) | Out-Null
        }
    }
}

function Assert-PhaseTwoTelemetryRows {
    param($Rows, $Plan)
    $workloads = @(Get-PhaseTwoWorkloads $Plan)
    $groupId = "/subscriptions/$($Plan.subscriptionId)/resourcegroups/$($Plan.resourceGroup)".ToLowerInvariant()
    foreach ($machine in (Get-PhaseTwoMachines $Plan)) {
        $id = "$groupId/providers/microsoft.hybridcompute/machines/$($machine.ToLowerInvariant())"
        foreach ($kind in 'Heartbeat', 'Perf') {
            if (-not @($Rows | Where-Object { $_.Kind -eq $kind -and $_.ResourceId -eq $id }).Count) {
                throw "Fresh $kind data missing for $machine."
            }
        }
    }
    foreach ($item in @(@('HvSqlMemory_CL', 'SQL2019-GUEST', 'SQL'), @('HvLinuxDisk_CL', 'RHEL94-GUEST', 'RHEL'))) {
        if ($item[2] -notin $workloads) { continue }
        $id = "$groupId/providers/microsoft.hybridcompute/machines/$($item[1].ToLowerInvariant())"
        if (-not @($Rows | Where-Object { $_.Kind -eq $item[0] -and $_.ResourceId -eq $id }).Count) {
            throw "Fresh $($item[0]) rows missing for $($item[1])."
        }
    }
    foreach ($item in @(@('HyperV', $Plan.hostName), @('SQL', 'SQL2019-GUEST'))) {
        if ($item[0] -eq 'SQL' -and 'SQL' -notin $workloads) { continue }
        if ($item[1] -notin @(Get-PhaseTwoMachines $Plan)) { continue }
        $id = "$groupId/providers/microsoft.hybridcompute/machines/$($item[1].ToLowerInvariant())"
        if (-not @($Rows | Where-Object { $_.Kind -eq $item[0] -and $_.ResourceId -eq $id }).Count) {
            throw "Fresh $($item[0]) performance counters missing for $($item[1])."
        }
    }
}
