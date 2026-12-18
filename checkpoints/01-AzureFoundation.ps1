[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Configuration,
    [switch]$VerifyOnly,
    [object]$DeploymentOutputs,
    [string]$WorkingDirectory
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. "$root\shared\Common.ps1"
foreach ($name in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix') {
    if (-not (Test-DeploymentInput -Name $name -Value $Configuration[$name])) {
        throw "Invalid checkpoint configuration: $name. Run Start-Deployment.ps1."
    }
}
$sub = $Configuration.subscriptionId
$rg = $Configuration.resourceGroup
$region = $Configuration.region
$prefix = $Configuration.resourcePrefix
$resources = Get-FoundationResources -Prefix $prefix
$scope = "/subscriptions/$sub/resourceGroups/$rg"
$deploymentName = "foundation-$prefix"
$local = Join-Path $root ".local\$sub\$rg\$prefix"
if ($WorkingDirectory) { $local = $WorkingDirectory }
$statePath = Join-Path $local 'state.json'
$templatePath = Join-Path $local 'foundation.json'
$parametersPath = Join-Path $local 'parameters.json'
$state = [ordered]@{
    checkpoint = '01-AzureFoundation'
    status = 'InProgress'
    configuration = $Configuration
    deploymentName = $deploymentName
    updatedUtc = [datetime]::UtcNow.ToString('o')
}

if (-not $VerifyOnly) {
    foreach ($provider in 'Microsoft.Network', 'Microsoft.OperationalInsights') {
        $registration = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('provider', 'show', '--namespace', $provider, '--query', 'registrationState', '-o', 'tsv')
        if ($registration -ne 'Registered') {
            throw "Provider $provider is not Registered. Ask a subscription administrator to register it, then retry."
        }
    }
    New-Item -ItemType Directory -Path $local -Force | Out-Null
    Build-DeploymentTemplate -SourcePath (Join-Path $root 'infra\foundation.bicep') -OutputPath $templatePath
    Write-DeploymentJson -Path $parametersPath -Value @{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = @{ location = @{ value = $region }; resourcePrefix = @{ value = $prefix } }
    }

    $exists = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('group', 'exists', '--name', $rg, '-o', 'tsv')
    if ($exists -notin 'true', 'false') { throw 'Azure returned an unexpected resource-group existence result.' }
    if ($exists -eq 'true') {
        $group = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('group', 'show', '--name', $rg, '-o', 'json') | ConvertFrom-Json
        Write-Host "Existing resource group: $rg (metadata location: $($group.location)); resource region: $region"
        $inventory = @(Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('resource', 'list', '--resource-group', $rg, '-o', 'json') | ConvertFrom-Json)
        foreach ($resource in $resources.Values) {
            foreach ($existing in @($inventory | Where-Object { $_.name -eq $resource.name -and $_.type -eq $resource.type })) {
                if ($existing.tags.managedBy -ne 'interactive-deployment' -or $existing.tags.labPrefix -ne $prefix) {
                    throw "Name collision: $($resource.name) is not owned by this installer. Choose another prefix; no resources were changed."
                }
                if ($existing.location -ne $region) {
                    throw "Existing resource $($resource.name) is in $($existing.location), not $region. Restore the original region or choose another prefix."
                }
            }
        }
    }
    Write-Host "`nSubscription: $sub`nResource group: $rg`nResource region: $region`nResource prefix: $prefix"
    foreach ($resource in $resources.Values) { Write-Host ("  {0} ({1})" -f $resource.name, $resource.type) }
    Write-Host 'Billable services: Basic Bastion, NAT gateway, two Standard public IPs, and Log Analytics ingestion/retention.' -ForegroundColor Yellow
    Write-Host 'No VM, guest, Arc onboarding, email receiver, patch schedule, or secondary-region workspace is created.'

    if ($exists -eq 'false') {
        if ((Read-Host "Type CREATE to create resource group '$rg' in '$region' before the deployment preview") -cne 'CREATE') {
            Write-Host 'Cancelled. No Azure resources were changed.'
            return
        }
        $null = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('group', 'create', '--name', $rg, '--location', $region, '--tags', 'purpose=hv-hyperv-arc-demo', 'Workload=ArcMonitor', 'Environment=Lab', '-o', 'none')
    }
    $deploymentArguments = @('--resource-group', $rg, '--name', $deploymentName, '--template-file', $templatePath, '--parameters', "@$parametersPath", '--mode', 'Incremental')
    Write-Host "`nAzure what-if preview (no foundation changes yet):" -ForegroundColor Cyan
    $preview = Invoke-DeploymentAz -SubscriptionId $sub -Arguments (@('deployment', 'group', 'what-if') + $deploymentArguments + @('--no-pretty-print', '-o', 'json'))
    $previewResult = $preview | ConvertFrom-Json
    if ($previewResult.status -ne 'Succeeded') { throw 'Azure what-if did not succeed. No foundation deployment was submitted.' }
    Write-DeploymentJson -Path (Join-Path $local 'what-if.json') -Value $previewResult
    foreach ($change in $previewResult.changes) { Write-Host ("  {0}: {1}" -f $change.changeType, $change.resourceId) }
    Write-Host "Full change details: $(Join-Path $local 'what-if.json')"
    if (@($previewResult.changes | Where-Object changeType -eq 'Delete').Count) {
        throw 'The preview includes a deletion. Review the template and existing resources before continuing.'
    }
    if ((Read-Host 'Review the full what-if details. Type DEPLOY to approve these billable foundation resources') -cne 'DEPLOY') {
        Write-Host 'Cancelled. No foundation deployment submitted; a newly created resource group is retained.'
        return
    }
}

Write-DeploymentJson -Path $statePath -Value $state
try {
    if ($VerifyOnly) {
        if (-not $DeploymentOutputs) { throw 'Foundation verification requires deployment outputs.' }
        $outputs = $DeploymentOutputs
    }
    else {
        Write-Host 'Deploying Azure foundation. Bastion can take 10-20 minutes...' -ForegroundColor Cyan
        $outputs = Invoke-DeploymentAz -SubscriptionId $sub -Arguments (@('deployment', 'group', 'create') + $deploymentArguments + @('--query', 'properties.outputs', '-o', 'json')) | ConvertFrom-Json
    }
    $actual = @{}
    foreach ($key in $resources.Keys) {
        $resource = $resources[$key]
        $id = "$scope/providers/$($resource.type)/$($resource.name)"
        $readback = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('resource', 'show', '--ids', $id, '--api-version', $resource.apiVersion, '-o', 'json') | ConvertFrom-Json
        if ($readback.id -ne $id -or $readback.location -ne $region -or
            $readback.properties.provisioningState -ne 'Succeeded' -or
            $readback.tags.managedBy -ne 'interactive-deployment' -or $readback.tags.labPrefix -ne $prefix -or
            $readback.tags.Workload -cne 'ArcMonitor' -or $readback.tags.Environment -cne 'Lab') {
            throw "Resource verification failed: $($resource.name). Inspect its identity, location, tags and provisioning state."
        }
        $actual[$key] = $readback
    }
    $labSubnet = @($actual.vnet.properties.subnets | Where-Object name -eq "snet-$prefix")
    $bastionSubnet = @($actual.vnet.properties.subnets | Where-Object name -eq 'AzureBastionSubnet')
    if ($labSubnet.Count -ne 1 -or $labSubnet[0].properties.addressPrefix -ne '10.50.1.0/24' -or
        $labSubnet[0].properties.natGateway.id -ne $actual.nat.id -or
        $labSubnet[0].properties.defaultOutboundAccess -ne $false -or
        $bastionSubnet.Count -ne 1 -or $bastionSubnet[0].properties.addressPrefix -ne '10.50.250.0/26') {
        throw 'Subnet or explicit outbound-NAT verification failed.'
    }
    if ($actual.nat.sku.name -ne 'Standard' -or
        $actual.nat.properties.publicIpAddresses[0].id -ne $actual.natIp.id -or
        $actual.bastion.sku.name -ne 'Basic' -or
        $actual.bastion.properties.ipConfigurations[0].properties.subnet.id -ne $bastionSubnet[0].id -or
        $actual.bastion.properties.ipConfigurations[0].properties.publicIPAddress.id -ne $actual.bastionIp.id) {
        throw 'NAT gateway or Bastion configuration verification failed.'
    }
    foreach ($key in 'natIp', 'bastionIp') {
        if ($actual[$key].sku.name -ne 'Standard' -or $actual[$key].properties.publicIPAllocationMethod -ne 'Static' -or
            -not $actual[$key].properties.ipAddress) { throw "Public IP verification failed: $key" }
    }
    if (-not (Test-DeploymentInput -Name subscriptionId -Value $actual.workspace.properties.customerId) -or
        $actual.workspace.properties.retentionInDays -ne 30 -or $actual.workspace.properties.sku.name -ne 'PerGB2018' -or
        $outputs.workspaceId.value -ne $actual.workspace.properties.customerId -or
        $outputs.vnetId.value -ne $actual.vnet.id -or $outputs.labSubnetId.value -ne $labSubnet[0].id) {
        throw 'Workspace or deployment-output verification failed.'
    }
    $state.status = 'Completed'
    $state.outputs = $outputs
}
catch {
    $state.status = 'Failed'
    $state.error = $_.Exception.Message
    throw
}
finally {
    $state.updatedUtc = [datetime]::UtcNow.ToString('o')
    Write-DeploymentJson -Path $statePath -Value $state
}
Write-Host "Checkpoint 01 verified. Workspace ID: $($actual.workspace.properties.customerId)" -ForegroundColor Green
Write-Host "Checkpoint state: $statePath"
