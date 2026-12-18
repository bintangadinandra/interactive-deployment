$ErrorActionPreference = 'Stop'

function Assert-DeploymentAlertDefinition {
    param($Expected, $Actual, [string]$Path = 'resource')
    if ($Expected -is [System.Collections.IDictionary]) {
        foreach ($key in $Expected.Keys) {
            Assert-DeploymentAlertDefinition $Expected[$key] $Actual.$key "$Path.$key"
        }
    }
    elseif ($Expected -is [pscustomobject]) {
        foreach ($property in $Expected.PSObject.Properties) {
            Assert-DeploymentAlertDefinition $property.Value $Actual.($property.Name) "$Path.$($property.Name)"
        }
    }
    elseif ($Expected -is [array]) {
        if ($null -eq $Actual -or @($Actual).Count -ne $Expected.Count) { throw "Alert configuration differs at $Path. No overwrite permitted." }
        for ($i = 0; $i -lt $Expected.Count; $i++) {
            Assert-DeploymentAlertDefinition $Expected[$i] $Actual[$i] "$Path[$i]"
        }
    }
    elseif ($Path -ceq 'resource.location' -and $Expected -is [string] -and $Actual -is [string]) {
        if (-not [string]::Equals($Expected, $Actual, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Alert configuration differs at $Path. No overwrite permitted."
        }
    }
    elseif ($null -eq $Actual -or $Expected -cne $Actual) {
        throw "Alert configuration differs at $Path. No overwrite permitted."
    }
}

function Assert-DeploymentAlertResource {
    param($Resource, $Definition, $Plan)
    if ($Resource.id -ne $Definition.Id) { throw 'Unexpected alert resource identity.' }
    Assert-PhaseTwoOwnedResource $Resource $Plan
    Assert-DeploymentAlertDefinition $Definition.Body $Resource
    if ($Definition.Kind -eq 'ActionGroup') {
        foreach ($property in $Resource.properties.PSObject.Properties) {
            if ($property.Name -like '*Receivers' -and $property.Name -ne 'emailReceivers' -and @($property.Value).Count -gt 0) {
                throw "Unexpected action-group channel $($property.Name). No notification attachment permitted."
            }
        }
        if ($Resource.properties.emailReceivers[0].status -ne 'Enabled') {
            throw 'Email receiver is not Enabled. Inspect Azure verification/subscription status before continuing.'
        }
    }
}

function Get-DeploymentWaitBaseline {
    param($Plan, [string]$WorkspaceCustomerId, [string]$OutputDirectory)
    $groupId = "/subscriptions/$($Plan.subscriptionId)/resourceGroups/$($Plan.resourceGroup)"
    $hostId = "$groupId/providers/Microsoft.HybridCompute/machines/$($Plan.hostName)".ToLowerInvariant()
    $guests = @(Get-PhaseTwoMachines $Plan | Where-Object { $_ -ne $Plan.hostName })
    $names = ($guests | ForEach-Object { "'$($_.ToUpperInvariant())'" }) -join ','
    $query = @"
let hostCpu = Perf
| where TimeGenerated > ago(15m) and tolower(_ResourceId) == '$hostId'
| where ObjectName == 'Hyper-V Hypervisor Logical Processor' and CounterName == '% Total Run Time' and InstanceName == '_Total'
| summarize CpuAverage=avg(CounterValue), CpuPeak=max(CounterValue), CpuSamples=count();
let waits = Perf
| where TimeGenerated > ago(15m) and tolower(_ResourceId) == '$hostId'
| where ObjectName == 'Hyper-V Hypervisor Virtual Processor' and CounterName == 'CPU Wait Time Per Dispatch' and InstanceName contains ':'
| extend Guest=toupper(tostring(split(InstanceName, ':')[0]))
| where Guest in ($names)
| summarize P95Ns=percentile(CounterValue,95), Samples=dcount(bin(TimeGenerated,1m)), FirstSeen=min(TimeGenerated), LastSeen=max(TimeGenerated) by Guest
| summarize BaselineNs=max(P95Ns), GuestCount=count(), MinSamples=min(Samples),
    MinCoverageMinutes=min(todouble(datetime_diff('second',LastSeen,FirstSeen))/60.0),
    MaxAgeSeconds=max(datetime_diff('second',now(),LastSeen));
waits | extend JoinKey=1
| join kind=inner (hostCpu | extend JoinKey=1) on JoinKey
| project BaselineNs,GuestCount,MinSamples,MinCoverageMinutes,MaxAgeSeconds,CpuAverage,CpuPeak,CpuSamples
"@
    Write-Host 'Reading the last 15 minutes of host CPU and per-guest scheduling wait for calibration...'
    $table = Invoke-PhaseTwoLogsQuery $Plan.subscriptionId $WorkspaceCustomerId $query $OutputDirectory
    $columns = @($table.columns | ForEach-Object { $_.name })
    if (($columns -join ',') -cne 'BaselineNs,GuestCount,MinSamples,MinCoverageMinutes,MaxAgeSeconds,CpuAverage,CpuPeak,CpuSamples' -or
        @($table.rows).Count -ne 1 -or $table.rows[0].Count -ne 8) { throw 'Malformed scheduling-wait calibration response.' }
    $values = @($table.rows[0])
    foreach ($value in $values) {
        if ($null -eq $value -or ($value -isnot [long] -and $value -isnot [int] -and $value -isnot [double] -and $value -isnot [decimal]) -or
            [double]::IsNaN([double]$value) -or [double]::IsInfinity([double]$value) -or $value -lt 0) {
            throw 'Scheduling-wait calibration contains missing or invalid measurements.'
        }
    }
    if ($values[0] -le 0 -or $values[1] -ne $guests.Count -or $values[2] -lt 10 -or
        $values[3] -lt 12 -or $values[4] -gt 180 -or $values[5] -ge 50 -or $values[6] -ge 80 -or $values[7] -lt 10) {
        throw 'Calibration requires fresh coverage of all five guests over at least 12 minutes, ten samples per guest/host, and quiet host CPU (average <50%, peak <80%). Wait for a quiet 15-minute window and rerun.'
    }
    return @{
        p95Ns = [double]$values[0]
        thresholdNs = [math]::Ceiling(3 * [double]$values[0])
        measuredUtc = [datetime]::UtcNow.ToString('o')
    }
}

function Get-DeploymentAlertDefinitions {
    param($Plan, [string]$Root, [string]$Recipient, [double]$WaitThresholdNs)
    $groupId = "/subscriptions/$($Plan.subscriptionId)/resourceGroups/$($Plan.resourceGroup)"
    $workspaceId = "$groupId/providers/Microsoft.OperationalInsights/workspaces/law-$($Plan.resourcePrefix)"
    $hostId = "$groupId/providers/Microsoft.HybridCompute/machines/$($Plan.hostName)".ToLowerInvariant()
    $actionId = "$groupId/providers/Microsoft.Insights/actionGroups/ag-$($Plan.resourcePrefix)-lab"
    @{
        Id = $actionId; Kind = 'ActionGroup'; Api = '2021-09-01'
        Body = @{
            location = 'global'; tags = (Get-PhaseTwoTags $Plan)
            properties = @{
                groupShortName = "arc-$($Plan.resourcePrefix)"; enabled = $true
                emailReceivers = @(@{ name = 'LabOperator'; emailAddress = $Recipient; useCommonAlertSchema = $true })
            }
        }
    }
    $kit = Join-Path (Split-Path -Parent $Root) 'lab-kit'
    foreach ($name in 'hv-host-cpu-high', 'hv-guest-contention-high', 'hv-heartbeat-missing') {
        $source = Get-Content -LiteralPath (Join-Path $kit "alerts\$name.json") -Raw
        $body = Convert-PhaseTwoMonitoringPayload $source $Plan
        $body.name = "$name-$($Plan.resourcePrefix)"
        $body.properties.displayName = $body.name
        $body.properties.scopes = @($workspaceId)
        $body.properties.actions.actionGroups = @($actionId)
        $condition = $body.properties.criteria.allOf[0]
        if ($name -eq 'hv-heartbeat-missing') {
            $expected = (@(Get-PhaseTwoMachines $Plan) | ForEach-Object {
                "'$_','$("$groupId/providers/Microsoft.HybridCompute/machines/$_".ToLowerInvariant())'"
            }) -join ','
            $condition.query = @"
let expected=datatable(Computer:string,ResourceId:string)[$expected];
let lastbeats=Heartbeat | extend ResourceId=tolower(_ResourceId)
| where ResourceId in (expected | project ResourceId)
| summarize Seen=max(TimeGenerated) by ResourceId;
expected | join kind=leftouter lastbeats on ResourceId
| project Computer,Value=iff(isnull(Seen),1440.0,todouble(datetime_diff('second',now(),Seen))/60.0)
"@
        }
        else {
            $condition.query = $condition.query.Replace("Computer == `"$($Plan.hostName)`"", "tolower(_ResourceId) == '$hostId'")
            if ($name -eq 'hv-guest-contention-high') {
                $guests = (@(Get-PhaseTwoMachines $Plan | Where-Object { $_ -ne $Plan.hostName }) | ForEach-Object { "'$($_.ToUpperInvariant())'" }) -join ','
                $condition.query = $condition.query.Replace('tostring(split(InstanceName,":")[0])', 'toupper(tostring(split(InstanceName,":")[0]))').
                    Replace('| summarize Value=', "| where Guest in ($guests) | summarize Value=")
                $condition.threshold = $WaitThresholdNs
                $body.properties.description = "Lab: wait threshold is 3x the highest measured quiet per-guest P95 wait, in nanoseconds. Notifications approved separately."
            }
        }
        @{
            Id = "$groupId/providers/Microsoft.Insights/scheduledQueryRules/$($body.name)"
            Kind = 'Rule'; Api = '2023-12-01'
            Body = @{ location = $Plan.region; tags = (Get-PhaseTwoTags $Plan); properties = $body.properties }
        }
    }
}
