# OFFLINE ONLY. Azure calls are mocked; all generated state stays in a disposable fixture.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path $root ('.hv-phase-two-' + [guid]::NewGuid().ToString('N'))
$deployment = Join-Path $fixture 'interactive-deployment'
New-Item -ItemType Directory -Path $deployment -Force | Out-Null
foreach ($directory in 'shared', 'checkpoints', 'host', 'assets') {
    Copy-Item -LiteralPath (Join-Path $root $directory) -Destination $deployment -Recurse
}
. "$deployment\shared\Common.ps1"
. "$deployment\shared\PhaseTwo.ps1"
. "$deployment\shared\Monitoring.ps1"
$global:PhaseTwoTest = @{
    passed = 0; failed = 0; activeJob = $false; wrongHost = $false; nonce = ''; badProbe = $false
    calls = (New-Object 'System.Collections.Generic.List[string]'); queryFails = $false
    resourceStates = (New-Object 'System.Collections.Generic.Queue[string]'); sqlRegistered = $true
    probeStates = (New-Object 'System.Collections.Generic.Queue[string]')
    disconnected = $false; extensionShape = 'Missing'
    extensionPublisher = 'Microsoft.Azure.Monitor'; extensionState = 'Succeeded'; associationMode = 'Missing'; queryMode = 'Complete'
    workbook = $null; selectedGuests = 'WIN2019-GUEST,WIN2022-GUEST,WIN2025-GUEST-01,RHEL94-GUEST,SQL2019-GUEST'
}
$configuration = [ordered]@{
    subscriptionId = '11111111-1111-1111-1111-111111111111'; resourceGroup = 'rg-lab'
    region = 'eastus'; resourcePrefix = 'demo'; hostVmSize = 'Standard_E8s_v6'
}
$tenant = '22222222-2222-2222-2222-222222222222'
$groupId = "/subscriptions/$($configuration.subscriptionId)/resourceGroups/rg-lab"
$base = Join-Path $deployment ".local\$($configuration.subscriptionId)\rg-lab\demo"
$phase = Join-Path $base 'phase-two'
$bundle = Join-Path $phase 'bundle'
$script = Join-Path $deployment 'checkpoints\06-10-PhaseTwo.ps1'
function Assert([bool]$Value, [string]$Message) { if (-not $Value) { throw $Message } }
function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($failure -and $failure -match $Pattern) "Expected '$Pattern'; received '$failure'."
}
function Test([string]$Name, [scriptblock]$Action) {
    try { & $Action; $global:PhaseTwoTest.passed++; Write-Host "PASS $Name" }
    catch { $global:PhaseTwoTest.failed++; Write-Host "FAIL ${Name}: $($_.Exception.Message)" -ForegroundColor Red }
}
function Read-Host {
    param([string]$Prompt)
    if ($Prompt -like 'Guests to include*') { return $global:PhaseTwoTest.selectedGuests }
    if ($Prompt -like 'Type SELECT*') { return 'SELECT' }
    return 'MONITOR'
}
function Start-Sleep { param([int]$Seconds) }
function New-TestReceipt([int]$Number) {
    $plan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
    $receipt = @{
        checkpoint = $Number; status = 'Completed'; bundleId = $plan.bundleId; requestId = $plan.requests."$Number"
        hostName = $plan.hostName; machines = @(Get-PhaseTwoMachines $plan); completedUtc = [datetime]::UtcNow.ToString('o'); selectionRevision = $plan.selectionRevision
        parts = @{ SQL = [datetime]::UtcNow.ToString('o'); RHEL = [datetime]::UtcNow.ToString('o') }
        seconds = 60; startedUtc = [datetime]::UtcNow.AddSeconds(-60).ToString('o')
    }
    Write-DeploymentJson "$bundle\results\$Number.json" $receipt
    return $receipt
}
function Get-TestRows($Plan) {
    foreach ($machine in (Get-PhaseTwoMachines $Plan)) {
        foreach ($kind in 'Heartbeat', 'Perf') {
            @{ Kind = $kind; ResourceId = "$groupId/providers/Microsoft.HybridCompute/machines/$machine".ToLowerInvariant() }
        }
    }
    foreach ($pair in @(@('HyperV', 'vm-demo'), @('SQL', 'SQL2019-GUEST'), @('HvSqlMemory_CL', 'SQL2019-GUEST'), @('HvLinuxDisk_CL', 'RHEL94-GUEST'))) {
        if ($pair[1] -notin @(Get-PhaseTwoMachines $Plan)) { continue }
        if ($pair[0] -in 'SQL', 'HvSqlMemory_CL' -and 'SQL' -notin @(Get-PhaseTwoWorkloads $Plan)) { continue }
        if ($pair[0] -eq 'HvLinuxDisk_CL' -and 'RHEL' -notin @(Get-PhaseTwoWorkloads $Plan)) { continue }
        @{ Kind = $pair[0]; ResourceId = "$groupId/providers/Microsoft.HybridCompute/machines/$($pair[1])".ToLowerInvariant() }
    }
}
function az {
    $a = @($args)
    $global:LASTEXITCODE = 0
    $global:PhaseTwoTest.calls.Add(($a -join ' '))
    Assert ($a -contains '--subscription') 'Missing explicit subscription.'
    $prefix = $a[0..1] -join ' '
    $result = switch ($prefix) {
        'account show' { @{ id = $configuration.subscriptionId; tenantId = $tenant; state = 'Enabled' }; break }
        'vm show' {
            @{
                id = "$groupId/providers/Microsoft.Compute/virtualMachines/vm-demo"; location = 'eastus'
                tags = @{ managedBy = 'interactive-deployment'; labPrefix = $(if ($global:PhaseTwoTest.wrongHost) { 'other' } else { 'demo' }) }
                hardwareProfile = @{ vmSize = 'Standard_E8s_v6' }; osProfile = @{ computerName = 'vm-demo' }
            }; break
        }
        'vm run-command' {
            Assert (($a -join ' ') -match 'Get-PhaseTwoGuestInventory.ps1') 'Only read-only guest discovery is allowed during preparation.'
            $inventory = @{
                ok = $true; hostName = 'vm-demo'
                guests = @('WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'RHEL94-GUEST', 'SQL2019-GUEST' | ForEach-Object {
                    @{ name = $_; exists = $true; state = 'Running'; heartbeat = 'OkApplicationsHealthy' }
                })
            }
            @{ value = @(@{ code = 'ComponentStatus/StdOut/succeeded'; message = 'ARCMONITOR_INVENTORY=' + ($inventory | ConvertTo-Json -Depth 6 -Compress) }) }; break
        }
        'provider show' { return 'Registered' }
        'resource list' { @(); break }
        'tag update' {
            $tags = @{}
            for ($i = [Array]::IndexOf($a, '--tags') + 1; $i -lt $a.Count -and $a[$i] -notlike '-*'; $i++) {
                $pair = $a[$i] -split '=', 2; $tags[$pair[0]] = $pair[1]
            }
            @{ properties = @{ tags = $tags } }; break
        }
        'rest --method' {
            $method = $a[[Array]::IndexOf($a, '--method') + 1]
            $url = $a[[Array]::IndexOf($a, '--url') + 1]
            if ($method -eq 'post' -and $url -eq 'https://api.loganalytics.io/v1/workspaces/33333333-3333-3333-3333-333333333333/query') {
                Assert ($a[[Array]::IndexOf($a, '--resource') + 1] -eq 'https://api.loganalytics.io') 'Wrong query token audience.'
                $body = Get-Content ($a[[Array]::IndexOf($a, '--body') + 1].Substring(1)) -Raw | ConvertFrom-Json
                Assert ($body.query -match 'ago\(10m\)') 'REST query lost telemetry freshness criteria.'
                $queryPlan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
                $queryWorkloads = @(Get-PhaseTwoWorkloads $queryPlan)
                Assert (($body.query -match 'HvLinuxDisk_CL') -eq ('RHEL' -in $queryWorkloads)) 'Linux table query does not match the selected workloads.'
                Assert (($body.query -match 'HvSqlMemory_CL') -eq ('SQL' -in $queryWorkloads)) 'SQL table query does not match the selected workloads.'
                if ($global:PhaseTwoTest.queryFails) { $global:LASTEXITCODE = 1; return '' }
                if ($global:PhaseTwoTest.queryMode -eq 'PartialError') {
                    @{ error = @{ code = 'PartialError'; message = 'Incomplete results' } }; break
                }
                $plan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
                $table = @{
                    name = 'PrimaryResult'
                    columns = @(@{ name = 'ResourceId'; type = 'string' }, @{ name = 'Kind'; type = 'string' })
                    rows = @(foreach ($row in (Get-TestRows $plan)) { ,@($row.ResourceId, $row.Kind) })
                }
                switch ($global:PhaseTwoTest.queryMode) {
                    MissingColumns { $table.columns[1].name = 'Unexpected' }
                    MalformedRow { $table.rows = @(,@('only one value')) }
                    Empty { $table.rows = @() }
                }
                @{ tables = @($table) }; break
            }
            if ($method -eq 'put') {
                $body = Get-Content ($a[[Array]::IndexOf($a, '--body') + 1].Substring(1)) -Raw | ConvertFrom-Json
                if ($url -match 'dataCollectionRules/|workbooks/') { Assert ($body.tags.Workload -ceq 'ArcMonitor' -and $body.tags.Environment -ceq 'Lab') 'Missing required resource tags.' }
                if ($url -match '/workbooks/') { $global:PhaseTwoTest.workbook = $body.properties.serializedData | ConvertFrom-Json }
                return ''
            }
            if ($url -match '/dataCollectionRuleAssociations\?') {
                if ($url -match '/machines/vm-demo/' -and $global:PhaseTwoTest.associationMode -ne 'Missing') {
                    $rule = "$groupId/providers/Microsoft.Insights/dataCollectionRules/dcr-hyperv-host-demo"
                    if ($global:PhaseTwoTest.associationMode -eq 'Conflict' -and $url -notmatch 'page=2') {
                        @{ value = @(); nextLink = "$url&page=2" }; break
                    }
                    if ($global:PhaseTwoTest.associationMode -eq 'Conflict') { $rule = "$groupId/providers/Microsoft.Insights/dataCollectionRules/other" }
                    @{ value = @(@{
                        id = "$groupId/providers/Microsoft.HybridCompute/machines/vm-demo/providers/Microsoft.Insights/dataCollectionRuleAssociations/assoc-dcr-hyperv-host-demo"
                        properties = @{ dataCollectionRuleId = $rule }
                    }) }; break
                }
                @{ value = @() }; break
            }
            if ($url -like '*/runCommands?api-version=*') {
                if ($global:PhaseTwoTest.activeJob) { @('running-command') } else { @() }
                break
            }
            if ($url -eq 'running-command') { return 'Running' }
            $state = if ($global:PhaseTwoTest.resourceStates.Count) { $global:PhaseTwoTest.resourceStates.Dequeue() } else { 'Succeeded' }
            @{ properties = @{ provisioningState = $state } }; break
        }
        'connectedmachine list' {
            $plan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
            @(foreach ($machine in (Get-PhaseTwoMachines $plan)) {
                if ($machine -eq 'SQL2019-GUEST' -and -not $global:PhaseTwoTest.sqlRegistered) { continue }
                @{
                    id = "$groupId/providers/Microsoft.HybridCompute/machines/$machine"; name = $machine
                    status = $(if ($global:PhaseTwoTest.disconnected) { 'Disconnected' } else { 'Connected' })
                    location = $(if ($machine -eq 'SQL2019-GUEST') { 'malaysiawest' } else { 'eastus' })
                    tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo' }
                }
            }); break
        }
        'connectedmachine run-command' {
            switch ($a[2]) {
                create {
                    Assert ($a[[Array]::IndexOf($a, '--async-execution') + 1] -eq 'true') 'Probe must not silently wait for guest execution during creation.'
                    $tagIndex = [Array]::IndexOf($a, '--tags')
                    Assert ($tagIndex -ge 0) 'Arc probe creation is missing policy-required tags.'
                    $probeTags = @()
                    for ($i = $tagIndex + 1; $i -lt $a.Count -and $a[$i] -notlike '-*'; $i++) {
                        $probeTags += $a[$i]
                    }
                    foreach ($required in 'Environment=Lab', 'Workload=ArcMonitor', 'managedBy=interactive-deployment', 'labPrefix=demo') {
                        Assert ($required -cin $probeTags) "Arc probe creation is missing $required."
                    }
                    $source = $a[[Array]::IndexOf($a, '--script') + 1]
                    $global:PhaseTwoTest.nonce = [regex]::Match($source, '[a-f0-9]{32}').Value
                    return ''
                }
                show {
                    $probeState = if ($global:PhaseTwoTest.probeStates.Count) { $global:PhaseTwoTest.probeStates.Dequeue() } else { 'Succeeded' }
                    @{ executionState = $probeState; exitCode = 0; output = $(if ($global:PhaseTwoTest.badProbe) { 'wrong-output' } else { $global:PhaseTwoTest.nonce }) }; break
                }
                delete { return '' }
                default { throw 'Unexpected Arc run-command operation.' }
            }; break
        }
        'connectedmachine extension' {
            if ($a[2] -eq 'list') {
                if ($global:PhaseTwoTest.extensionShape -eq 'Missing') { @(); break }
                $machine = $a[[Array]::IndexOf($a, '--machine-name') + 1]
                $type = if ($machine -eq 'RHEL94-GUEST') { 'AzureMonitorLinuxAgent' } else { 'AzureMonitorWindowsAgent' }
                $properties = @{
                    publisher = $global:PhaseTwoTest.extensionPublisher
                    provisioningState = $global:PhaseTwoTest.extensionState
                }
                if ($global:PhaseTwoTest.extensionShape -eq 'Nested') {
                    $properties.type = $type
                    @(@{ name = $type; properties = $properties })
                }
                else {
                    $properties.name = $type
                    $properties.typePropertiesType = $type
                    @($properties)
                }
                break
            }
            if ($a[2] -eq 'create') {
                $tagIndex = [Array]::IndexOf($a, '--tags')
                Assert ($tagIndex -ge 0) 'AMA creation is missing policy-required tags.'
                $extensionTags = @()
                for ($i = $tagIndex + 1; $i -lt $a.Count -and $a[$i] -notlike '-*'; $i++) {
                    $extensionTags += $a[$i]
                }
                foreach ($required in 'Environment=Lab', 'Workload=ArcMonitor', 'managedBy=interactive-deployment', 'labPrefix=demo') {
                    Assert ($required -cin $extensionTags) "AMA creation is missing $required."
                }
                return ''
            }
            throw 'Unexpected extension operation.'
        }
        'monitor log-analytics' {
            if ($a[2] -eq 'workspace') {
                @{
                    id = "$groupId/providers/Microsoft.OperationalInsights/workspaces/law-demo"; location = 'eastus'
                    customerId = '33333333-3333-3333-3333-333333333333'
                    tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo' }
                }; break
            }
            throw 'Log queries must use REST rather than the log-analytics CLI extension.'
        }
        default { throw "Unexpected Azure command: $($a -join ' ')" }
    }
    return (ConvertTo-Json -InputObject $result -Depth 30)
}
try {
    Write-DeploymentJson (Join-Path $base 'hyperv\state.json') @{ status = 'Completed'; outputs = @{ vmId = "$groupId/providers/Microsoft.Compute/virtualMachines/vm-demo" } }
    Test 'Active Windows build blocks phase two without touching host' {
        $global:PhaseTwoTest.activeJob = $true
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 6 } 'managed guest build'
        Assert (-not (Test-Path "$bundle\plan.json")) 'Bundle should not be prepared during an active build.'
        $global:PhaseTwoTest.activeJob = $false
    }
    Test 'Wrong live host ownership blocks preparation' {
        $global:PhaseTwoTest.wrongHost = $true
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 6 } 'ownership'
        $global:PhaseTwoTest.wrongHost = $false
    }
    Test 'Checkpoint 6 prepares a non-secret LF-normalized bundle but does not complete' {
        & $script -Configuration $configuration -Checkpoint 6
        Assert ((Get-Content "$phase\6-state.json" -Raw | ConvertFrom-Json).status -eq 'AwaitingHost') 'Expected AwaitingHost.'
        foreach ($asset in 'guest-sql.ps1', 'Install-LabSql2019.ps1', 'Install-LabSqlMemoryCollector.ps1', 'memory-collector.ps1',
            'Start-LabCpuScene.ps1', 'Measure-LabSqlLatency.ps1', 'install-rhel-observers.sh', 'storage\hv-storage-collector.py', 'storage\hv-storage-collector.service') {
            $destination = Join-Path "$bundle\host\assets" (Split-Path -Leaf $asset)
            Assert (Test-Path -LiteralPath $destination -PathType Leaf) "Bundle asset missing: $asset."
            $expected = [IO.File]::ReadAllText((Join-Path "$deployment\assets" $asset))
            if ([IO.Path]::GetExtension($asset) -in '.sh', '.py', '.service') { $expected = $expected.Replace("`r`n", "`n") }
            Assert ([IO.File]::ReadAllText($destination) -ceq $expected) "Bundle asset content differs: $asset."
        }
        Assert (-not [IO.File]::ReadAllText("$bundle\host\PhaseTwoLinux.sh").Contains("`r")) 'Linux payload contains CRLF.'
        Assert (@($global:PhaseTwoTest.calls | Where-Object { $_ -match 'vm run-command invoke' -and $_ -notmatch 'Get-PhaseTwoGuestInventory.ps1' }).Count -eq 0) 'Preparation invoked a mutating host command.'
        Assert ((Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json).sqlArcRegion -eq 'malaysiawest') 'New SQL Arc plans must default to Malaysia West.'
    }
    Test 'Failed receipt cannot complete checkpoint 6' {
        $r = New-TestReceipt 6; $r.status = 'Failed'
        Write-DeploymentJson "$bundle\results\6.json" $r
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 6 } 'not Completed'
    }
    Test 'Valid receipt completes checkpoint 6' {
        $null = New-TestReceipt 6
        & $script -Configuration $configuration -Checkpoint 6
        Assert ((Get-Content "$phase\6-state.json" -Raw | ConvertFrom-Json).status -eq 'Completed') 'Expected Completed.'
    }
    $plan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
    Test 'Receipt rejects stale, future, incomplete and wrong-request proofs' {
        $r = New-TestReceipt 6; $r.completedUtc = [datetime]::UtcNow.AddDays(-2).ToString('o')
        Assert-Throws { Assert-PhaseTwoReceipt $r $plan 6 } 'stale'
        $r.completedUtc = [datetime]::UtcNow.AddHours(1).ToString('o')
        Assert-Throws { Assert-PhaseTwoReceipt $r $plan 6 } 'future'
        $r.completedUtc = [datetime]::UtcNow.ToString('o'); $r.machines = @('vm-demo')
        Assert-Throws { Assert-PhaseTwoReceipt $r $plan 6 } 'selected guests'
        $r.machines = @(Get-PhaseTwoMachines $plan); $r.requestId = 'wrong'
        Assert-Throws { Assert-PhaseTwoReceipt $r $plan 6 } 'request'
    }
    Test 'Legacy region is preserved unless explicitly changed before SQL onboarding' {
        $legacy = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
        $legacy.sqlArcRegion = 'southeastasia'
        Write-DeploymentJson "$bundle\plan.json" $legacy
        & $script -Configuration $configuration -Checkpoint 7
        Assert ((Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json).sqlArcRegion -eq 'southeastasia') 'Existing region silently changed.'
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 7 -SqlArcRegion malaysiawest } 'requires checkpoint 7'
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 7 -SqlArcRegion malaysiawest -RefreshHostStep } 'already has an Arc resource'
        Assert ((Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json).sqlArcRegion -eq 'southeastasia') 'Blocked migration saved the new region.'
        $global:PhaseTwoTest.sqlRegistered = $false
        & $script -Configuration $configuration -Checkpoint 7 -SqlArcRegion malaysiawest -RefreshHostStep
        $changed = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
        Assert ($changed.sqlArcRegion -eq 'malaysiawest') 'Explicit SQL region change was not saved.'
        Assert ($changed.bundleId -eq $legacy.bundleId -and $changed.requests.'6' -eq $legacy.requests.'6') 'Region change invalidated earlier estate verification.'
        Assert ($changed.requests.'7' -ne $legacy.requests.'7') 'Region change reused the old onboarding request.'
        $global:PhaseTwoTest.sqlRegistered = $true
    }
    Test 'Checkpoint 7 requires receipt and proves all six Arc transports' {
        & $script -Configuration $configuration -Checkpoint 7
        $null = New-TestReceipt 7
        & $script -Configuration $configuration -Checkpoint 7
        Assert ((Get-Content "$phase\7-state.json" -Raw | ConvertFrom-Json).status -eq 'Completed') 'Arc not completed.'
        Assert (@($global:PhaseTwoTest.calls | Where-Object { $_ -like 'connectedmachine run-command create*' }).Count -eq 6) 'Expected six harmless Arc probes.'
        $sqlProbes = @($global:PhaseTwoTest.calls | Where-Object { $_ -like 'connectedmachine run-command create*' -and $_ -match '--machine-name SQL2019-GUEST ' })
        Assert ($sqlProbes.Count -eq 1 -and $sqlProbes[0] -match '--location malaysiawest ') 'SQL Arc transport used the wrong region.'
        Assert ((Get-Content "$phase\7-state.json" -Raw | ConvertFrom-Json).arcRunCommandVerification -eq 'Verified') 'Successful probes were not recorded.'
    }
    Test 'Explicit skip verifies all machine tags without calling Arc Run Command and permits checkpoint 8' {
        $before = $global:PhaseTwoTest.calls.Count
        & $script -Configuration $configuration -Checkpoint 7 -SkipArcProbe
        $calls = @($global:PhaseTwoTest.calls | Select-Object -Skip $before)
        Assert (@($calls | Where-Object { $_ -like 'connectedmachine run-command*' }).Count -eq 0) 'Skip submitted or inspected an Arc probe.'
        Assert (@($calls | Where-Object { $_ -like 'tag update*' }).Count -eq 6) 'Skip bypassed required tag verification.'
        $accepted = Get-Content "$phase\7-state.json" -Raw | ConvertFrom-Json
        $savedPlan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
        Assert ($accepted.status -eq 'Completed' -and $accepted.arcRunCommandVerification -eq 'Skipped') 'Skip acceptance was not explicit in state.'
        Assert ($savedPlan.arcRunCommandVerification -eq 'Skipped' -and $savedPlan.arcVerifiedUtc) 'Plan failed to distinguish onboarding acceptance from command verification.'
        & $script -Configuration $configuration -Checkpoint 8
        Assert ((Get-Content "$phase\8-state.json" -Raw | ConvertFrom-Json).status -eq 'AwaitingHost') 'Skipped probes blocked workload preparation.'
    }
    Test 'Skip still rejects disconnected machines and is restricted to checkpoint 7' {
        $global:PhaseTwoTest.disconnected = $true
        try {
            Assert-Throws { & $script -Configuration $configuration -Checkpoint 7 -SkipArcProbe } 'not Connected'
            $failed = Get-Content "$phase\7-state.json" -Raw | ConvertFrom-Json
            Assert ($failed.status -eq 'Failed' -and $failed.arcRunCommandVerification -eq 'NotVerified') 'Failed checks were accepted.'
        }
        finally { $global:PhaseTwoTest.disconnected = $false }
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 8 -SkipArcProbe } 'only for checkpoint 7'
        & $script -Configuration $configuration -Checkpoint 7 -SkipArcProbe
    }
    Test 'Exit zero without nonce is rejected and command record is cleaned up' {
        $global:PhaseTwoTest.badProbe = $true
        Assert-Throws { Invoke-PhaseTwoArcProbe $plan vm-demo } 'proof failed'
        Assert ($global:PhaseTwoTest.calls[$global:PhaseTwoTest.calls.Count - 1] -like 'connectedmachine run-command delete*') 'Probe not cleaned up.'
        $global:PhaseTwoTest.badProbe = $false
    }
    Test 'Arc probe polls pending execution and verifies only its terminal result' {
        $global:PhaseTwoTest.probeStates.Enqueue('')
        $global:PhaseTwoTest.probeStates.Enqueue('Running')
        $global:PhaseTwoTest.probeStates.Enqueue('Succeeded')
        Invoke-PhaseTwoArcProbe $plan vm-demo
        Assert ($global:PhaseTwoTest.probeStates.Count -eq 0) 'Probe did not wait for terminal execution.'
    }
    Test 'Arc probe timeout preserves the command for investigation and fails explicitly' {
        $global:PhaseTwoTest.probeStates.Enqueue('Running')
        Assert-Throws { Invoke-PhaseTwoArcProbe $plan vm-demo -WaitSeconds 0 } 'retained for inspection'
        Assert ($global:PhaseTwoTest.calls[$global:PhaseTwoTest.calls.Count - 1] -like 'connectedmachine run-command show*') 'In-flight command was deleted on wait timeout.'
    }
    Test 'Checkpoint 8 requires both workload proofs' {
        & $script -Configuration $configuration -Checkpoint 8
        $r = New-TestReceipt 8; $r.parts.Remove('RHEL')
        Write-DeploymentJson "$bundle\results\8.json" $r
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 8 } 'RHEL workload verification'
        $null = New-TestReceipt 8
        & $script -Configuration $configuration -Checkpoint 8
    }
    Test 'CPU-only mode rejects a RHEL selection without changing the saved workload mode' {
        $before = Get-Content "$bundle\plan.json" -Raw
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 8 -WorkloadMode CpuOnly } 'Windows guests only'
        Assert ((Get-Content "$bundle\plan.json" -Raw) -ceq $before) 'Rejected mode change modified the plan.'
        & $script -Configuration $configuration -Checkpoint 8
    }
    Test 'All six machines and both custom tables are required, not just Heartbeat' {
        $rows = @(Get-TestRows $plan)
        Assert-PhaseTwoTelemetryRows $rows $plan
        Assert-Throws { Assert-PhaseTwoTelemetryRows @($rows | Where-Object Kind -ne 'HvSqlMemory_CL') $plan } 'HvSqlMemory_CL'
        Assert-Throws { Assert-PhaseTwoTelemetryRows @($rows | Where-Object Kind -ne 'HyperV') $plan } 'HyperV'
        Assert-Throws { Assert-PhaseTwoTelemetryRows @($rows | Where-Object { $_.ResourceId -notlike '*/WIN2025-GUEST-01' }) $plan } 'WIN2025'
    }
    Test 'DCR adaptation does not change repository source or leave old scope' {
        $source = Get-Content "$deployment\assets\dcr\dcr-linux-guests.json" -Raw
        $body = Convert-PhaseTwoMonitoringPayload $source $plan
        Assert ($body.location -eq 'eastus') 'Wrong region.'
        Assert ($body.properties.destinations.logAnalytics[0].workspaceResourceId -eq "$groupId/providers/Microsoft.OperationalInsights/workspaces/law-demo") 'Wrong workspace.'
        Assert ((Get-Content "$deployment\assets\dcr\dcr-linux-guests.json" -Raw) -ceq $source) 'Source payload changed.'
        Assert-Throws { Convert-PhaseTwoMonitoringPayload '{"name":"<UNRESOLVED>"}' $plan } 'unresolved'
    }
    Test 'Provisioning waits for acceptance but rejects terminal failure and timeout' {
        $global:PhaseTwoTest.resourceStates.Enqueue('Accepted')
        $global:PhaseTwoTest.resourceStates.Enqueue('Succeeded')
        Wait-PhaseTwoProvisioning $configuration.subscriptionId "$groupId/test" '2023-03-11'
        $global:PhaseTwoTest.resourceStates.Enqueue('Failed')
        Assert-Throws { Wait-PhaseTwoProvisioning $configuration.subscriptionId "$groupId/test" '2023-03-11' } 'unexpected provisioning'
        $global:PhaseTwoTest.resourceStates.Enqueue('Updating')
        Assert-Throws { Wait-PhaseTwoProvisioning $configuration.subscriptionId "$groupId/test" '2023-03-11' -WaitSeconds 0 } 'timed out'
    }
    Test 'Checkpoint 9 provisions scoped definitions and validates fresh rows' {
        & $script -Configuration $configuration -Checkpoint 9
        Assert ((Get-Content "$phase\9-state.json" -Raw | ConvertFrom-Json).status -eq 'Completed') 'Monitoring not completed.'
        Assert (Test-Path "$phase\telemetry.json") 'Telemetry acceptance proof missing.'
    }
    Test 'Workbook separates CPU percentages from scheduler wait and groups wait by guest' {
        $panels = @($global:PhaseTwoTest.workbook.items | ForEach-Object { $_.content })
        $cpu = @($panels | Where-Object { $_.query -match 'CpuPercent=avg' })
        Assert ($cpu.Count -eq 2) 'Guest and host CPU need separate utilization charts.'
        foreach ($panel in $cpu) {
            Assert ($panel.query -match "InstanceName" -and $panel.query -notmatch 'CPU Wait Time Per Dispatch|Processor Frequency') 'CPU chart mixes units or includes individual CPU instances.'
            Assert (-not $panel.chartSettings.showMetrics) 'Summed legend metrics misleadingly aggregate CPU percentages over time.'
        }
        $wait = @($panels | Where-Object { $_.query -match "CounterName == 'CPU Wait Time Per Dispatch'" })
        Assert ($wait.Count -eq 1 -and $wait[0].query -match 'by bin\(TimeGenerated,1m\),Guest') 'Scheduling wait must be charted separately by guest, not collapsed into host CPU.'
    }
    Test 'Monitoring reruns reuse succeeded AMA in nested and flattened CLI formats' {
        try {
            foreach ($shape in 'Nested', 'Flat') {
                $global:PhaseTwoTest.extensionShape = $shape
                $before = $global:PhaseTwoTest.calls.Count
                & $script -Configuration $configuration -Checkpoint 9
                $calls = @($global:PhaseTwoTest.calls | Select-Object -Skip $before)
                Assert (@($calls | Where-Object { $_ -like 'connectedmachine extension list*' }).Count -eq 6) 'Expected all six agents to be checked.'
                Assert (@($calls | Where-Object { $_ -like 'connectedmachine extension create*' }).Count -eq 0) 'Existing AMA was reinstalled.'
                Assert ((Get-Content "$phase\9-state.json" -Raw | ConvertFrom-Json).status -eq 'Completed') "Monitoring failed for $shape extensions."
            }
        }
        finally { $global:PhaseTwoTest.extensionShape = 'Missing' }
    }
    Test 'Nested AMA still rejects a wrong publisher or incomplete provisioning with diagnostics' {
        $global:PhaseTwoTest.extensionShape = 'Nested'
        try {
            $global:PhaseTwoTest.extensionPublisher = 'Other.Publisher'
            Assert-Throws { & $script -Configuration $configuration -Checkpoint 9 } "publisher='Other.Publisher'"
            $global:PhaseTwoTest.extensionPublisher = 'Microsoft.Azure.Monitor'
            foreach ($state in 'Creating', 'Failed', '') {
                $global:PhaseTwoTest.extensionState = $state
                Assert-Throws { & $script -Configuration $configuration -Checkpoint 9 } "state='$state'"
                Assert ((Get-Content "$phase\9-state.json" -Raw | ConvertFrom-Json).status -eq 'Failed') 'Unverified AMA was accepted.'
            }
        }
        finally {
            $global:PhaseTwoTest.extensionShape = 'Missing'
            $global:PhaseTwoTest.extensionPublisher = 'Microsoft.Azure.Monitor'
            $global:PhaseTwoTest.extensionState = 'Succeeded'
        }
    }
    Test 'Query errors cannot become monitoring success' {
        $global:PhaseTwoTest.queryFails = $true
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 9 } 'Azure CLI failed'
        Assert ((Get-Content "$phase\9-state.json" -Raw | ConvertFrom-Json).status -eq 'Failed') 'Query failure not persisted.'
        $global:PhaseTwoTest.queryFails = $false
        & $script -Configuration $configuration -Checkpoint 9
    }
    Test 'REST query rejects partial errors and malformed responses rather than accepting telemetry' {
        try {
            foreach ($case in @(@('PartialError', 'partial results'), @('MissingColumns', 'expected Kind/ResourceId'), @('MalformedRow', 'malformed telemetry row'))) {
                $global:PhaseTwoTest.queryMode = $case[0]
                Assert-Throws { & $script -Configuration $configuration -Checkpoint 9 } $case[1]
                Assert ((Get-Content "$phase\9-state.json" -Raw | ConvertFrom-Json).status -eq 'Failed') 'Invalid query response completed monitoring.'
            }
            $global:PhaseTwoTest.queryMode = 'Empty'
            Assert-Throws { Invoke-PhaseTwoMonitoring $plan $deployment $phase -WaitSeconds 0 } 'telemetry acceptance timed out'
        }
        finally { $global:PhaseTwoTest.queryMode = 'Complete' }
        & $script -Configuration $configuration -Checkpoint 9
    }
    Test 'REST association listing reuses an existing host association' {
        $global:PhaseTwoTest.associationMode = 'Existing'
        try {
            $before = $global:PhaseTwoTest.calls.Count
            & $script -Configuration $configuration -Checkpoint 9
            $calls = @($global:PhaseTwoTest.calls | Select-Object -Skip $before)
            Assert (@($calls | Where-Object { $_ -like 'rest --method get*' -and $_ -match '/dataCollectionRuleAssociations\?' }).Count -eq 7) 'Expected REST association checks for all rule mappings.'
            Assert (@($calls | Where-Object { $_ -like 'rest --method put*' -and $_ -match '/assoc-dcr-hyperv-host-demo\?' }).Count -eq 0) 'Existing association was rewritten.'
        }
        finally { $global:PhaseTwoTest.associationMode = 'Missing' }
    }
    Test 'REST association pagination preserves named collision protection' {
        $global:PhaseTwoTest.associationMode = 'Conflict'
        try {
            $before = $global:PhaseTwoTest.calls.Count
            Assert-Throws { & $script -Configuration $configuration -Checkpoint 9 } 'different DCR'
            $calls = @($global:PhaseTwoTest.calls | Select-Object -Skip $before)
            Assert (@($calls | Where-Object { $_ -like 'rest --method put*' -and $_ -match '/dataCollectionRuleAssociations/' }).Count -eq 0) 'Conflicting association was overwritten.'
        }
        finally { $global:PhaseTwoTest.associationMode = 'Missing' }
        & $script -Configuration $configuration -Checkpoint 9
    }
    Test 'Checkpoint 10 prepares only, then rejects an unbounded receipt' {
        & $script -Configuration $configuration -Checkpoint 10
        Assert ((Get-Content "$phase\10-state.json" -Raw | ConvertFrom-Json).status -eq 'AwaitingHost') 'CPU scene must not auto-run.'
        $r = New-TestReceipt 10; $r.seconds = 901
        Write-DeploymentJson "$bundle\results\10.json" $r
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 10 } 'bounded'
        $null = New-TestReceipt 10
        & $script -Configuration $configuration -Checkpoint 10
    }
    Test 'Fresh prerequisite request invalidates downstream acceptance and archives old receipt' {
        & $script -Configuration $configuration -Checkpoint 6 -RefreshHostStep
        Assert ((Get-Content "$phase\7-state.json" -Raw | ConvertFrom-Json).status -eq 'NeedsReverification') 'Downstream checkpoint still accepted.'
        Assert (-not (Test-Path "$bundle\results\6.json")) 'Old receipt not archived.'
        $newPlan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
        Assert (-not $newPlan.requests.'7') 'Old downstream request remains usable.'
    }
    Test 'One Windows guest proceeds through onboarding and monitoring without SQL or RHEL' {
        $global:PhaseTwoTest.selectedGuests = 'WIN2022-GUEST'
        & $script -Configuration $configuration -Checkpoint 6 -SelectGuests
        $selectedPlan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
        Assert ((@(Get-PhaseTwoMachines $selectedPlan) -join ',') -eq 'vm-demo,WIN2022-GUEST') 'Selected machines differ.'
        $null = New-TestReceipt 6
        & $script -Configuration $configuration -Checkpoint 6
        & $script -Configuration $configuration -Checkpoint 7
        $null = New-TestReceipt 7
        $before = $global:PhaseTwoTest.calls.Count
        & $script -Configuration $configuration -Checkpoint 7
        $calls = @($global:PhaseTwoTest.calls | Select-Object -Skip $before)
        Assert (@($calls | Where-Object { $_ -like 'connectedmachine run-command create*' }).Count -eq 2) 'Expected host and one guest probes only.'
        & $script -Configuration $configuration -Checkpoint 8
        $workloadState = Get-Content "$phase\8-state.json" -Raw | ConvertFrom-Json
        Assert ($workloadState.status -eq 'Completed' -and $workloadState.workloads -eq 'NotApplicable') 'Unselected SQL/RHEL blocked monitoring.'
        $before = $global:PhaseTwoTest.calls.Count
        & $script -Configuration $configuration -Checkpoint 9
        $calls = @($global:PhaseTwoTest.calls | Select-Object -Skip $before)
        Assert (@($calls | Where-Object { $_ -like 'connectedmachine extension list*' }).Count -eq 2) 'Monitoring touched an unselected guest.'
        Assert (@($calls | Where-Object { $_ -match 'rest --method put.*(/tables/|dcr-linux-guests|dcr-sql-servers)' }).Count -eq 0) 'Unselected workload resources deployed.'
        Assert ($global:PhaseTwoTest.workbook.items.Count -eq 3) 'Small demo workbook contains unselected workload panels.'
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 10 } 'original CPU scene requires'
    }
    Test 'Adding Windows 2025 invalidates old receipts and telemetry before completing the expanded demo' {
        $oldPlan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
        $oldReceipt = New-TestReceipt 6
        $global:PhaseTwoTest.selectedGuests = 'WIN2022-GUEST,WIN2025-GUEST-01'
        & $script -Configuration $configuration -Checkpoint 6 -SelectGuests
        $expanded = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
        Assert ($expanded.bundleId -eq $oldPlan.bundleId -and $expanded.selectionRevision -ne $oldPlan.selectionRevision) 'Expansion did not version the participant selection.'
        Assert (-not $expanded.arcVerifiedUtc -and -not $expanded.monitoringVerifiedUtc) 'Expansion retained old verification.'
        Assert-Throws { Assert-PhaseTwoReceipt $oldReceipt $expanded 6 } 'another participant selection'
        Assert ((Get-Content "$phase\9-state.json" -Raw | ConvertFrom-Json).status -eq 'NeedsReverification') 'Old monitoring state is still accepted.'
        $null = New-TestReceipt 6
        & $script -Configuration $configuration -Checkpoint 6
        & $script -Configuration $configuration -Checkpoint 7
        $null = New-TestReceipt 7
        & $script -Configuration $configuration -Checkpoint 7
        & $script -Configuration $configuration -Checkpoint 8
        & $script -Configuration $configuration -Checkpoint 9
        $verified = Get-Content "$phase\9-state.json" -Raw | ConvertFrom-Json
        Assert ($verified.status -eq 'Completed' -and $verified.machines.Count -eq 3) 'Host plus 2022 and 2025 did not complete monitoring.'
        $rows = @(Get-TestRows $expanded)
        Assert-Throws { Assert-PhaseTwoTelemetryRows @($rows | Where-Object ResourceId -notlike '*/WIN2025-GUEST-01') $expanded } 'WIN2025-GUEST-01'
    }
    Test 'SQL-only and RHEL-only demos provision and require only their applicable workload streams' {
        $savedPlan = Get-Content "$bundle\plan.json" -Raw
        try {
            foreach ($case in @(@('SQL2019-GUEST', 'SQL', 'HvSqlMemory_CL', 'HvLinuxDisk_CL'), @('RHEL94-GUEST', 'RHEL', 'HvLinuxDisk_CL', 'HvSqlMemory_CL'))) {
                $single = $savedPlan | ConvertFrom-Json
                $single.guests = @($case[0])
                Write-DeploymentJson "$bundle\plan.json" $single
                Assert ((@(Get-PhaseTwoWorkloads $single) -join ',') -eq $case[1]) 'Unexpected workload selection.'
                Invoke-PhaseTwoMonitoring $single $deployment $phase
                $query = (Get-Content "$phase\monitoring-query.json" -Raw | ConvertFrom-Json).query
                Assert ($query.Contains($case[2]) -and -not $query.Contains($case[3])) 'Monitoring queried an unselected custom table.'
                $rows = @(Get-TestRows $single)
                Assert-Throws { Assert-PhaseTwoTelemetryRows @($rows | Where-Object Kind -ne $case[2]) $single } $case[2]
                Assert ($global:PhaseTwoTest.workbook.items.Count -eq 4) 'Single workload workbook has the wrong panels.'
            }
        }
        finally { [IO.File]::WriteAllText("$bundle\plan.json", $savedPlan) }
    }
    Test 'CPU-only mode skips applications but monitors all four Windows guests and enables the bounded scene' {
        $savedPlan = Get-Content "$bundle\plan.json" -Raw
        $savedSelection = $global:PhaseTwoTest.selectedGuests
        try {
            $global:PhaseTwoTest.selectedGuests = 'WIN2019-GUEST,WIN2022-GUEST,WIN2025-GUEST-01,SQL2019-GUEST'
            & $script -Configuration $configuration -Checkpoint 6 -SelectGuests
            $null = New-TestReceipt 6
            & $script -Configuration $configuration -Checkpoint 6
            & $script -Configuration $configuration -Checkpoint 7
            $null = New-TestReceipt 7
            & $script -Configuration $configuration -Checkpoint 7 -SkipArcProbe
            & $script -Configuration $configuration -Checkpoint 8 -WorkloadMode CpuOnly
            $cpuPlan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
            $skipped = Get-Content "$phase\8-state.json" -Raw | ConvertFrom-Json
            Assert ($skipped.status -eq 'Completed' -and $skipped.workloads -eq 'Skipped') 'CPU-only mode claimed installed workloads or required a host installation.'
            Assert ($cpuPlan.workloadMode -eq 'CpuOnly' -and @(Get-PhaseTwoWorkloads $cpuPlan).Count -eq 0) 'Application workloads were not disabled.'
            & $script -Configuration $configuration -Checkpoint 8
            Assert ((Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json).requests.'8' -eq $cpuPlan.requests.'8') 'Retry changed the saved mode or request.'
            $before = $global:PhaseTwoTest.calls.Count
            & $script -Configuration $configuration -Checkpoint 9
            $calls = @($global:PhaseTwoTest.calls | Select-Object -Skip $before)
            Assert (@($calls | Where-Object { $_ -like 'connectedmachine extension list*' }).Count -eq 5) 'The host and four Windows guests must all be monitored.'
            Assert (@($calls | Where-Object { $_ -match 'rest --method put.*(/tables/|dcr-linux-guests|dcr-sql-servers)' }).Count -eq 0) 'CPU-only monitoring deployed application-specific resources.'
            $query = (Get-Content "$phase\monitoring-query.json" -Raw | ConvertFrom-Json).query
            Assert ($query -notmatch 'HvSqlMemory_CL|HvLinuxDisk_CL|SQLServer:') 'CPU-only monitoring still queries application telemetry.'
            Assert ($global:PhaseTwoTest.workbook.items.Count -eq 3) 'CPU-only workbook must contain only OS CPU and host scheduling panels.'
            $rows = @(Get-TestRows $cpuPlan)
            Assert-PhaseTwoTelemetryRows $rows $cpuPlan
            Assert-Throws { Assert-PhaseTwoTelemetryRows @($rows | Where-Object ResourceId -notlike '*/SQL2019-GUEST') $cpuPlan } 'SQL2019-GUEST'
            Assert-Throws { Assert-PhaseTwoTelemetryRows @($rows | Where-Object Kind -ne 'HyperV') $cpuPlan } 'HyperV'
            & $script -Configuration $configuration -Checkpoint 10
            Assert ((Get-Content "$phase\10-state.json" -Raw | ConvertFrom-Json).status -eq 'AwaitingHost') 'CPU scene auto-ran or still required RHEL.'
            $null = New-TestReceipt 10
            & $script -Configuration $configuration -Checkpoint 10
            Assert ((Get-Content "$phase\10-state.json" -Raw | ConvertFrom-Json).status -eq 'Completed') 'Bounded CPU-only receipt was rejected.'
            foreach ($missing in 'SQL2019-GUEST', 'WIN2019-GUEST') {
                $incomplete = $cpuPlan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
                $incomplete.guests = @($incomplete.guests | Where-Object { $_ -ne $missing })
                Assert-Throws { Assert-PhaseTwoCpuParticipants $incomplete } 'CPU-only scene requires'
            }
            & $script -Configuration $configuration -Checkpoint 8 -WorkloadMode Full
            $fullPlan = Get-Content "$bundle\plan.json" -Raw | ConvertFrom-Json
            Assert ($fullPlan.workloadMode -eq 'Full' -and $fullPlan.requests.'8' -ne $cpuPlan.requests.'8') 'Returning to Full reused the skipped workload request.'
            Assert (-not $fullPlan.monitoringVerifiedUtc -and -not $fullPlan.requests.'10') 'Mode change retained old monitoring/load acceptance.'
            Assert ((Get-Content "$phase\9-state.json" -Raw | ConvertFrom-Json).status -eq 'NeedsReverification') 'Mode change did not invalidate monitoring.'
            Assert ((Get-Content "$phase\10-state.json" -Raw | ConvertFrom-Json).status -eq 'NeedsReverification') 'Mode change did not invalidate the CPU scene.'
            Assert ((Get-Content "$phase\8-state.json" -Raw | ConvertFrom-Json).status -eq 'AwaitingHost') 'Full mode no longer requires real SQL workload installation.'
            Assert-PhaseTwoCpuParticipants $fullPlan
            $incomplete = $fullPlan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
            $incomplete.guests = @($incomplete.guests | Where-Object { $_ -ne 'SQL2019-GUEST' })
            Assert-Throws { Assert-PhaseTwoCpuParticipants $incomplete } 'original CPU scene requires'
        }
        finally {
            [IO.File]::WriteAllText("$bundle\plan.json", $savedPlan)
            $global:PhaseTwoTest.selectedGuests = $savedSelection
        }
    }
    Test 'Workload mode is restricted to checkpoint eight in both entry points' {
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 7 -WorkloadMode CpuOnly } 'only for checkpoint 8'
        Assert-Throws { & "$root\Start-Deployment.ps1" -Checkpoint 9 -WorkloadMode CpuOnly } 'only for checkpoint 8'
    }
    Test 'Run Command coordinator is opt-in, keeps host work interactive, and imports receipts on rerun' {
        $global:RunTransferCalls = New-Object 'System.Collections.Generic.List[int]'
        $global:RunTransferReady = $false
        $global:RunTransferFails = $false
        $stub = @'
function Sync-RunCommandBundleTransfer {
    param($Plan, [int]$Checkpoint, $BundleRoot, $Root, $WorkRoot)
    $global:RunTransferCalls.Add($Checkpoint)
    if ($global:RunTransferFails) { throw 'Offline VM agent transfer failure' }
    if ($global:RunTransferReady) {
        $null = New-TestReceipt $Checkpoint
        return [pscustomobject]@{ status = 'Received'; bundlePath = 'C:\ProgramData\InteractiveDeployment\Transfers\test\bundle' }
    }
    return [pscustomobject]@{ status = 'NotAvailable'; bundlePath = 'C:\ProgramData\InteractiveDeployment\Transfers\test\bundle' }
}
'@
        [IO.File]::WriteAllText("$deployment\shared\RunCommandTransfer.ps1", $stub)
        foreach ($number in 6, 7) {
            $global:RunTransferReady = $false
            & $script -Configuration $configuration -Checkpoint $number -RefreshHostStep -UseRunCommandTransfer
            $pending = Get-Content "$phase\$number-state.json" -Raw | ConvertFrom-Json
            Assert ($pending.status -ceq 'AwaitingHost' -and $pending.transfer.method -ceq 'RunCommand') 'Transfer completed host work remotely or lost its pending state.'
            $global:RunTransferReady = $true
            & $script -Configuration $configuration -Checkpoint $number -UseRunCommandTransfer
            Assert ((Get-Content "$phase\$number-state.json" -Raw | ConvertFrom-Json).status -ceq 'Completed') 'Imported receipt was not accepted.'
        }
        $lastGood = Get-Content "$bundle\results\7.json" -Raw
        $global:RunTransferFails = $true
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 7 -UseRunCommandTransfer } 'VM agent transfer failure'
        Assert ((Get-Content "$bundle\results\7.json" -Raw) -ceq $lastGood) 'Failed transfer overwrote a good local receipt.'
        $global:RunTransferFails = $false
        & $script -Configuration $configuration -Checkpoint 7 -UseRunCommandTransfer
        $before = $global:RunTransferCalls.Count
        & $script -Configuration $configuration -Checkpoint 8 -UseRunCommandTransfer
        Assert ($global:RunTransferCalls.Count -eq $before) 'Windows-only checkpoint eight unnecessarily transferred a bundle.'
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 9 -UseRunCommandTransfer } 'only to host checkpoints'
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 6 -UseBlobTransfer -UseRunCommandTransfer } 'not both'
        $global:PhaseTwoTest.selectedGuests = 'WIN2019-GUEST,WIN2022-GUEST,WIN2025-GUEST-01,RHEL94-GUEST,SQL2019-GUEST'
        $global:RunTransferReady = $false
        & $script -Configuration $configuration -Checkpoint 6 -SelectGuests -UseRunCommandTransfer
        foreach ($number in 6, 7, 8, 10) {
            if ($number -eq 10) { & $script -Configuration $configuration -Checkpoint 9 }
            $global:RunTransferReady = $false
            & $script -Configuration $configuration -Checkpoint $number -UseRunCommandTransfer
            Assert ((Get-Content "$phase\$number-state.json" -Raw | ConvertFrom-Json).status -ceq 'AwaitingHost') "Checkpoint $number did not wait for interactive host work."
            $global:RunTransferReady = $true
            & $script -Configuration $configuration -Checkpoint $number -UseRunCommandTransfer
            Assert ((Get-Content "$phase\$number-state.json" -Raw | ConvertFrom-Json).status -ceq 'Completed') "Checkpoint $number did not validate the imported receipt."
        }
    }
    Test 'Blob coordinator publishes pending work, imports completed receipts and surfaces transfer failures' {
        $global:PhaseTwoTransferCalls = New-Object 'System.Collections.Generic.List[string]'
        $global:PhaseTwoTransferReady = $false
        $global:PhaseTwoTransferFails = $false
        $transferStub = @'
param($Mode, $Checkpoint, $PlanPath, [switch]$AllowMissing)
$global:PhaseTwoTransferCalls.Add($Mode)
if ($Mode -eq 'Receive') {
    if ($global:PhaseTwoTransferFails) { throw 'Offline storage authentication failure' }
    if ($global:PhaseTwoTransferReady) {
        $null = New-TestReceipt $Checkpoint
        return (Join-Path (Split-Path -Parent $PlanPath) "results\$Checkpoint.json")
    }
    return [pscustomobject]@{ status = 'NotAvailable' }
}
if ($Mode -eq 'Publish') { return [pscustomobject]@{ accountName = 'stdemo'; version = 'version'; manifestHash = ('a' * 64) } }
throw "Unexpected transfer mode: $Mode"
'@
        [IO.File]::WriteAllText("$deployment\Sync-DeploymentBundle.ps1", $transferStub)
        & $script -Configuration $configuration -Checkpoint 6 -RefreshHostStep -UseBlobTransfer
        Assert (($global:PhaseTwoTransferCalls -join ',') -eq 'Receive,Publish') 'Pending work did not receive-then-publish.'
        Assert ((Get-Content "$phase\6-state.json" -Raw | ConvertFrom-Json).status -eq 'AwaitingHost') 'Publication was mistaken for completion.'
        $global:PhaseTwoTransferReady = $true
        & $script -Configuration $configuration -Checkpoint 6 -UseBlobTransfer
        Assert ((Get-Content "$phase\6-state.json" -Raw | ConvertFrom-Json).status -eq 'Completed') 'Imported host receipt was not validated.'
        $lastGood = Get-Content "$bundle\results\6.json" -Raw
        $global:PhaseTwoTransferFails = $true
        Assert-Throws { & $script -Configuration $configuration -Checkpoint 6 -UseBlobTransfer } 'storage authentication failure'
        Assert ((Get-Content "$bundle\results\6.json" -Raw) -ceq $lastGood) 'Failed transfer replaced last-good receipt.'
        Assert (@($global:PhaseTwoTransferCalls | Where-Object { $_ -eq 'Publish' }).Count -eq 1) 'Receipt import or failure republished host work.'
    }
}
finally {
    Remove-Item -LiteralPath $fixture -Recurse -Force
    Write-Host "Phase two: $($global:PhaseTwoTest.passed) passed; $($global:PhaseTwoTest.failed) failed."
}
if ($global:PhaseTwoTest.failed) { throw 'Phase-two offline tests failed.' }
