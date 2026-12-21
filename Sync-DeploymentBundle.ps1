<#
.SYNOPSIS
Optional Entra-authenticated Blob transfer. Requires Azure CLI on operator AND host.
.DESCRIPTION
Sign in on each machine: az login --use-device-code --tenant <plan.tenantId>
No automatic login, managed identity, keys, SAS, firewall changes, or script execution.
Initialize prompts for typed cost/RBAC approval. Publish prints a pasteable command
with -Publication: a base64 NON-SECRET JSON descriptor of the exact plan, account,
checkpoint and manifest pin. Pass it through your trusted operator channel.
The host runs Sync from its one-time Git checkout/approved bootstrap, not a downloaded
script. No separately copied plan is needed; -PlanPath remains an alternative.
Download always creates a fresh bundle folder. Run its host script manually, then
Upload using that folder's plan.json. Receive validates before atomic promotion.
Download -PreviousBundlePath <prior-download-folder> carries only checkpoint 6's
matching receipt into checkpoint 7 (required), or matching checkpoint 8 partial
workload progress into another checkpoint 8 download. Other old results are ignored.
It never publishes results or overwrites the previous bundle.
Receive -AllowMissing returns status=NotAvailable ONLY for a confirmed absent blob.
It returns status=NotPublished if this request has no local publication pin yet.
Hashes establish consistency, NOT authenticity: trust comes from scoped Entra RBAC
and your trusted channel for the plan/pin. Do not execute unreviewed sources.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet('Initialize', 'Publish', 'Receive', 'Download', 'Upload')][string]$Mode,
    [ValidateSet(6, 7, 8, 10)][int]$Checkpoint = 6,
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'deployment.json'),
    [string]$PlanPath,
    [string]$Publication,
    [string]$StorageAccount,
    [string]$ManifestHash,
    [string]$DestinationRoot = (Join-Path $PSScriptRoot 'downloaded-bundles'),
    [string]$PreviousBundlePath,
    [string]$OperatorPrincipalId,
    [string]$HostPrincipalId,
    [switch]$AllowMissing
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'shared\Common.ps1')
. (Join-Path $PSScriptRoot 'shared\PhaseTwo.ps1')
. (Join-Path $PSScriptRoot 'shared\BundleTransfer.ps1')
if ($Publication) {
    if ($Mode -ne 'Download' -or $PlanPath) { throw '-Publication is only for Download and cannot be combined with -PlanPath.' }
    $descriptor = ConvertFrom-BundleTransferPublication $Publication
    foreach ($field in @(@('Checkpoint', 'checkpoint'), @('StorageAccount', 'accountName'), @('ManifestHash', 'manifestHash'))) {
        if ($PSBoundParameters.ContainsKey($field[0]) -and (Get-Variable -Name $field[0] -ValueOnly) -cne $descriptor.($field[1])) {
            throw "Explicit $($field[0]) differs from the publication descriptor."
        }
    }
    $plan = $descriptor.plan
    $Checkpoint = $descriptor.checkpoint
    $StorageAccount = $descriptor.accountName
    $ManifestHash = $descriptor.manifestHash
    $bundle = $null
}
else {
    if (-not $PlanPath) {
        if ($Mode -in 'Download', 'Upload') { throw 'Host modes require -PlanPath (Download also accepts -Publication; Upload uses downloaded bundle plan.json).' }
        $config = Read-DeploymentConfiguration $ConfigPath
        foreach ($key in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
            if (-not (Test-DeploymentInput $key $config[$key])) { throw "Invalid deployment setting: $key in $ConfigPath." }
        }
        $scope = Join-Path $PSScriptRoot ".local\$($config.subscriptionId)\$($config.resourceGroup)\$($config.resourcePrefix)"
        $PlanPath = Join-Path $scope 'phase-two\bundle\plan.json'
    }
    $PlanPath = [IO.Path]::GetFullPath($PlanPath)
    $plan = Get-Content -LiteralPath $PlanPath -Raw | ConvertFrom-Json
    $bundle = Split-Path -Parent $PlanPath
}
Assert-BundleTransferPlan $plan $Checkpoint
$scope = Join-Path $PSScriptRoot ".local\$($plan.subscriptionId)\$($plan.resourceGroup)\$($plan.resourcePrefix)"
$settingsPath = Join-Path $scope 'bundle-storage.json'
$work = Join-Path $scope 'bundle-transfer'
$pinPath = Join-Path $work "$Checkpoint-published.json"
Assert-BundleTransferLogin $plan
if ($Mode -eq 'Initialize') {
    Initialize-BundleTransferStorage $plan (Join-Path $PSScriptRoot 'infra\bundle-storage.bicep') $settingsPath $OperatorPrincipalId $HostPrincipalId
    return
}
if (-not $StorageAccount) {
    $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
    foreach ($key in 'subscriptionId', 'tenantId', 'resourceGroup', 'resourcePrefix', 'region') {
        if ($settings.$key -ne $plan.$key) { throw "Storage settings scope differs: $key." }
    }
    if ($settings.schemaVersion -ne 1) { throw 'Unsupported storage settings version.' }
    $StorageAccount = $settings.accountName
}
switch ($Mode) {
    Publish {
        $published = Publish-BundleTransfer $plan $Checkpoint $bundle $StorageAccount $work
        Write-DeploymentJson $pinPath $published
        Write-Host 'On the host checkout, after interactive Azure CLI sign-in, paste:'
        if ($Checkpoint -in 7, 8) { Write-Host 'Keep $bundle from the previous Download, or set it to that folder to retain matching receipts.' }
        Write-Host $published.downloadCommand
        $published
    }
    Download {
        Download-BundleTransfer $plan $Checkpoint $StorageAccount $ManifestHash $DestinationRoot $PreviousBundlePath
    }
    Upload {
        if (-not $ManifestHash) {
            $ManifestHash = (Get-Content -LiteralPath (Join-Path $bundle 'transfer.json') -Raw | ConvertFrom-Json).manifestHash
        }
        Send-BundleTransferReceipt $plan $Checkpoint $bundle $StorageAccount $ManifestHash $work
    }
    Receive {
        if (-not $ManifestHash) {
            $version = Get-BundleTransferVersion $plan $Checkpoint
            if ($AllowMissing -and -not (Test-Path -LiteralPath $pinPath)) {
                return [pscustomobject]@{ status = 'NotPublished'; checkpoint = $Checkpoint; version = $version }
            }
            $pin = Get-Content -LiteralPath $pinPath -Raw | ConvertFrom-Json
            if ($AllowMissing -and $pin.schemaVersion -eq 1 -and $pin.accountName -ceq $StorageAccount -and
                $pin.checkpoint -eq $Checkpoint -and $pin.version -cne $version) {
                return [pscustomobject]@{ status = 'NotPublished'; checkpoint = $Checkpoint; version = $version }
            }
            if ($pin.schemaVersion -ne 1 -or $pin.accountName -cne $StorageAccount -or $pin.version -cne $version -or $pin.checkpoint -ne $Checkpoint) {
                throw 'Published pin belongs to another request/account. Publish the current plan first.'
            }
            $ManifestHash = $pin.manifestHash
        }
        Receive-BundleTransferReceipt $plan $Checkpoint $bundle $StorageAccount $ManifestHash $work -AllowMissing:$AllowMissing
    }
}
