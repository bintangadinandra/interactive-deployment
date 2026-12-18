[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Configuration,
    [ValidateSet('WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'SQL2019-GUEST')]
    [string]$GuestName = 'WIN2022-GUEST'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. "$root\shared\Common.ps1"
foreach ($name in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
    if (-not (Test-DeploymentInput -Name $name -Value $Configuration[$name])) { throw "Invalid checkpoint configuration: $name. Run Start-Deployment.ps1." }
}
$sub = $Configuration.subscriptionId
$rg = $Configuration.resourceGroup
$prefix = $Configuration.resourcePrefix
$vmName = "vm-$prefix"
$vmId = "/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.Compute/virtualMachines/$vmName"
$plan = & "$root\shared\Get-WindowsGuestPlan.ps1" -GuestName $GuestName
$GuestName = $plan.name
$commandName = "rc-$prefix-$($plan.suffix)"
$commandId = "$vmId/runCommands/$commandName"
$base = Join-Path $root ".local\$sub\$rg\$prefix"
$local = Join-Path $base 'windows-guest'
if ($GuestName -ne 'WIN2022-GUEST') { $local = Join-Path $local $GuestName }
$statePath = Join-Path $local 'state.json'
$previous = if (Test-Path -LiteralPath $statePath) { Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json }
$state = [ordered]@{
    checkpoint = '04-WindowsGuest'; status = 'InProgress'; configuration = $Configuration
    vmId = $vmId; commandId = $commandId; guestName = $GuestName; updatedUtc = [datetime]::UtcNow.ToString('o')
}

function Get-GuestBuildCommand {
    $job = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @(
        'rest', '--method', 'get', '--url', $commandId,
        '--url-parameters', 'api-version=2024-07-01', '$expand=instanceView',
        '--query', '{id:id,location:location,tags:tags,parameters:properties.parameters,provisioningState:properties.provisioningState,instanceView:properties.instanceView}',
        '-o', 'json'
    ) | ConvertFrom-Json
    if ($job.id -ne $commandId -or $job.location -ne $Configuration.region -or
        $job.tags.managedBy -ne 'interactive-deployment' -or $job.tags.labPrefix -ne $prefix -or
        $job.tags.Workload -cne 'ArcMonitor' -or $job.tags.Environment -cne 'Lab') {
        throw 'Managed Run Command identity, ownership, location or tags differ from this lab.'
    }
    return $job
}

function Wait-GuestBuild {
    $deadline = (Get-Date).AddMinutes(125)
    while ((Get-Date) -lt $deadline) {
        $job = Get-GuestBuildCommand
        $ids = @($job.parameters | Where-Object name -eq 'RunId')
        if ($ids.Count -ne 1 -or $ids[0].value -ne $state.runId) { throw 'Managed command execution ID changed. No result accepted; check for concurrent operators.' }
        $execution = $job.instanceView.executionState
        Write-Host "$GuestName build: $execution. Leave the host running; do not run another checkpoint against it."
        if ($execution -in 'Succeeded', 'Failed', 'TimedOut', 'Canceled') {
            $state.status = 'Failed'
            $lines = @($job.instanceView.output -split '\r?\n' | Where-Object { $_.StartsWith('ARCMONITOR_GUEST_RESULT=') })
            if ($execution -ne 'Succeeded' -or $job.instanceView.exitCode -ne 0) {
                $state.status = 'Failed'
                $detail = if ($lines.Count -eq 1) {
                    ($lines[0].Substring('ARCMONITOR_GUEST_RESULT='.Length) | ConvertFrom-Json).error
                }
                throw "Managed guest build ended as $execution (exit $($job.instanceView.exitCode)). $detail VM and disks are preserved; inspect the managed Run Command and retry without deleting data."
            }
            if ($lines.Count -ne 1) { throw 'Guest command succeeded without a unique verification result. Checkpoint is not Completed.' }
            $result = $lines[0].Substring('ARCMONITOR_GUEST_RESULT='.Length) | ConvertFrom-Json
            if ($result.ok -ne $true -or $result.runId -ne $state.runId -or $result.hostName -ne $vmName -or
                $result.guestName -ne $GuestName -or $result.ipv4 -ne $plan.ip -or $result.memoryGB -ne $plan.memoryGB -or $result.cpu -ne 4) {
                throw 'Guest verification result is incomplete or does not match this execution.'
            }
            $state.outputs = $result
            $state.status = 'Completed'
            Write-Host "Checkpoint 04 verified: $GuestName is running with its expected identity, network, update policy and cleaned answer files." -ForegroundColor Green
            return
        }
        if ($job.provisioningState -eq 'Failed') {
            $state.status = 'Failed'
            throw 'Managed Run Command provisioning failed. Inspect its instance view; no guest success is assumed.'
        }
        Start-Sleep -Seconds 15
    }
    throw 'Stopped waiting after 125 minutes. The remote job may still be running. Rerun checkpoint 4 to inspect/resume; do not submit a competing build.'
}

Write-DeploymentJson -Path $statePath -Value $state
try {
    $hyperVPath = Join-Path $base 'hyperv\state.json'
    if (-not (Test-Path -LiteralPath $hyperVPath)) { throw 'Checkpoint 03 state is missing. Complete Hyper-V configuration first.' }
    $hyperV = Get-Content -LiteralPath $hyperVPath -Raw | ConvertFrom-Json
    if ($hyperV.checkpoint -ne '03-ConfigureHyperV' -or $hyperV.status -ne 'Completed') { throw 'Checkpoint 03 must be Completed before building a guest.' }
    foreach ($name in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
        if ($hyperV.configuration.$name -ne $Configuration[$name]) { throw "Checkpoint 03 configuration mismatch: $name." }
    }
    if ($hyperV.outputs.vmId -ne $vmId -or $hyperV.outputs.switchName -ne 'VmNAT' -or $hyperV.outputs.natName -ne 'LocalNAT' -or
        $hyperV.outputs.guestSubnet -ne '192.168.100.0/24' -or $hyperV.outputs.vmPath -ne 'F:\VMs' -or $hyperV.outputs.isoPath -ne 'F:\ISO') {
        throw 'Checkpoint 03 outputs differ from the expected lab layout.'
    }
    $vm = Get-DeploymentVmResource -SubscriptionId $sub -ResourceId $vmId
    if ($vm.id -ne $vmId -or $vm.location -ne $Configuration.region -or $vm.properties.provisioningState -ne 'Succeeded' -or
        $vm.tags.managedBy -ne 'interactive-deployment' -or $vm.tags.labPrefix -ne $prefix -or
        $vm.tags.Workload -cne 'ArcMonitor' -or $vm.tags.Environment -cne 'Lab' -or
        $vm.properties.hardwareProfile.vmSize -ne $Configuration.hostVmSize -or $vm.properties.securityProfile.securityType -ne 'Standard' -or
        $vm.properties.osProfile.computerName -ne $vmName -or $vm.properties.osProfile.windowsConfiguration.provisionVMAgent -ne $true) {
        throw 'Live Azure host configuration or ownership differs from the intended lab.'
    }
    $view = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('vm', 'get-instance-view', '--resource-group', $rg, '--name', $vmName, '--query', 'instanceView', '-o', 'json') | ConvertFrom-Json
    if ('PowerState/running' -notin @($view.statuses | ForEach-Object { $_.code }) -or
        'ProvisioningState/succeeded' -notin @($view.vmAgent.statuses | ForEach-Object { $_.code })) {
        throw 'Host must be running with a ready Azure VM agent. It is not started or restarted automatically.'
    }
    $commands = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @(
        'rest', '--method', 'get', '--url', "${vmId}/runCommands?api-version=2024-07-01", '--query', 'value[].{id:id}', '-o', 'json'
    ) | ConvertFrom-Json
    $existing = @($commands | Where-Object id -eq $commandId)
    foreach ($other in @($commands | Where-Object { $_ -and $_.id -ne $commandId })) {
        $otherStatus = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @(
            'rest', '--method', 'get', '--url', $other.id, '--url-parameters', 'api-version=2024-07-01', '$expand=instanceView',
            '--query', '{executionState:properties.instanceView.executionState,provisioningState:properties.provisioningState}', '-o', 'json'
        ) | ConvertFrom-Json
        if ($otherStatus.executionState -notin 'Succeeded', 'Failed', 'TimedOut', 'Canceled') {
            throw 'Another managed command is active or has unknown status on this host. Wait for it to finish before building another guest.'
        }
    }
    if ($existing.Count) {
        $job = Get-GuestBuildCommand
        $runIds = @($job.parameters | Where-Object name -eq 'RunId')
        if ($runIds.Count -ne 1 -or -not $runIds[0].value) { throw 'Existing managed command has no unique execution ID; inspect it manually.' }
        $active = $job.instanceView.executionState -in 'Running', 'Pending', 'Unknown' -or
            ($job.provisioningState -in 'Creating', 'Updating', 'Succeeded' -and -not $job.instanceView.executionState)
        $unfinished = $previous -and $previous.status -in 'Running', 'InProgress' -and $previous.runId -eq $runIds[0].value
        if ($active -or ($unfinished -and $job.instanceView.executionState -eq 'Succeeded')) {
            $state.runId = $runIds[0].value
            $state.status = 'Running'
            Write-DeploymentJson -Path $statePath -Value $state
            Write-Host 'Resuming observation of the existing managed command. No new build or password submission.'
            Wait-GuestBuild
            return
        }
    }
    Write-Host "$GuestName : Windows Server $($plan.year) Standard Evaluation Desktop Experience, 4 vCPU, $($plan.memoryGB) GiB static RAM, 127-GiB dynamic VHDX, $($plan.ip)/24."
    Write-Host 'Estate target: 20 assigned vCPUs / 44 GiB across five guests (RHEL later). Contention scene: only the three Windows neighbours generate 12 busy vCPUs; SQL and RHEL are not load generators.'
    if ($Configuration.hostVmSize -eq 'Standard_D16s_v6') {
        Write-Host 'D16 has 16 host vCPUs: the original 12-busy-vCPU scene will not oversubscribe it. Use the planned E8 host for the original contention demo; no resize is performed here.' -ForegroundColor Yellow
    }
    Write-Host 'Approving authorizes the Microsoft evaluation-media download and unattended license acceptance for your authorized lab use. Check evaluation terms before proceeding.' -ForegroundColor Yellow
    Write-Host 'A matching existing guest is VERIFIED ONLY using its existing password. No rebuild, resize, start, reset or restart. No SQL engine, RHEL, Arc or host reboot.'
    Write-Host 'Passwords use protected managed-command parameters and a restricted temporary local file; never enable PowerShell transcripts or Azure CLI debug logging.' -ForegroundColor Yellow
    if ((Read-Host 'Type BUILD to approve this guest build or existing-guest verification') -cne 'BUILD') {
        $state.status = 'Cancelled'; return
    }
    $templatePath = Join-Path $local 'windows-guest.json'
    Build-DeploymentTemplate -SourcePath (Join-Path $root 'infra\windows-guest.bicep') -OutputPath $templatePath
    $password = Read-HostDeploymentPassword -PasswordLabel "$GuestName labadmin password (reuse the existing password if already built)"
    $privateDirectory = $null
    $pointer = [IntPtr]::Zero
    try {
        $privateDirectory = New-DeploymentPrivateDirectory
        $parametersPath = Join-Path $privateDirectory 'parameters.json'
        $state.runId = [guid]::NewGuid().ToString()
        $state.status = 'Running'
        Write-DeploymentJson -Path $statePath -Value $state
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($password)
        $parameters = @{
            '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
            contentVersion = '1.0.0.0'
            parameters = @{
                location = @{ value = $Configuration.region }; resourcePrefix = @{ value = $prefix }; runId = @{ value = $state.runId }
                guestName = @{ value = $GuestName }
                guestPassword = @{ value = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
            }
        }
        Write-DeploymentJson -Path $parametersPath -Value $parameters
        $null = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @(
            'deployment', 'group', 'create', '--resource-group', $rg, '--name', "guest-$prefix-$($plan.suffix)",
            '--template-file', $templatePath, '--parameters', "@$parametersPath", '--mode', 'Incremental', '-o', 'none'
        )
    }
    finally {
        if ($pointer -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
        $password.Dispose()
        $parameters = $null
        try {
            if ($privateDirectory -and (Test-Path -LiteralPath $privateDirectory)) { Remove-Item -LiteralPath $privateDirectory -Recurse -Force }
        }
        catch {
            $state.status = 'Failed'
            throw "Temporary credential cleanup failed. Securely remove $privateDirectory before retrying."
        }
    }
    Wait-GuestBuild
}
catch {
    if ($state.status -ne 'Running') { $state.status = 'Failed' }
    $state.error = $_.Exception.Message
    throw
}
finally {
    $state.updatedUtc = [datetime]::UtcNow.ToString('o')
    Write-DeploymentJson -Path $statePath -Value $state
}
