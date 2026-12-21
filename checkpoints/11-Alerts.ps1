[CmdletBinding()]
param([Parameter(Mandatory = $true)][System.Collections.IDictionary]$Configuration)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. "$root\shared\Common.ps1"
. "$root\shared\PhaseTwo.ps1"
. "$root\shared\Monitoring.ps1"
. "$root\shared\Alerts.ps1"
foreach ($key in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
    if (-not (Test-DeploymentInput $key $Configuration[$key])) { throw "Invalid alert configuration: $key." }
}
$sub = $Configuration.subscriptionId
$groupId = "/subscriptions/$sub/resourceGroups/$($Configuration.resourceGroup)"
$base = Join-Path $root ".local\$sub\$($Configuration.resourceGroup)\$($Configuration.resourcePrefix)"
$output = Join-Path $base 'alerts'
$statePath = Join-Path $output 'state.json'
$settingsPath = Join-Path $output 'settings.json'
$state = [ordered]@{
    checkpoint = 11; status = 'InProgress'; notificationDelivery = 'NotVerified'; alertLifecycle = 'NotVerified'
    updatedUtc = [datetime]::UtcNow.ToString('o')
}
try {
    Write-Host 'Checking monitoring checkpoint, Azure scope and alert resource ownership...'
    $plan = Get-Content -LiteralPath (Join-Path $base 'phase-two\bundle\plan.json') -Raw | ConvertFrom-Json
    foreach ($key in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
        if ($plan.$key -ne $Configuration[$key]) { throw "Alert bundle scope differs at $key." }
    }
    if ($plan.hostName -ne "vm-$($Configuration.resourcePrefix)" -or -not $plan.bundleId) { throw 'Unexpected alert bundle host identity.' }
    $previous = Get-Content -LiteralPath (Join-Path $base 'phase-two\9-state.json') -Raw | ConvertFrom-Json
    if ($previous.status -ne 'Completed' -or $previous.bundleId -ne $plan.bundleId) { throw 'Complete local checkpoint 9 for this bundle first.' }
    Assert-PhaseTwoSelection $previous $plan
    $participants = @(Get-PhaseTwoMachines $plan)
    $account = Invoke-DeploymentAz $sub @('account', 'show', '-o', 'json') | ConvertFrom-Json
    if ($account.id -ne $sub -or $account.tenantId -ne $plan.tenantId -or $account.state -ne 'Enabled') { throw 'Wrong Azure subscription or tenant.' }
    $provider = Invoke-DeploymentAz $sub @('provider', 'show', '--namespace', 'Microsoft.Insights', '--query', 'registrationState', '-o', 'tsv')
    if ($provider -ne 'Registered') { throw 'Microsoft.Insights must be Registered. Ask the subscription administrator; no registration or RBAC changes are performed.' }
    $workspace = Invoke-DeploymentAz $sub @('monitor', 'log-analytics', 'workspace', 'show', '-g', $plan.resourceGroup, '-n', "law-$($plan.resourcePrefix)", '-o', 'json') | ConvertFrom-Json
    Assert-PhaseTwoOwnedResource $workspace $plan
    if ($workspace.id -ne "$groupId/providers/Microsoft.OperationalInsights/workspaces/law-$($plan.resourcePrefix)" -or $workspace.location -ne $plan.region) {
        throw 'Unexpected alert workspace identity or region.'
    }
    $inventory = Invoke-DeploymentAz $sub @('resource', 'list', '-g', $plan.resourceGroup, '-o', 'json') | ConvertFrom-Json
    $oldSettings = $null
    $selectionChanged = $false
    $needsCalibration = -not (Test-Path -LiteralPath $settingsPath)
    if (Test-Path -LiteralPath $settingsPath) {
        $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
        if ($settings.bundleId -ne $plan.bundleId -or $settings.workspaceId -ne $workspace.id) { throw 'Saved alert settings belong to another bundle or workspace.' }
        $selectionChanged = $settings.selectionRevision -cne $plan.selectionRevision
        if ($selectionChanged) { $oldSettings = $settings; $needsCalibration = $true }
        elseif ($settings.previousSettings) { $oldSettings = $settings.previousSettings; $selectionChanged = $true }
    }
    if ($needsCalibration) {
        $recipient = if ($oldSettings) { $oldSettings.recipient } else { (Read-Host 'Single approved email recipient (saved only in git-ignored local alert settings)').Trim() }
        $address = New-Object System.Net.Mail.MailAddress($recipient)
        if ($address.Address -cne $recipient) { throw 'Enter one email address without a display name.' }
        Write-Host 'Stop the CPU scene and leave the lab quiet for at least 15 minutes. Do not start another load run during calibration.'
        if ((Read-Host 'Type CALIBRATE to confirm a quiet baseline and query it') -cne 'CALIBRATE') { throw 'Quiet baseline calibration not approved.' }
        $baseline = Get-DeploymentWaitBaseline $plan $workspace.customerId $output
        $settings = [pscustomobject]@{
            bundleId = $plan.bundleId; workspaceId = $workspace.id; recipient = $recipient
            waitBaseline = $baseline; machines = $participants; selectionRevision = $plan.selectionRevision
        }
    }
    $address = New-Object System.Net.Mail.MailAddress($settings.recipient)
    if ($address.Address -cne $settings.recipient -or $settings.waitBaseline.p95Ns -le 0 -or
        [double]::IsNaN([double]$settings.waitBaseline.p95Ns) -or [double]::IsInfinity([double]$settings.waitBaseline.p95Ns) -or
        $settings.waitBaseline.thresholdNs -ne [math]::Ceiling(3 * [double]$settings.waitBaseline.p95Ns)) { throw 'Invalid saved alert recipient or calibrated threshold.' }
    $definitions = @(Get-DeploymentAlertDefinitions $plan $root $settings.recipient $settings.waitBaseline.thresholdNs)
    $oldDefinitions = @()
    if ($oldSettings) {
        $oldPlan = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        if ($oldSettings.selectionRevision) {
            $oldPlan | Add-Member -NotePropertyName selectionRevision -NotePropertyValue $oldSettings.selectionRevision -Force
            $oldPlan | Add-Member -NotePropertyName guests -NotePropertyValue @($oldSettings.machines | Where-Object { $_ -ne $plan.hostName }) -Force
        }
        else {
            $oldPlan.PSObject.Properties.Remove('selectionRevision')
            $oldPlan.PSObject.Properties.Remove('guests')
        }
        $oldDefinitions = @(Get-DeploymentAlertDefinitions $oldPlan $root $oldSettings.recipient $oldSettings.waitBaseline.thresholdNs)
    }
    $missing = @()
    foreach ($definition in $definitions) {
        $existing = @($inventory | Where-Object id -eq $definition.Id)
        if ($existing.Count -gt 1) { throw "Ambiguous alert resource inventory at $($definition.Id)." }
        if ($existing.Count) {
            Assert-PhaseTwoOwnedResource $existing[0] $plan
            $resource = Invoke-DeploymentAz $sub @('rest', '--method', 'get', '--url', "$($definition.Id)?api-version=$($definition.Api)", '-o', 'json') | ConvertFrom-Json
            if ($selectionChanged) {
                $oldDefinition = @($oldDefinitions | Where-Object Id -eq $definition.Id)
                if ($oldDefinition.Count -ne 1) { throw 'Saved participant selection has no matching prior alert definition.' }
                try { Assert-DeploymentAlertResource $resource $oldDefinition[0] $plan }
                catch {
                    Write-Host 'Prior definition differs; checking whether a previous approved reconciliation already applied the current definition.'
                    Assert-DeploymentAlertResource $resource $definition $plan
                }
                $missing += $definition
                Write-Host "Owned prior-selection alert will be reconciled after approval: $($definition.Id.Split('/')[-1])"
            }
            else {
                Assert-DeploymentAlertResource $resource $definition $plan
                Write-Host "Matching existing resource will be preserved: $($definition.Id.Split('/')[-1])"
            }
        }
        else { $missing += $definition }
    }
    Write-Host "Recipient: $($settings.recipient). Host CPU >80% over 10m; guest wait P95 >$($settings.waitBaseline.thresholdNs) ns over 5m; heartbeat absent >10m. Evaluation every 5m."
    Write-Host "Saved quiet-baseline P95: $($settings.waitBaseline.p95Ns) ns, measured $($settings.waitBaseline.measuredUtc). The wait threshold is three times that value."
    foreach ($definition in $missing) {
        $file = Join-Path $output "$($definition.Id.Split('/')[-1]).json"
        Write-DeploymentJson $file $definition.Body
        Write-Host "Review proposed payload: $file"
    }
    Write-Host 'Creates missing resources: one email Action Group and three enabled rules. A changed participant selection also updates definitions verified against the saved prior selection. Other differing definitions are never overwritten. Notifications send real email; alert evaluation incurs charges.'
    if ((Read-Host 'Type ALERTS to approve alert resources, evaluation costs and email notifications') -cne 'ALERTS') { throw 'Alert deployment not approved.' }
    if ($oldSettings) { $settings | Add-Member -NotePropertyName previousSettings -NotePropertyValue $oldSettings -Force }
    Write-DeploymentJson $settingsPath $settings
    foreach ($definition in $missing) {
        $name = $definition.Id.Split('/')[-1]
        $file = Join-Path $output "$name.json"
        Write-DeploymentJson $file $definition.Body
        Write-Host "Creating $name..."
        Invoke-DeploymentAz $sub @('rest', '--method', 'put', '--url', "$($definition.Id)?api-version=$($definition.Api)", '--body', "@$file", '-o', 'none') | Out-Null
        $resource = Invoke-DeploymentAz $sub @('rest', '--method', 'get', '--url', "$($definition.Id)?api-version=$($definition.Api)", '-o', 'json') | ConvertFrom-Json
        Assert-DeploymentAlertResource $resource $definition $plan
        Write-Host "Verified $name."
    }
    $settings.PSObject.Properties.Remove('previousSettings')
    Write-DeploymentJson $settingsPath $settings
    $state.status = 'Completed'
    $state.bundleId = $plan.bundleId
    $state.selectionRevision = $plan.selectionRevision
    $state.machines = $participants
    $state.resourceIds = @($definitions | ForEach-Object { $_.Id })
    $state.waitThresholdNs = $settings.waitBaseline.thresholdNs
    Write-Host 'Three alert rules and the single email Action Group are configured. Email delivery and real Fired/Resolved behavior are NOT verified.'
    Write-Host "Next: Azure Monitor > Alerts > Action groups > ag-$($plan.resourcePrefix)-lab > Test. Review the single recipient, send a Log Alert V2 sample, and verify your inbox separately."
}
catch {
    $state.status = 'Failed'
    $state.error = $_.Exception.Message
    throw
}
finally {
    $state.updatedUtc = [datetime]::UtcNow.ToString('o')
    Write-DeploymentJson $statePath $state
}
