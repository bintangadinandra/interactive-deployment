# OFFLINE ONLY. Azure calls and approval prompts are mocked.
$ErrorActionPreference = 'Stop'
$sourceRoot = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('hv-alerts-test-' + [guid]::NewGuid().ToString('N'))
$root = Join-Path $fixture 'interactive-deployment'
New-Item -ItemType Directory -Path $root -Force | Out-Null
foreach ($directory in 'shared', 'checkpoints', 'Start-Deployment.ps1') {
    Copy-Item -LiteralPath (Join-Path $sourceRoot $directory) -Destination $root -Recurse
}
New-Item -ItemType Directory -Path (Join-Path $root 'assets') -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $sourceRoot 'assets\alerts') -Destination (Join-Path $root 'assets') -Recurse
. "$root\shared\Common.ps1"
. "$root\shared\PhaseTwo.ps1"
. "$root\shared\Monitoring.ps1"
. "$root\shared\Alerts.ps1"
$configuration = [ordered]@{
    subscriptionId = '11111111-1111-1111-1111-111111111111'; resourceGroup = 'rg-lab'
    region = 'eastus'; resourcePrefix = 'demo'; hostVmSize = 'Standard_E8s_v6'
}
$groupId = "/subscriptions/$($configuration.subscriptionId)/resourceGroups/rg-lab"
$workspaceId = "$groupId/providers/Microsoft.OperationalInsights/workspaces/law-demo"
$base = Join-Path $root ".local\$($configuration.subscriptionId)\rg-lab\demo"
$output = Join-Path $base 'alerts'
$script = Join-Path $root 'checkpoints\11-Alerts.ps1'
$plan = [ordered]@{
    subscriptionId = $configuration.subscriptionId; resourceGroup = 'rg-lab'; region = 'eastus'
    resourcePrefix = 'demo'; hostVmSize = 'Standard_E8s_v6'; hostName = 'vm-demo'
    tenantId = '22222222-2222-2222-2222-222222222222'; bundleId = 'offline-bundle'
}
$global:AlertTest = @{
    passed = 0; failed = 0; resources = @{}; answers = (New-Object 'System.Collections.Generic.Queue[string]')
    calls = (New-Object 'System.Collections.Generic.List[string]'); calibration = @(30000,5,15,14,30,15,30,15)
    queryError = $false; putFailure = ''; statusOverride = ''; wrongWorkspace = $false
}
function Assert([bool]$Value, [string]$Message) { if (-not $Value) { throw $Message } }
function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($failure -and $failure -match $Pattern) "Expected '$Pattern'; received '$failure'."
}
function Test([string]$Name, [scriptblock]$Action) {
    try { & $Action; $global:AlertTest.passed++; Write-Host "PASS $Name" }
    catch { $global:AlertTest.failed++; Write-Host "FAIL ${Name}: $($_.Exception.Message)" -ForegroundColor Red }
}
function Read-Host {
    param([string]$Prompt)
    if (-not $global:AlertTest.answers.Count) { throw "Unexpected prompt: $Prompt" }
    return $global:AlertTest.answers.Dequeue()
}
function Set-Answers([string[]]$Values) {
    $global:AlertTest.answers.Clear()
    foreach ($value in $Values) { $global:AlertTest.answers.Enqueue($value) }
}
function Reset-Alerts {
    $global:AlertTest.resources.Clear()
    $global:AlertTest.calls.Clear()
    $global:AlertTest.queryError = $false
    $global:AlertTest.putFailure = ''
    $global:AlertTest.statusOverride = ''
    $global:AlertTest.wrongWorkspace = $false
    $global:AlertTest.calibration = @(30000,5,15,14,30,15,30,15)
    if (Test-Path -LiteralPath "$output\settings.json") { Remove-Item -LiteralPath "$output\settings.json" -Force }
    Write-DeploymentJson "$base\phase-two\9-state.json" @{ status = 'Completed'; bundleId = $plan.bundleId }
    Set-Answers @('operator@example.test', 'CALIBRATE', 'ALERTS')
}
function Get-PutCalls {
    return @($global:AlertTest.calls | Where-Object { $_ -like 'rest --method put*' })
}
function az {
    $a = @($args)
    $global:LASTEXITCODE = 0
    $global:AlertTest.calls.Add(($a -join ' '))
    Assert ($a[[Array]::IndexOf($a, '--subscription') + 1] -eq $configuration.subscriptionId) 'Missing or wrong explicit subscription.'
    $result = switch ($a[0..1] -join ' ') {
        'account show' { @{ id = $configuration.subscriptionId; tenantId = $plan.tenantId; state = 'Enabled' }; break }
        'provider show' { return 'Registered' }
        'monitor log-analytics' {
            Assert ($a[2] -eq 'workspace') 'Queries must use REST, not the log-analytics extension.'
            @{
                id = $workspaceId; customerId = '33333333-3333-3333-3333-333333333333'
                location = 'eastus'; tags = @{ managedBy = 'interactive-deployment'; labPrefix = $(if ($global:AlertTest.wrongWorkspace) { 'other' } else { 'demo' }) }
            }; break
        }
        'resource list' { @($global:AlertTest.resources.Values); break }
        'rest --method' {
            $method = $a[[Array]::IndexOf($a, '--method') + 1]
            $url = $a[[Array]::IndexOf($a, '--url') + 1]
            if ($url -eq "/subscriptions/$($configuration.subscriptionId)/locations?api-version=2022-12-01") {
                @(@{ name = 'eastus' }); break
            }
            if ($method -eq 'post') {
                Assert ($url -eq 'https://api.loganalytics.io/v1/workspaces/33333333-3333-3333-3333-333333333333/query') 'Unexpected POST; notifications must never be tested automatically.'
                $body = Get-Content ($a[[Array]::IndexOf($a, '--body') + 1].Substring(1)) -Raw | ConvertFrom-Json
                Assert ($body.query -match 'ago\(15m\)' -and $body.query -match "tolower\(_ResourceId\) == '$($groupId.ToLowerInvariant())/providers/microsoft.hybridcompute/machines/vm-demo'") 'Calibration query is not scoped to this host and baseline window.'
                if ($global:AlertTest.queryError) { @{ error = @{ code = 'PartialError'; message = 'Incomplete results' } }; break }
                @{
                    tables = @(@{
                        name = 'PrimaryResult'
                        columns = @('BaselineNs','GuestCount','MinSamples','MinCoverageMinutes','MaxAgeSeconds','CpuAverage','CpuPeak','CpuSamples' | ForEach-Object { @{ name = $_ } })
                        rows = @(,$global:AlertTest.calibration)
                    })
                }; break
            }
            $id = ($url -split '\?')[0]
            if ($method -eq 'put') {
                if ($id -like "*$($global:AlertTest.putFailure)" -and $global:AlertTest.putFailure) {
                    $global:LASTEXITCODE = 1; return ''
                }
                Assert ($id.StartsWith("$groupId/providers/Microsoft.Insights/")) 'Mutation escaped the selected resource group.'
                $body = Get-Content ($a[[Array]::IndexOf($a, '--body') + 1].Substring(1)) -Raw | ConvertFrom-Json
                foreach ($tag in 'Workload','Environment','managedBy','labPrefix') { Assert (-not [string]::IsNullOrEmpty($body.tags.$tag)) "Creation missing policy tag $tag." }
                $body | Add-Member -NotePropertyName id -NotePropertyValue $id
                if ($id -match '/actionGroups/') {
                    $body.location = 'Global'
                    $status = if ($global:AlertTest.statusOverride) { $global:AlertTest.statusOverride } else { 'Enabled' }
                    $body.properties.emailReceivers[0] | Add-Member -NotePropertyName status -NotePropertyValue $status
                }
                $global:AlertTest.resources[$id] = $body
                return ''
            }
            Assert ($method -eq 'get' -and $global:AlertTest.resources.ContainsKey($id)) "Unexpected REST request: $method $url"
            $global:AlertTest.resources[$id]; break
        }
        default { throw "Unexpected Azure command: $($a -join ' ')" }
    }
    return (ConvertTo-Json -InputObject $result -Depth 40)
}
try {
    Write-DeploymentJson "$base\phase-two\bundle\plan.json" $plan
    Test 'Monitoring proof and workspace ownership are required before notifications' {
        Reset-Alerts
        Write-DeploymentJson "$base\phase-two\9-state.json" @{ status = 'Failed'; bundleId = $plan.bundleId }
        Assert-Throws { & $script -Configuration $configuration } 'checkpoint 9'
        Assert ((Get-PutCalls).Count -eq 0) 'Missing monitoring proof changed Azure.'
        Reset-Alerts
        $global:AlertTest.wrongWorkspace = $true
        Assert-Throws { & $script -Configuration $configuration } 'not owned'
        Assert ((Get-PutCalls).Count -eq 0) 'Foreign workspace changed Azure.'
    }
    Test 'Calibration and notification approval are separate fail-closed gates' {
        Reset-Alerts
        Set-Answers @('operator@example.test','NO')
        Assert-Throws { & $script -Configuration $configuration } 'calibration not approved'
        Assert ((Get-PutCalls).Count -eq 0) 'Unapproved calibration mutated Azure.'
        Reset-Alerts
        Set-Answers @('operator@example.test','CALIBRATE','NO')
        Assert-Throws { & $script -Configuration $configuration } 'deployment not approved'
        Assert ((Get-PutCalls).Count -eq 0 -and -not (Test-Path "$output\settings.json")) 'Unapproved notifications were persisted or deployed.'
    }
    Test 'Quiet calibration rejects missing guests, stale data, insufficient samples and active load' {
        foreach ($case in @(@(1,4),@(2,2),@(3,5),@(4,300),@(5,70),@(6,95),@(7,2),@(0,0))) {
            Reset-Alerts
            $global:AlertTest.calibration[$case[0]] = $case[1]
            Assert-Throws { & $script -Configuration $configuration } 'Calibration requires'
            Assert ((Get-PutCalls).Count -eq 0) 'Invalid calibration deployed notifications.'
        }
        Reset-Alerts
        $global:AlertTest.queryError = $true
        Assert-Throws { & $script -Configuration $configuration } 'partial results'
        Assert ((Get-PutCalls).Count -eq 0) 'Query error deployed notifications.'
    }
    Test 'Approved checkpoint creates exactly three scoped rules and one single-recipient Action Group' {
        Reset-Alerts
        & $script -Configuration $configuration
        Assert ((Get-PutCalls).Count -eq 4 -and $global:AlertTest.resources.Count -eq 4) 'Wrong resource count.'
        $group = $global:AlertTest.resources["$groupId/providers/Microsoft.Insights/actionGroups/ag-demo-lab"]
        Assert ($group.properties.emailReceivers.Count -eq 1 -and $group.properties.emailReceivers[0].emailAddress -eq 'operator@example.test' -and $group.properties.emailReceivers[0].useCommonAlertSchema) 'Wrong receiver or schema.'
        $rules = @($global:AlertTest.resources.Values | Where-Object id -match '/scheduledQueryRules/')
        foreach ($rule in $rules) {
            Assert ($rule.properties.scopes.Count -eq 1 -and $rule.properties.scopes[0] -eq $workspaceId) 'Wrong workspace scope.'
            Assert ($rule.properties.actions.actionGroups.Count -eq 1 -and $rule.properties.actions.actionGroups[0] -eq $group.id) 'Wrong action group.'
            Assert ($rule.properties.enabled -and $rule.properties.autoMitigate -and $rule.properties.evaluationFrequency -eq 'PT5M') 'Rule lifecycle/timing changed.'
        }
        $cpu = $rules | Where-Object id -match '/hv-host-cpu-high-'
        Assert ($cpu.properties.criteria.allOf[0].threshold -eq 80 -and $cpu.properties.windowSize -eq 'PT10M' -and $cpu.properties.criteria.allOf[0].query -match 'tolower\(_ResourceId\)') 'CPU operational definition was lost.'
        $wait = $rules | Where-Object id -match '/hv-guest-contention-high-'
        Assert ($wait.properties.criteria.allOf[0].threshold -eq 90000 -and $wait.properties.criteria.allOf[0].query -match 'percentile\(CounterValue,95\)' -and $wait.properties.criteria.allOf[0].query -match 'Guest in') 'Wait threshold was not calibrated or scoped.'
        $heartbeat = $rules | Where-Object id -match '/hv-heartbeat-missing-'
        Assert ($heartbeat.properties.overrideQueryTimeRange -eq 'P1D') 'Heartbeat lookback was lost.'
        foreach ($machine in (Get-PhaseTwoMachines ([pscustomobject]$plan))) {
            Assert ($heartbeat.properties.criteria.allOf[0].query.Contains("$groupId/providers/Microsoft.HybridCompute/machines/$machine".ToLowerInvariant())) "Heartbeat missing exact Arc identity for $machine."
        }
        $state = Get-Content "$output\state.json" -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Completed' -and $state.notificationDelivery -eq 'NotVerified' -and $state.alertLifecycle -eq 'NotVerified') 'Configuration was misreported as delivered/fired.'
    }
    Test 'Reruns reuse saved calibration and preserve matching resources without email tests' {
        $before = $global:AlertTest.calls.Count
        Set-Answers @('ALERTS')
        & $script -Configuration $configuration
        $calls = @($global:AlertTest.calls | Select-Object -Skip $before)
        Assert (@($calls | Where-Object { $_ -like 'rest --method put*' -or $_ -like 'rest --method post*' }).Count -eq 0) 'Rerun recreated resources, recalibrated, or sent a test.'
    }
    Test 'Foreign collisions and modified thresholds are rejected before creating any resources' {
        $cpuId = "$groupId/providers/Microsoft.Insights/scheduledQueryRules/hv-host-cpu-high-demo"
        $cpu = $global:AlertTest.resources[$cpuId]
        $before = (Get-PutCalls).Count
        $cpu.tags.labPrefix = 'other'
        Assert-Throws { & $script -Configuration $configuration } 'not owned'
        $cpu.tags.labPrefix = 'demo'
        $cpu.properties.criteria.allOf[0].threshold = 1
        Assert-Throws { & $script -Configuration $configuration } 'configuration differs'
        $cpu.properties.criteria.allOf[0].threshold = 80
        Assert ((Get-PutCalls).Count -eq $before) 'Collision/drift was overwritten.'
    }
    Test 'Location casing is normalized but wrong locations and recipient casing remain strict' {
        $group = $global:AlertTest.resources["$groupId/providers/Microsoft.Insights/actionGroups/ag-demo-lab"]
        $before = (Get-PutCalls).Count
        try {
            $group.location = 'eastus'
            Assert-Throws { & $script -Configuration $configuration } 'resource.location'
            $group.location = 'Global'
            $group.properties.emailReceivers[0].emailAddress = 'Operator@example.test'
            Assert-Throws { & $script -Configuration $configuration } 'emailAddress'
            Assert ((Get-PutCalls).Count -eq $before) 'Location or recipient mismatch changed Azure.'
        }
        finally {
            $group.location = 'Global'
            $group.properties.emailReceivers[0].emailAddress = 'operator@example.test'
        }
    }
    Test 'Extra recipients or action channels are never silently retained or overwritten' {
        $group = $global:AlertTest.resources["$groupId/providers/Microsoft.Insights/actionGroups/ag-demo-lab"]
        $receiver = $group.properties.emailReceivers[0]
        $group.properties.emailReceivers += $receiver
        Assert-Throws { & $script -Configuration $configuration } 'configuration differs'
        $group.properties.emailReceivers = @($receiver)
        $group.properties | Add-Member -NotePropertyName webhookReceivers -NotePropertyValue @(@{ name = 'unexpected' })
        Assert-Throws { & $script -Configuration $configuration } 'Unexpected action-group channel'
        $group.properties.PSObject.Properties.Remove('webhookReceivers')
    }
    Test 'Creation failures persist Failed and a retry creates only missing resources' {
        Reset-Alerts
        $global:AlertTest.putFailure = 'hv-guest-contention-high-demo'
        Assert-Throws { & $script -Configuration $configuration } 'Azure CLI failed'
        Assert ((Get-Content "$output\state.json" -Raw | ConvertFrom-Json).status -eq 'Failed') 'Failure not persisted.'
        Assert ($global:AlertTest.resources.Count -eq 2) 'Expected partial action group/CPU creation.'
        $global:AlertTest.putFailure = ''
        $before = (Get-PutCalls).Count
        Set-Answers @('ALERTS')
        & $script -Configuration $configuration
        Assert ((Get-PutCalls).Count - $before -eq 2) 'Retry did not preserve successful resources.'
    }
    Test 'Disabled email receiver blocks rule attachment after Action Group creation' {
        Reset-Alerts
        $global:AlertTest.statusOverride = 'Disabled'
        Assert-Throws { & $script -Configuration $configuration } 'receiver is not Enabled'
        Assert ($global:AlertTest.resources.Count -eq 1) 'Rules attached before receiver verification.'
    }
    Test 'Launcher dispatches checkpoint 11 with saved deployment defaults and no host operations' {
        Reset-Alerts
        Write-DeploymentJson "$root\deployment.json" $configuration
        Set-Answers @('','','','','operator@example.test','CALIBRATE','ALERTS')
        & "$root\Start-Deployment.ps1" -Checkpoint 11
        Assert ((Get-Content "$output\state.json" -Raw | ConvertFrom-Json).status -eq 'Completed') 'Launcher did not complete the alerts checkpoint.'
        Assert ($global:AlertTest.resources.Count -eq 4 -and $global:AlertTest.answers.Count -eq 0) 'Launcher used unexpected resources or prompts.'
    }
    Test 'Small demo alerts require only the selected guest baseline and exact heartbeat participants' {
        Reset-Alerts
        $plan.selectionRevision = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        $plan.guests = @('WIN2022-GUEST')
        Write-DeploymentJson "$base\phase-two\bundle\plan.json" $plan
        Assert-Throws { & $script -Configuration $configuration } 'another participant selection'
        Write-DeploymentJson "$base\phase-two\9-state.json" @{ status = 'Completed'; bundleId = $plan.bundleId; selectionRevision = $plan.selectionRevision }
        $global:AlertTest.calibration = @(30000,1,15,14,30,15,30,15)
        & $script -Configuration $configuration
        $heartbeat = $global:AlertTest.resources["$groupId/providers/Microsoft.Insights/scheduledQueryRules/hv-heartbeat-missing-demo"]
        $query = $heartbeat.properties.criteria.allOf[0].query
        Assert ($query -match 'WIN2022-GUEST' -and $query -notmatch 'WIN2025|WIN2019|SQL2019|RHEL94') 'Heartbeat expects unselected guests.'
        Assert ((Get-Content "$output\state.json" -Raw | ConvertFrom-Json).machines.Count -eq 2) 'Alerts did not record selected coverage.'
    }
    Test 'Expanding alert participants recalibrates and retries an interrupted approved reconciliation' {
        $plan.selectionRevision = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
        $plan.guests = @('WIN2022-GUEST', 'WIN2025-GUEST-01')
        Write-DeploymentJson "$base\phase-two\bundle\plan.json" $plan
        Write-DeploymentJson "$base\phase-two\9-state.json" @{ status = 'Completed'; bundleId = $plan.bundleId; selectionRevision = $plan.selectionRevision }
        $global:AlertTest.calibration = @(40000,2,15,14,30,15,30,15)
        $global:AlertTest.putFailure = 'hv-guest-contention-high-demo'
        Set-Answers @('CALIBRATE', 'ALERTS')
        Assert-Throws { & $script -Configuration $configuration } 'Azure CLI failed'
        $pending = Get-Content "$output\settings.json" -Raw | ConvertFrom-Json
        Assert ($pending.previousSettings -and $pending.selectionRevision -eq $plan.selectionRevision) 'Reconciliation lost the old approved definitions.'
        $global:AlertTest.putFailure = ''
        Set-Answers @('ALERTS')
        & $script -Configuration $configuration
        $heartbeat = $global:AlertTest.resources["$groupId/providers/Microsoft.Insights/scheduledQueryRules/hv-heartbeat-missing-demo"]
        Assert ($heartbeat.properties.criteria.allOf[0].query -match 'WIN2025-GUEST-01') 'Expanded guest is missing from heartbeat alerts.'
        Assert (-not (Get-Content "$output\settings.json" -Raw | ConvertFrom-Json).previousSettings) 'Completed reconciliation retained pending settings.'
    }
}
finally {
    Remove-Item -LiteralPath $fixture -Recurse -Force
    Write-Host "Alerts: $($global:AlertTest.passed) passed; $($global:AlertTest.failed) failed."
}
if ($global:AlertTest.failed) { throw 'Alert checkpoint offline tests failed.' }
