[CmdletBinding()]
param(
    [string]$ConfigurationPath = (Join-Path $PSScriptRoot 'deployment.json'),
    [ValidateRange(1, 11)][int]$Checkpoint = 1,
    [switch]$RefreshHostStep,
    [switch]$SkipArcProbe,
    [switch]$SelectGuests,
    [switch]$UseBlobTransfer,
    [switch]$UseRunCommandTransfer,
    [ValidateSet('Full', 'CpuOnly')][string]$WorkloadMode,
    [ValidateSet('malaysiawest', 'southeastasia')][string]$SqlArcRegion,
    [ValidateSet('WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'SQL2019-GUEST')]
    [string]$GuestName
)

$ErrorActionPreference = 'Stop'
if ($SkipArcProbe -and $Checkpoint -ne 7) { throw '-SkipArcProbe is supported only for checkpoint 7.' }
if ($SelectGuests -and $Checkpoint -ne 6) { throw '-SelectGuests is supported only for checkpoint 6.' }
if ($WorkloadMode -and $Checkpoint -ne 8) { throw '-WorkloadMode is supported only for checkpoint 8.' }
if ($UseBlobTransfer -and $Checkpoint -notin 6, 7, 8, 10) { throw '-UseBlobTransfer applies only to host checkpoints 6, 7, 8 and 10.' }
if ($UseRunCommandTransfer -and $Checkpoint -notin 6, 7, 8, 10) { throw '-UseRunCommandTransfer applies only to host checkpoints 6, 7, 8 and 10.' }
if ($UseBlobTransfer -and $UseRunCommandTransfer) { throw 'Choose either -UseBlobTransfer or -UseRunCommandTransfer, not both.' }
if ($Checkpoint -eq 11 -and ($RefreshHostStep -or $SqlArcRegion)) { throw 'Checkpoint 11 does not refresh host steps or change SQL Arc regions.' }
. "$PSScriptRoot\shared\Common.ps1"

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI is required. Install it and run az login before retrying.'
}
$configuration = Read-DeploymentConfiguration -Path $ConfigurationPath
$checkpointNames = @{
    1 = '01-AzureFoundation'; 2 = '02-HyperVHost'; 3 = '03-ConfigureHyperV'; 4 = '04-WindowsGuest'; 5 = '05-RhelGuest'
    6 = '06-VerifyAndPrepareArc'; 7 = '07-OnboardArc'; 8 = '08-ConfigureWorkloads'; 9 = '09-EnableMonitoring'; 10 = '10-CpuDemonstration'
    11 = '11-Alerts'
}
Write-Host "Checkpoint $($checkpointNames[$Checkpoint])" -ForegroundColor Cyan
Write-Host 'Press Enter to keep a saved value. No Azure default subscription will be changed.'
$labels = [ordered]@{
    subscriptionId = 'Subscription ID (GUID)'
    resourceGroup = 'Resource group (1-90 letters, digits, underscores, hyphens, periods or parentheses; no trailing period)'
    region = 'Azure region code (for example southeastasia)'
    resourcePrefix = 'Resource prefix (1-8 lowercase letters/digits, starting with a letter)'
}
foreach ($name in $labels.Keys) {
    $configuration[$name] = Read-DeploymentSetting -Name $name -Label $labels[$name] -DefaultValue $configuration[$name]
}
if ($Checkpoint -eq 2) {
    Write-Host 'Host options: Standard_E8s_v6 or Standard_E8s_v7 (8 vCPU / 64 GiB), or Standard_D16s_v6 (16 vCPU / 64 GiB).'
    $configuration.hostVmSize = Read-DeploymentSetting -Name 'hostVmSize' -Label 'Host VM size (Standard_E8s_v6, Standard_E8s_v7 or Standard_D16s_v6)' -DefaultValue $configuration.hostVmSize
}

$account = Invoke-DeploymentAz -SubscriptionId $configuration.subscriptionId -Arguments @('account', 'show', '-o', 'json') | ConvertFrom-Json
if ($account.id -ne $configuration.subscriptionId -or $account.state -ne 'Enabled') {
    throw 'The selected subscription is not accessible and Enabled. Run az login for the correct tenant.'
}
$locationsUrl = "/subscriptions/$($configuration.subscriptionId)/locations?api-version=2022-12-01"
$locations = Invoke-DeploymentAz -SubscriptionId $configuration.subscriptionId -Arguments @('rest', '--method', 'get', '--url', $locationsUrl, '--query', 'value', '-o', 'json') | ConvertFrom-Json
if ($configuration.region -notin @($locations | ForEach-Object { $_.name })) {
    throw 'The selected region is not listed for this subscription. Use an Azure region code, not a display name.'
}
Write-DeploymentJson -Path $ConfigurationPath -Value $configuration
Write-Host ("Subscription: {0} ({1}); tenant: {2}" -f $account.name, $account.id, $account.tenantId)

if ($Checkpoint -eq 11) {
    & "$PSScriptRoot\checkpoints\11-Alerts.ps1" -Configuration $configuration
}
elseif ($Checkpoint -ge 6) {
    $phaseTwoArguments = @{ Configuration = $configuration; Checkpoint = $Checkpoint; RefreshHostStep = $RefreshHostStep; SkipArcProbe = $SkipArcProbe }
    if ($SqlArcRegion) { $phaseTwoArguments.SqlArcRegion = $SqlArcRegion }
    if ($SelectGuests) { $phaseTwoArguments.SelectGuests = $true }
    if ($UseBlobTransfer) { $phaseTwoArguments.UseBlobTransfer = $true }
    if ($UseRunCommandTransfer) { $phaseTwoArguments.UseRunCommandTransfer = $true }
    if ($WorkloadMode) { $phaseTwoArguments.WorkloadMode = $WorkloadMode }
    & "$PSScriptRoot\checkpoints\06-10-PhaseTwo.ps1" @phaseTwoArguments
}
elseif ($Checkpoint -eq 4) {
    if (-not $GuestName) {
        do {
            $answer = Read-Host 'Windows guest: WIN2025-GUEST-01, WIN2019-GUEST, SQL2019-GUEST, WIN2022-GUEST [WIN2022-GUEST]'
            $candidate = if ([string]::IsNullOrWhiteSpace($answer)) { 'WIN2022-GUEST' } else { $answer.Trim().ToUpperInvariant() }
            if ($candidate -notin 'WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'SQL2019-GUEST') {
                Write-Host 'Invalid guest. Enter one of the displayed names.' -ForegroundColor Yellow
            }
            else { $GuestName = $candidate }
        } while (-not $GuestName)
    }
    & "$PSScriptRoot\checkpoints\04-WindowsGuest.ps1" -Configuration $configuration -GuestName $GuestName
}
else {
    & "$PSScriptRoot\checkpoints\$($checkpointNames[$Checkpoint]).ps1" -Configuration $configuration
}
