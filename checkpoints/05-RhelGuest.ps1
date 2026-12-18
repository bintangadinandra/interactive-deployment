[CmdletBinding()]
param([Parameter(Mandatory = $true)][System.Collections.IDictionary]$Configuration)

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
$base = Join-Path $root ".local\$sub\$rg\$prefix"
$statePath = Join-Path $base 'rhel-guest\state.json'
$state = [ordered]@{
    checkpoint = '05-RhelGuest'; status = 'InProgress'; configuration = $Configuration
    vmId = $vmId; guestName = 'RHEL94-GUEST'; updatedUtc = [datetime]::UtcNow.ToString('o')
}

function Invoke-RhelPhase {
    param([string]$Phase)

    $response = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @(
        'vm', 'run-command', 'invoke', '--resource-group', $rg, '--name', $vmName,
        '--command-id', 'RunPowerShellScript', '--scripts', "@$(Join-Path $root 'host\New-RhelGuest.ps1')",
        '--parameters', "ExpectedComputerName=$vmName", "Phase=$Phase", '-o', 'json'
    ) | ConvertFrom-Json
    $lines = @($response.value | ForEach-Object { $_.message -split '\r?\n' } | Where-Object { $_.StartsWith('ARCMONITOR_RHEL_RESULT=') })
    if ($lines.Count -ne 1) { throw "RHEL $Phase returned no unique structured result. Inspect Azure Run Command; no success assumed." }
    $result = $lines[0].Substring('ARCMONITOR_RHEL_RESULT='.Length) | ConvertFrom-Json
    if ($result.ok -ne $true -or $result.phase -ne $Phase) { throw "RHEL $Phase failed: $($result.error)" }
    if (@($response.value | Where-Object { $_.code -notlike '*/succeeded' }).Count -or
        $result.hostName -ne $vmName -or $result.guestName -ne 'RHEL94-GUEST' -or
        $result.cpu -ne 4 -or $result.memoryGB -ne 8 -or $result.diskGB -ne 127 -or $result.ipv4 -ne '192.168.100.14' -or
        $result.exists -isnot [bool] -or $result.installationVerified -ne $false -or
        ($Phase -eq 'Create' -and $result.exists -ne $true)) {
        throw 'RHEL result does not match the intended guest or Run Command failed.'
    }
    return $result
}

Write-DeploymentJson -Path $statePath -Value $state
try {
    $hyperVPath = Join-Path $base 'hyperv\state.json'
    if (-not (Test-Path -LiteralPath $hyperVPath)) { throw 'Checkpoint 03 state is missing. Complete Hyper-V configuration first.' }
    $hyperV = Get-Content -LiteralPath $hyperVPath -Raw | ConvertFrom-Json
    if ($hyperV.checkpoint -ne '03-ConfigureHyperV' -or $hyperV.status -ne 'Completed') { throw 'Checkpoint 03 must be Completed before preparing RHEL.' }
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
        throw 'Host must be running with a ready Azure VM agent. No host start or restart is performed.'
    }
    $commands = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @(
        'rest', '--method', 'get', '--url', "${vmId}/runCommands?api-version=2024-07-01", '--query', 'value[].{id:id}', '-o', 'json'
    ) | ConvertFrom-Json
    foreach ($command in @($commands | Where-Object { $_ })) {
        $job = Invoke-DeploymentAz -SubscriptionId $sub -Arguments @(
            'rest', '--method', 'get', '--url', $command.id, '--url-parameters', 'api-version=2024-07-01', '$expand=instanceView',
            '--query', 'properties.instanceView.executionState', '-o', 'tsv'
        )
        if ($job -notin 'Succeeded', 'Failed', 'TimedOut', 'Canceled') {
            throw 'A managed command is active or has unknown status. Finish the Windows builds before preparing RHEL.'
        }
    }
    Write-Host 'RHEL94-GUEST: Gen2, 4 vCPU, 8 GiB static RAM, 127-GiB dynamic VHDX, VmNAT, Microsoft UEFI Certificate Authority Secure Boot.'
    $result = Invoke-RhelPhase -Phase Inspect
    if (-not $result.exists) {
        Write-Host 'Uses your staged authorized F:\ISO\rhel-9.4-x86_64-dvd.iso. Creates and starts only the new RHEL VM. You will install Linux manually through VMConnect; no passwords are requested here.' -ForegroundColor Yellow
        if ((Read-Host 'Type CREATE to approve the new RHEL VM and boot its installer') -cne 'CREATE') {
            $state.status = 'Cancelled'; return
        }
        $result = Invoke-RhelPhase -Phase Create
    }
    $state.outputs = $result
    $state.status = 'AwaitingInstallation'
    Write-Host 'RHEL VM hardware verified. Linux installation is NOT verified; state is AwaitingInstallation.' -ForegroundColor Yellow
    Write-Host "Connect to $vmName through Bastion. Open Hyper-V Manager > RHEL94-GUEST > Connect (or vmconnect.exe localhost RHEL94-GUEST). Existing guests are never automatically started or restarted."
    Write-Host 'Install RHEL 9.4 Server onto the intended blank 127-GiB disk. Disable root login; create labadmin with wheel/admin membership. Set hostname RHEL94-GUEST, IP 192.168.100.14/24, gateway 192.168.100.1, DNS 8.8.8.8 and 1.1.1.1, timezone Asia/Bangkok, SELinux Enforcing.'
    Write-Host 'After installation, eject its DVD in Hyper-V settings and boot the installed OS. SSH from the host: ssh -l labadmin 192.168.100.14. Follow the RHEL guide for registration and nginx/observer setup. Rerunning this checkpoint only inspects an existing VM; it does not mark Linux Completed.'
    Write-Host 'Estate target: 20 assigned vCPUs / 44 GiB. Later load only the three Windows neighbours (12 busy vCPUs); keep RHEL as the light victim and SQL available. No CPU load is started now.'
    if ($Configuration.hostVmSize -eq 'Standard_D16s_v6') {
        Write-Host 'D16 has 16 host vCPUs; 12 busy guest vCPUs do not oversubscribe it. The original contention scene assumes the E8 host.' -ForegroundColor Yellow
    }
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
