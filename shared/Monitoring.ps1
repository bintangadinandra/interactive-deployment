$ErrorActionPreference = 'Stop'

function Invoke-PhaseTwoLogsQuery {
    param([string]$SubscriptionId, [string]$WorkspaceCustomerId, [string]$Query, [string]$OutputDirectory)
    $queryFile = Join-Path $OutputDirectory 'monitoring-query.json'
    Write-DeploymentJson $queryFile @{ query = $Query }
    $response = Invoke-DeploymentAz $SubscriptionId @('rest', '--method', 'post',
        '--url', "https://api.loganalytics.io/v1/workspaces/$WorkspaceCustomerId/query",
        '--resource', 'https://api.loganalytics.io', '--body', "@$queryFile", '-o', 'json') | ConvertFrom-Json
    if ($response.error) {
        throw "Log Analytics query failed or returned partial results: $($response.error | ConvertTo-Json -Depth 20 -Compress)"
    }
    $tables = @($response.tables | Where-Object name -eq 'PrimaryResult')
    if ($tables.Count -ne 1) { throw 'Log Analytics query response must contain one PrimaryResult table.' }
    return $tables[0]
}

function Wait-PhaseTwoProvisioning {
    param([string]$SubscriptionId, [string]$ResourceId, [string]$ApiVersion, [int]$WaitSeconds = 600)
    $deadline = [datetime]::UtcNow.AddSeconds($WaitSeconds)
    do {
        $resource = Invoke-DeploymentAz $SubscriptionId @('rest', '--method', 'get', '--url', "${ResourceId}?api-version=$ApiVersion", '-o', 'json') | ConvertFrom-Json
        $status = $resource.properties.provisioningState
        Write-Host "[$($ResourceId.Split('/')[-1])] Provisioning: $status."
        if ($status -eq 'Succeeded') { return }
        if ($status -notin 'Accepted', 'Creating', 'Updating', 'InProgress') { throw "Resource $ResourceId has unexpected provisioning state '$status'." }
        if ([datetime]::UtcNow -ge $deadline) { throw "Provisioning timed out for $ResourceId (state $status)." }
        Start-Sleep -Seconds 10
    } while ($true)
}

function Invoke-PhaseTwoMonitoring {
    param($Plan, [string]$Root, [string]$OutputDirectory, [int]$WaitSeconds = 1200)
    $sub = $Plan.subscriptionId
    $groupId = "/subscriptions/$sub/resourceGroups/$($Plan.resourceGroup)"
    $workspaceId = "$groupId/providers/Microsoft.OperationalInsights/workspaces/law-$($Plan.resourcePrefix)"
    Write-Host "Monitoring preflight: reading workspace law-$($Plan.resourcePrefix)..."
    $workspace = Invoke-DeploymentAz $sub @('monitor', 'log-analytics', 'workspace', 'show', '-g', $Plan.resourceGroup, '-n', "law-$($Plan.resourcePrefix)", '-o', 'json') | ConvertFrom-Json
    Assert-PhaseTwoOwnedResource $workspace $Plan
    if ($workspace.id -ne $workspaceId -or $workspace.location -ne $Plan.region) { throw 'Unexpected monitoring workspace identity or region.' }
    $machines = @(Get-PhaseTwoMachines $Plan)
    $workloads = @(Get-PhaseTwoWorkloads $Plan)
    Write-Host "Monitoring preflight: checking $($machines.Count) selected Arc machine registrations..."
    $cloud = Invoke-DeploymentAz $sub @('connectedmachine', 'list', '-g', $Plan.resourceGroup, '-o', 'json') | ConvertFrom-Json
    foreach ($machine in (Get-PhaseTwoMachines $Plan)) {
        $entry = @($cloud | Where-Object name -eq $machine)
        if ($entry.Count -ne 1 -or $entry[0].status -ne 'Connected') { throw "Arc machine $machine is missing or disconnected." }
        Assert-PhaseTwoOwnedResource $entry[0] $Plan
    }
    Write-Host 'Monitoring preflight: checking existing resource ownership...'
    $existing = Invoke-DeploymentAz $sub @('resource', 'list', '-g', $Plan.resourceGroup, '-o', 'json') | ConvertFrom-Json
    $assets = Join-Path $Root 'assets'
    $mapping = [ordered]@{
        'dcr-hyperv-host' = @($Plan.hostName)
        'dcr-windows-guests' = @('WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'SQL2019-GUEST')
        'dcr-linux-guests' = @('RHEL94-GUEST')
        'dcr-sql-servers' = @('SQL2019-GUEST')
    }
    if ('SQL' -notin $workloads) { $mapping.Remove('dcr-sql-servers') }
    foreach ($name in @($mapping.Keys)) {
        $mapping[$name] = @($mapping[$name] | Where-Object { $_ -in $machines })
        if ($mapping[$name].Count -eq 0) { $mapping.Remove($name) }
    }
    $payloads = @()
    foreach ($name in $mapping.Keys) {
        $body = Convert-PhaseTwoMonitoringPayload (Get-Content (Join-Path $assets "dcr\$name.json") -Raw) $Plan
        $body | Add-Member -NotePropertyName tags -NotePropertyValue (Get-PhaseTwoTags $Plan) -Force
        foreach ($destination in $body.properties.destinations.logAnalytics) {
            if ($destination.workspaceResourceId -ne $workspaceId) { throw 'DCR points outside the intended workspace.' }
        }
        $id = "$groupId/providers/Microsoft.Insights/dataCollectionRules/$name-$($Plan.resourcePrefix)"
        foreach ($collision in @($existing | Where-Object id -eq $id)) { Assert-PhaseTwoOwnedResource $collision $Plan }
        $payloads += @{ Id = $id; Body = $body; Name = $name }
    }
    # This focused workbook avoids the original workbook's optional SQL Arc/Change Tracking dependencies.
    $workbookPath = Join-Path $OutputDirectory 'workbook-id.json'
    if (Test-Path -LiteralPath $workbookPath) { $workbookGuid = (Get-Content $workbookPath -Raw | ConvertFrom-Json).id }
    else { $workbookGuid = [guid]::NewGuid().ToString(); Write-DeploymentJson $workbookPath @{ id = $workbookGuid } }
    $parsedGuid = [guid]::Empty
    if (-not [guid]::TryParse($workbookGuid, [ref]$parsedGuid)) { throw 'Invalid saved workbook ID.' }
    $workbookId = "$groupId/providers/Microsoft.Insights/workbooks/$workbookGuid"
    foreach ($collision in @($existing | Where-Object id -eq $workbookId)) { Assert-PhaseTwoOwnedResource $collision $Plan }
    Write-Host "Creates/updates $($mapping.Count) applicable DCRs, selected workload schemas, AMA/associations and a focused workbook for: $($machines -join ', '). Existing owned definitions will be overwritten. Log Analytics ingestion incurs charges; no alerts, email, SQL PAYG or patch schedules."
    if ((Read-Host 'Type MONITOR to approve monitoring configuration and ingestion costs') -cne 'MONITOR') { throw 'Monitoring not approved.' }
    foreach ($machine in (Get-PhaseTwoMachines $Plan)) {
        $region = if ($machine -eq 'SQL2019-GUEST') { $Plan.sqlArcRegion } else { $Plan.region }
        $type = if ($machine -eq 'RHEL94-GUEST') { 'AzureMonitorLinuxAgent' } else { 'AzureMonitorWindowsAgent' }
        Write-Host "[$machine] Checking $type in $region..."
        $extensions = Invoke-DeploymentAz $sub @('connectedmachine', 'extension', 'list', '-g', $Plan.resourceGroup, '--machine-name', $machine, '-o', 'json') | ConvertFrom-Json
        $ama = @(foreach ($extension in $extensions) {
            $properties = if ($null -ne $extension.properties) { $extension.properties } else { $extension }
            if ($extension.name -eq $type -or $extension.typePropertiesType -eq $type -or $properties.type -eq $type) {
                [pscustomobject]@{
                    publisher = $properties.publisher
                    provisioningState = $properties.provisioningState
                }
            }
        })
        if ($ama.Count) {
            if ($ama.Count -ne 1 -or $ama[0].publisher -ne 'Microsoft.Azure.Monitor' -or $ama[0].provisioningState -ne 'Succeeded') {
                $details = ($ama | ForEach-Object { "publisher='$($_.publisher)', state='$($_.provisioningState)'" }) -join '; '
                throw "Existing AMA on $machine differs or is not Succeeded (matches=$($ama.Count); $details). Investigate rather than reinstalling."
            }
            Write-Host "[$machine] Existing AMA is Succeeded; no reinstall."
        }
        else {
            $tags = Get-PhaseTwoTags $Plan
            $tagArguments = @($tags.Keys | ForEach-Object { "$_=$($tags[$_])" })
            Write-Host "[$machine] Installing $type. Azure CLI waits for this operation; it can take several minutes. Check this machine's Arc > Extensions page while waiting."
            Invoke-DeploymentAz $sub (@('connectedmachine', 'extension', 'create', '-g', $Plan.resourceGroup, '--machine-name', $machine,
                '--location', $region, '--name', $type, '--publisher', 'Microsoft.Azure.Monitor', '--type', $type,
                '--enable-auto-upgrade', 'true', '-o', 'none', '--tags') + $tagArguments) | Out-Null
            Write-Host "[$machine] AMA creation request completed."
        }
    }
    function Put-MonitoringResource([string]$Id, [string]$Api, $Body) {
        $file = Join-Path $OutputDirectory 'monitoring-put.json'
        Write-DeploymentJson $file $Body
        Invoke-DeploymentAz $sub @('rest', '--method', 'put', '--url', "${Id}?api-version=$Api", '--body', "@$file", '-o', 'none') | Out-Null
    }
    foreach ($schema in Get-ChildItem (Join-Path $assets 'schema\*-table.json')) {
        $body = Get-Content $schema.FullName -Raw | ConvertFrom-Json
        $name = $body.properties.schema.name
        if ($name -notin 'HvSqlMemory_CL', 'HvLinuxDisk_CL') { throw "Unexpected table schema: $name." }
        if ($name -eq 'HvSqlMemory_CL' -and 'SQL' -notin $workloads) { continue }
        if ($name -eq 'HvLinuxDisk_CL' -and 'RHEL' -notin $workloads) { continue }
        Write-Host "[$name] Applying custom table schema..."
        Put-MonitoringResource "$workspaceId/tables/$name" '2022-10-01' $body
        Wait-PhaseTwoProvisioning $sub "$workspaceId/tables/$name" '2022-10-01'
    }
    foreach ($payload in $payloads) {
        Write-Host "[$($payload.Name)] Applying data collection rule..."
        Put-MonitoringResource $payload.Id '2023-03-11' $payload.Body
        Wait-PhaseTwoProvisioning $sub $payload.Id '2023-03-11'
        foreach ($machine in $mapping[$payload.Name]) {
            $machineId = "$groupId/providers/Microsoft.HybridCompute/machines/$machine"
            $associationId = "$machineId/providers/Microsoft.Insights/dataCollectionRuleAssociations/assoc-$($payload.Name)-$($Plan.resourcePrefix)"
            Write-Host "[$machine] Checking association with $($payload.Name)..."
            $associationListUrl = "${machineId}/providers/Microsoft.Insights/dataCollectionRuleAssociations?api-version=2023-03-11"
            $associations = @(
                do {
                    $page = Invoke-DeploymentAz $sub @('rest', '--method', 'get', '--url', $associationListUrl, '-o', 'json') | ConvertFrom-Json
                    if ($null -eq $page.value) { throw "Association list response for $machine is missing value." }
                    $page.value
                    $associationListUrl = $page.nextLink
                } while ($associationListUrl)
            )
            $sameName = @($associations | Where-Object id -eq $associationId)
            if (@($sameName | Where-Object { $_.dataCollectionRuleId -ne $payload.Id -and $_.properties.dataCollectionRuleId -ne $payload.Id }).Count) {
                throw 'An existing named association points to a different DCR. No overwrite permitted.'
            }
            if (-not @($associations | Where-Object { $_.dataCollectionRuleId -eq $payload.Id -or $_.properties.dataCollectionRuleId -eq $payload.Id }).Count) {
                Write-Host "[$machine] Creating association with $($payload.Name)..."
                Put-MonitoringResource $associationId '2023-03-11' @{ properties = @{ dataCollectionRuleId = $payload.Id } }
            }
            Write-Host "[$machine] Association with $($payload.Name) configured."
        }
    }
    $scope = $groupId.ToLowerInvariant()
    $resourceIds = ($machines | ForEach-Object { "'$scope/providers/microsoft.hybridcompute/machines/$($_.ToLowerInvariant())'" }) -join ','
    $scopeFilter = "| where tolower(_ResourceId) in ($resourceIds)"
    $guests = ($machines | Where-Object { $_ -ne $Plan.hostName } | ForEach-Object { "'$($_.ToUpperInvariant())'" }) -join ','
    $items = @()
    foreach ($panel in @(
        @('Guest CPU utilization (%)', "Perf | where TimeGenerated > ago(30m) $scopeFilter | where ObjectName in ('Processor', 'Processor Information') and CounterName == '% Processor Time' and InstanceName in~ ('_Total', 'total') | summarize CpuPercent=avg(CounterValue) by bin(TimeGenerated,1m),Computer"),
        @('Host hypervisor CPU utilization (%)', "Perf | where TimeGenerated > ago(30m) $scopeFilter | where ObjectName == 'Hyper-V Hypervisor Logical Processor' and CounterName == '% Total Run Time' and InstanceName == '_Total' | summarize CpuPercent=avg(CounterValue) by bin(TimeGenerated,1m),Computer"),
        @('Hyper-V scheduling wait by guest (nanoseconds)', "Perf | where TimeGenerated > ago(30m) $scopeFilter | where ObjectName == 'Hyper-V Hypervisor Virtual Processor' and CounterName == 'CPU Wait Time Per Dispatch' and InstanceName contains ':' | extend Guest=toupper(tostring(split(InstanceName, ':')[0])) | where Guest in ($guests) | summarize MeanWaitNs=avg(CounterValue) by bin(TimeGenerated,1m),Guest"),
        @('SQL memory', "HvSqlMemory_CL | where TimeGenerated > ago(30m) $scopeFilter | project TimeGenerated,Computer,TotalMemoryMB,MaxMemoryMB,OsAvailableMB"),
        @('Linux disk latency', "HvLinuxDisk_CL | where TimeGenerated > ago(30m) $scopeFilter | project TimeGenerated,Computer,Device,ReadAwaitMs,WriteAwaitMs")
    )) {
        if ($panel[0] -eq 'SQL memory' -and 'SQL' -notin $workloads) { continue }
        if ($panel[0] -eq 'Linux disk latency' -and 'RHEL' -notin $workloads) { continue }
        $items += @{ type = 3; content = @{ version = 'KqlItem/1.0'; title = $panel[0]; query = $panel[1]; queryType = 0; resourceType = 'microsoft.operationalinsights/workspaces'; crossComponentResources = @($workspaceId); visualization = 'timechart'; chartSettings = @{ showLegend = $true; showMetrics = $false }; size = 0 } }
    }
    $serialized = @{ version = 'Notebook/1.0'; items = $items; isLocked = $false } | ConvertTo-Json -Depth 30 -Compress
    Write-Host 'Deploying the monitoring workbook...'
    Put-MonitoringResource $workbookId '2022-04-01' @{
        location = $Plan.region; kind = 'shared'; tags = (Get-PhaseTwoTags $Plan)
        properties = @{ displayName = "Hyper-V lab - $($Plan.resourcePrefix)"; category = 'workbook'; version = '1.0'; sourceId = $workspaceId; serializedData = $serialized }
    }
    $query = @"
union
(Heartbeat | where TimeGenerated > ago(10m) $scopeFilter | project Kind='Heartbeat',ResourceId=tolower(_ResourceId)),
(Perf | where TimeGenerated > ago(10m) $scopeFilter | project Kind='Perf',ResourceId=tolower(_ResourceId)),
(Perf | where TimeGenerated > ago(10m) $scopeFilter | where CounterName == 'CPU Wait Time Per Dispatch' | project Kind='HyperV',ResourceId=tolower(_ResourceId))
"@
    if ('SQL' -in $workloads) {
        $query += ",`n(Perf | where TimeGenerated > ago(10m) $scopeFilter | where ObjectName startswith 'SQLServer:' | project Kind='SQL',ResourceId=tolower(_ResourceId)),`n(HvSqlMemory_CL | where TimeGenerated > ago(10m) $scopeFilter | project Kind='HvSqlMemory_CL',ResourceId=tolower(_ResourceId))"
    }
    if ('RHEL' -in $workloads) {
        $query += ",`n(HvLinuxDisk_CL | where TimeGenerated > ago(10m) $scopeFilter | project Kind='HvLinuxDisk_CL',ResourceId=tolower(_ResourceId))"
    }
    $query += "`n| summarize by Kind,ResourceId"
    $deadline = [datetime]::UtcNow.AddSeconds($WaitSeconds)
    do {
        Write-Host 'Querying Log Analytics for fresh selected-participant telemetry and applicable workload streams...'
        $table = Invoke-PhaseTwoLogsQuery $sub $workspace.customerId $query $OutputDirectory
        $columns = @($table.columns | ForEach-Object { $_.name })
        if ($columns.Count -ne 2 -or 'Kind' -notin $columns -or 'ResourceId' -notin $columns -or $null -eq $table.rows) {
            throw 'Log Analytics query response is missing the expected Kind/ResourceId columns or rows.'
        }
        $kindIndex = [Array]::IndexOf($columns, 'Kind')
        $resourceIndex = [Array]::IndexOf($columns, 'ResourceId')
        $rows = @(foreach ($row in $table.rows) {
            if ($row.Count -ne $columns.Count -or $row[$kindIndex] -isnot [string] -or $row[$resourceIndex] -isnot [string]) {
                throw 'Log Analytics query returned a malformed telemetry row.'
            }
            [pscustomobject]@{ Kind = $row[$kindIndex]; ResourceId = $row[$resourceIndex] }
        })
        Write-Host "Log Analytics returned $($rows.Count) telemetry coverage rows."
        $missing = $null
        try { Assert-PhaseTwoTelemetryRows $rows $Plan }
        catch { $missing = $_.Exception.Message }
        if (-not $missing) { break }
        Write-Host "$missing Waiting for fresh ingestion (up to $WaitSeconds seconds)."
        if ([datetime]::UtcNow -ge $deadline) { throw "Monitoring is configured, but telemetry acceptance timed out: $missing Rerun checkpoint 9 after diagnosis; no Completed state was recorded." }
        Start-Sleep -Seconds 30
    } while ($true)
    Write-DeploymentJson (Join-Path $OutputDirectory 'telemetry.json') @{ verifiedUtc = [datetime]::UtcNow.ToString('o'); rows = @($rows); workbookId = $workbookId; machines = $machines; selectionRevision = $Plan.selectionRevision }
    Write-Host "Fresh telemetry verified for $($machines.Count) selected participants. Workbook: $workbookId"
}
