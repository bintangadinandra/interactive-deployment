[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Configuration,
    [string]$WorkingDirectory,
    [switch]$WaitForRestart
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
$scope = "/subscriptions/$sub/resourceGroups/$rg"
$base = Join-Path $root ".local\$sub\$rg\$prefix"
if ($WorkingDirectory) { $base = $WorkingDirectory }
$statePath = Join-Path $base 'hyperv\state.json'
$vmId = "$scope/providers/Microsoft.Compute/virtualMachines/$vmName"
$dataId = "$scope/providers/Microsoft.Compute/disks/disk-$prefix-data"
$state = [ordered]@{
    checkpoint = '03-ConfigureHyperV'; status = 'InProgress'; configuration = $Configuration
    vmId = $vmId; updatedUtc = [datetime]::UtcNow.ToString('o')
}

function Invoke-HyperVHostPhase {
    param([string]$Phase)

    $response = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @(
        'vm', 'run-command', 'invoke', '--resource-group', $rg, '--name', $vmName,
        '--command-id', 'RunPowerShellScript', '--scripts', "@$(Join-Path $root 'host\Configure-HyperV.ps1')",
        '--parameters', "ExpectedComputerName=$vmName", "Phase=$Phase", '-o', 'json'
    ) | ConvertFrom-Json
    $lines = @($response.value | ForEach-Object { $_.message -split '\r?\n' } |
        Where-Object { $_.StartsWith('ARCMONITOR_HOST_RESULT=') })
    if ($lines.Count -ne 1) { throw "Run Command $Phase returned no unique structured result. Inspect Azure Run Command output; do not assume success." }
    $result = $lines[0].Substring('ARCMONITOR_HOST_RESULT='.Length) | ConvertFrom-Json
    if ($result.ok -ne $true -or $result.phase -ne $Phase) { throw "Host phase $Phase failed: $($result.error)" }
    if (@($response.value | Where-Object { $_.code -notlike '*/succeeded' }).Count) {
        throw "Run Command $Phase did not report success. Inspect Azure Run Command output."
    }
    $hostStatus = $result.hostStatus
    if ($hostStatus.computerName -ne $vmName -or -not $hostStatus.bootUtc -or
        $hostStatus.configured -isnot [bool] -or $hostStatus.restartNeeded -isnot [bool] -or
        $hostStatus.initialBuildRebootPending -isnot [bool] -or
        $hostStatus.hyperVInstalled -isnot [bool] -or $hostStatus.hyperVReady -isnot [bool] -or $hostStatus.diskReady -isnot [bool]) {
        throw "Run Command $Phase returned an invalid host status."
    }
    $state.hostStatus = $hostStatus
    Write-DeploymentJson -Path $statePath -Value $state
    return $hostStatus
}

Write-DeploymentJson -Path $statePath -Value $state
try {
    $hostPath = Join-Path $base 'host\state.json'
    if (-not (Test-Path -LiteralPath $hostPath)) { throw 'Checkpoint 02 state is missing. Complete host provisioning first.' }
    $hostState = Get-Content -LiteralPath $hostPath -Raw | ConvertFrom-Json
    if ($hostState.checkpoint -ne '02-HyperVHost' -or $hostState.status -ne 'Completed') { throw 'Checkpoint 02 must be Completed before configuring Hyper-V.' }
    foreach ($name in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
        if ($hostState.configuration.$name -ne $Configuration[$name]) { throw "Checkpoint 02 configuration mismatch: $name." }
    }
    if ($hostState.outputs.vmId -ne $vmId -or $hostState.outputs.dataDiskId -ne $dataId) { throw 'Checkpoint 02 resource IDs do not match this lab.' }
    $vm = Get-DeploymentVmResource -SubscriptionId $sub -ResourceId $vmId
    $disk = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('resource', 'show', '--ids', $dataId, '--api-version', '2024-03-02', '-o', 'json') | ConvertFrom-Json
    foreach ($item in $vm, $disk) {
        if ($item.location -ne $Configuration.region -or $item.properties.provisioningState -ne 'Succeeded' -or
            $item.tags.managedBy -ne 'interactive-deployment' -or $item.tags.labPrefix -ne $prefix -or
            $item.tags.Workload -cne 'ArcMonitor' -or $item.tags.Environment -cne 'Lab') {
            throw 'Host or data-disk location, ownership, tags or provisioning state differs from checkpoint 02. Revalidate it first.'
        }
    }
    $dataDisks = @($vm.properties.storageProfile.dataDisks)
    if ($vm.id -ne $vmId -or $disk.id -ne $dataId -or $disk.managedBy -ne $vmId -or $disk.properties.diskSizeGB -ne 512 -or
        $dataDisks.Count -ne 1 -or $dataDisks[0].lun -ne 0 -or $dataDisks[0].managedDisk.id -ne $dataId -or
        $vm.properties.hardwareProfile.vmSize -ne $Configuration.hostVmSize -or
        $vm.properties.securityProfile.securityType -ne 'Standard' -or $vm.properties.osProfile.computerName -ne $vmName -or
        $vm.properties.osProfile.windowsConfiguration.provisionVMAgent -ne $true) {
        throw 'Live VM or attached data-disk configuration differs from the intended host. No guest commands submitted.'
    }
    $view = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('vm', 'get-instance-view', '--resource-group', $rg, '--name', $vmName, '--query', 'instanceView', '-o', 'json') | ConvertFrom-Json
    if ('PowerState/running' -notin @($view.statuses | ForEach-Object { $_.code }) -or
        'ProvisioningState/succeeded' -notin @($view.vmAgent.statuses | ForEach-Object { $_.code })) {
        throw 'Host must be running with a ready Azure VM agent. Wait for readiness and rerun; this checkpoint never starts a stopped VM.'
    }
    Write-Host "Host: $vmName. Azure Run Command executes as SYSTEM; keep the VM agent enabled."
    $status = Invoke-HyperVHostPhase -Phase Inspect
    if (-not $status.diskReady -or -not $status.hyperVInstalled) {
        if (-not $status.restartNeeded) {
            Write-Host 'Initial build only: format ONLY the blank 512-GiB data disk as F: / NTFS / HyperV, create F:\VMs, F:\ISO, F:\Build and install Hyper-V with management tools.' -ForegroundColor Yellow
            if ((Read-Host 'Type PREPARE to approve host preparation (existing formatted disks are never reformatted)') -cne 'PREPARE') {
                $state.status = 'Cancelled'; return
            }
            $status = Invoke-HyperVHostPhase -Phase Prepare
        }
    }
    if ($status.restartNeeded) {
        if (-not $status.initialBuildRebootPending -or $status.hyperVReady -or $status.guestCount -gt 0) {
            throw 'Reboot safety check failed. Only this checkpoint''s initial Hyper-V installation reboot is supported; resolve other pending reboots through planned maintenance.'
        }
        $state.status = 'RebootRequired'
        Write-DeploymentJson -Path $statePath -Value $state
        Write-Host 'A host reboot is required. Bastion will disconnect. No automatic reboot occurs without approval.' -ForegroundColor Yellow
        if ((Read-Host 'Type RESTART to approve this initial-build host reboot, or Enter to pause') -cne 'RESTART') { return }
        $latest = Invoke-HyperVHostPhase -Phase Inspect
        if (-not $latest.initialBuildRebootPending -or $latest.bootUtc -ne $status.bootUtc -or $latest.guestCount -gt 0) {
            throw 'Host changed while awaiting reboot approval. No restart submitted; rerun checkpoint 3.'
        }
        $null = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('vm', 'restart', '--resource-group', $rg, '--name', $vmName, '-o', 'none')
        if (-not $WaitForRestart) {
            Write-Host 'Restart requested. Wait for the VM and agent to become ready, then rerun checkpoint 3 to resume. Completion is not yet verified.'
            return
        }
        Write-Host 'Restart requested. Waiting for the host and Azure VM agent, then continuing in this client session...' -ForegroundColor Cyan
        $ready = $false
        for ($attempt = 0; $attempt -lt 60; $attempt++) {
            $view = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @('vm', 'get-instance-view', '--resource-group', $rg, '--name', $vmName, '--query', 'instanceView', '-o', 'json') | ConvertFrom-Json
            if ('PowerState/running' -in @($view.statuses | ForEach-Object { $_.code }) -and
                'ProvisioningState/succeeded' -in @($view.vmAgent.statuses | ForEach-Object { $_.code })) {
                $status = Invoke-HyperVHostPhase -Phase Inspect
                if ($status.bootUtc -ne $latest.bootUtc -and $status.hyperVReady -and -not $status.restartNeeded) {
                    $ready = $true
                    break
                }
            }
            if ($attempt -lt 59) { Start-Sleep -Seconds 15 }
        }
        if (-not $ready) { throw 'Host readiness did not complete within 60 checks after restart. Inspect the VM/agent and rerun the same command; no further restart is requested automatically.' }
        $state.status = 'InProgress'
    }
    if (-not $status.hyperVReady) { throw 'Hyper-V is not ready despite no reported pending reboot. Inspect the role and VMMS service manually.' }
    if (-not $status.configured) {
        Write-Host 'Configure internal switch VmNAT, host-only address 192.168.100.1/24 (no gateway), LocalNAT 192.168.100.0/24, F:\VMs paths and Enhanced Session Mode. The Azure NIC is not changed.'
        if ((Read-Host 'Type CONFIGURE to approve the initial-build guest network and Hyper-V settings') -cne 'CONFIGURE') {
            $state.status = 'Cancelled'; return
        }
        $status = Invoke-HyperVHostPhase -Phase Configure
    }
    $status = Invoke-HyperVHostPhase -Phase Verify
    if (-not $status.configured -or -not $status.hyperVReady -or -not $status.diskReady -or $status.restartNeeded) {
        throw 'Final Hyper-V verification failed. Checkpoint is not Completed.'
    }
    $state.outputs = @{ vmId = $vmId; switchName = 'VmNAT'; natName = 'LocalNAT'; guestSubnet = '192.168.100.0/24'; guestGateway = '192.168.100.1'; vmPath = 'F:\VMs'; isoPath = 'F:\ISO' }
    $state.status = 'Completed'
    Write-Host 'Checkpoint 03 verified: Hyper-V, lab disk and internal guest network are ready. No guests, media or Arc agents were installed.' -ForegroundColor Green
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
