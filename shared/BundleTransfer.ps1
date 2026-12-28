$ErrorActionPreference = 'Stop'

function Get-BundleTransferFiles {
    # Exact source allowlist; never recurse into results, credentials, or operator state.
    return @(
        'plan.json', 'shared/Common.ps1', 'shared/PhaseTwo.ps1',
        'host/Invoke-PhaseTwoHost.ps1', 'host/PhaseTwoWindows.ps1', 'host/PhaseTwoLinux.sh', 'host/PhaseTwoSql.ps1',
        'host/Get-PhaseTwoGuestInventory.ps1',
        'host/assets/guest-sql.ps1', 'host/assets/Install-LabSql2019.ps1',
        'host/assets/Install-LabSqlMemoryCollector.ps1', 'host/assets/memory-collector.ps1',
        'host/assets/Start-LabCpuScene.ps1', 'host/assets/install-rhel-observers.sh',
        'host/assets/Measure-LabSqlLatency.ps1',
        'host/assets/hv-storage-collector.py', 'host/assets/hv-storage-collector.service'
    )
}

function Assert-BundleTransferPlan {
    param($Plan, [int]$Checkpoint)
    foreach ($key in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
        if (-not (Test-DeploymentInput $key $Plan.$key)) { throw "Invalid transfer plan setting: $key." }
    }
    if (-not (Test-DeploymentInput subscriptionId $Plan.tenantId) -or
        $Plan.bundleId -cnotmatch '^[a-f0-9]{32}$' -or
        $Plan.hostName -cne "vm-$($Plan.resourcePrefix)" -or $Checkpoint -notin 6, 7, 8, 10 -or
        $Plan.requests."$Checkpoint" -cnotmatch '^[a-f0-9]{32}$') { throw 'Invalid transfer plan identity or checkpoint request.' }
    if ($Plan.selectionRevision -and $Plan.selectionRevision -cnotmatch '^[a-f0-9]{32}$') {
        throw 'Invalid participant selection revision.'
    }
    if ($Plan.sqlArcRegion -notin 'malaysiawest', 'southeastasia') { throw 'Invalid SQL Arc region in transfer plan.' }
    if ($Plan.PSObject.Properties['arcRunCommandVerification'] -and
        ($Plan.arcRunCommandVerification -isnot [string] -or $Plan.arcRunCommandVerification -cnotin 'NotVerified', 'Skipped', 'Verified')) {
        throw 'Invalid arcRunCommandVerification in transfer plan.'
    }
    foreach ($field in 'arcVerifiedUtc', 'monitoringVerifiedUtc') {
        if ($null -ne $Plan.$field) {
            if ($Plan.$field -is [datetime] -or $Plan.$field -is [datetimeoffset]) { continue }
            $timestamp = [datetime]::MinValue
            if ($Plan.$field -isnot [string] -or -not [datetime]::TryParse($Plan.$field, [ref]$timestamp)) {
                throw "Invalid non-secret plan timestamp: $field."
            }
        }
    }
    Get-PhaseTwoMachines $Plan | Out-Null
    Get-PhaseTwoWorkloadMode $Plan | Out-Null
    $allowed = @('bundleId', 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize',
        'tenantId', 'hostName', 'sqlArcRegion', 'requests', 'arcVerifiedUtc', 'monitoringVerifiedUtc',
        'selectionRevision', 'guests', 'arcRunCommandVerification', 'workloadMode')
    foreach ($property in $Plan.PSObject.Properties) {
        if ($property.Name -cnotin $allowed) { throw "Plan has non-allowlisted field '$($property.Name)'; no upload performed." }
    }
    foreach ($request in $Plan.requests.PSObject.Properties) {
        if ($request.Name -notin '6', '7', '8', '10' -or $request.Value -cnotmatch '^[a-f0-9]{32}$') {
            throw 'Invalid transfer plan request map.'
        }
    }
}

function Get-BundleTransferVersion {
    param($Plan, [int]$Checkpoint)
    Assert-BundleTransferPlan $Plan $Checkpoint
    $revision = if ($Plan.selectionRevision) { $Plan.selectionRevision } else { 'legacy' }
    return "$($Plan.bundleId)/$($Plan.requests."$Checkpoint")/$Checkpoint/$revision"
}

function ConvertFrom-BundleTransferPublication {
    param([string]$Publication)
    if ($Publication.Length -gt 131072 -or $Publication -cnotmatch '^[A-Za-z0-9+/]+={0,2}$') {
        throw 'Publication must be a bounded base64 non-secret descriptor from Publish.'
    }
    try {
        $encoding = New-Object Text.UTF8Encoding($false, $true)
        $descriptor = $encoding.GetString([Convert]::FromBase64String($Publication)) | ConvertFrom-Json
    }
    catch { throw 'Publication is not valid base64 UTF-8 JSON.' }
    if ($descriptor -isnot [pscustomobject] -or $descriptor.schemaVersion -ne 1 -or
        $descriptor.accountName -isnot [string] -or $descriptor.accountName -cnotmatch '^[a-z0-9]{3,24}$' -or
        $descriptor.manifestHash -isnot [string] -or $descriptor.manifestHash -cnotmatch '^[a-f0-9]{64}$' -or
        ($descriptor.checkpoint -isnot [int] -and $descriptor.checkpoint -isnot [long]) -or $descriptor.plan -isnot [pscustomobject]) {
        throw 'Invalid publication descriptor schema, account, manifest pin or checkpoint.'
    }
    foreach ($property in $descriptor.PSObject.Properties) {
        if ($property.Name -cnotin 'schemaVersion', 'accountName', 'manifestHash', 'checkpoint', 'version', 'plan') {
            throw 'Publication descriptor contains a non-allowlisted field.'
        }
    }
    Assert-BundleTransferPlan $descriptor.plan $descriptor.checkpoint
    if ($descriptor.version -cne (Get-BundleTransferVersion $descriptor.plan $descriptor.checkpoint)) {
        throw 'Publication version differs from its plan snapshot.'
    }
    return $descriptor
}

function New-BundleTransferPublication {
    param($Plan, [int]$Checkpoint, [string]$AccountName, [string]$ManifestHash)
    $descriptor = [ordered]@{
        schemaVersion = 1; accountName = $AccountName; manifestHash = $ManifestHash
        checkpoint = $Checkpoint; version = Get-BundleTransferVersion $Plan $Checkpoint; plan = $Plan
    }
    $json = $descriptor | ConvertTo-Json -Depth 30 -Compress
    $publication = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    ConvertFrom-BundleTransferPublication $publication | Out-Null
    return $publication
}

function Get-BundleTransferDownloadCommand {
    param([string]$Publication)
    $descriptor = ConvertFrom-BundleTransferPublication $Publication
    $command = '$bundle = .\Sync-DeploymentBundle.ps1 -Mode Download -Publication ' + "'$Publication'"
    if ($descriptor.checkpoint -in 7, 8) { $command += ' -PreviousBundlePath $bundle' }
    return $command
}

function Get-BundleTransferPath {
    param([string]$Root, [string]$RelativePath)
    if ($RelativePath -cnotin @(Get-BundleTransferFiles)) { throw "Non-allowlisted bundle path: $RelativePath" }
    $path = $Root
    foreach ($part in $RelativePath.Split('/')) {
        $path = Join-Path $path $part
        if (Test-Path -LiteralPath $path) {
            if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Bundle path contains a symbolic link or reparse point: $RelativePath"
            }
        }
    }
    return $path
}

function New-BundleTransferDirectory {
    param([string]$Root)
    if (-not (Test-Path -LiteralPath $Root)) { New-Item -ItemType Directory -Path $Root -Force | Out-Null }
    $directory = Join-Path $Root ('transfer-' + [guid]::NewGuid().ToString('N').Substring(0, 16))
    New-Item -ItemType Directory -Path $directory -ErrorAction Stop | Out-Null
    return $directory
}

function Get-BundleTransferHash {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-BundleTransferLogin {
    param($Plan)
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        throw "Azure CLI is required on BOTH operator and host. Install it, then run: az login --use-device-code --tenant $($Plan.tenantId)"
    }
    try { $account = Invoke-DeploymentAz $Plan.subscriptionId @('account', 'show', '-o', 'json') | ConvertFrom-Json }
    catch { throw "Azure CLI authentication unavailable. Run: az login --use-device-code --tenant $($Plan.tenantId) ; then retry. $($_.Exception.Message)" }
    if ($account.id -ne $Plan.subscriptionId -or $account.tenantId -ne $Plan.tenantId -or $account.state -ne 'Enabled') {
        throw 'Azure subscription/tenant differs from the plan, or the subscription is disabled. Sign in interactively to the correct tenant.'
    }
}

function Invoke-BundleTransferBlob {
    param($Plan, [string]$AccountName, [string]$Container, [string[]]$Arguments)
    if ($AccountName -cnotmatch '^[a-z0-9]{3,24}$' -or $Container -notin 'bundles', 'receipts') {
        throw 'Invalid storage account or container.'
    }
    return Invoke-DeploymentAz $Plan.subscriptionId (@('storage', 'blob') + $Arguments +
        @('--account-name', $AccountName, '--container-name', $Container, '--auth-mode', 'login', '-o', 'json'))
}

function Receive-BundleTransferBlob {
    param($Plan, [string]$AccountName, [string]$Container, [string]$Name, [string]$Path)
    if (-not (Test-BundleTransferBlob $Plan $AccountName $Container $Name)) {
        throw "Blob is not available yet: $Container/$Name. No local receipt changed."
    }
    Invoke-BundleTransferBlob $Plan $AccountName $Container @('download', '--name', $Name, '--file', $Path, '--overwrite', 'false') | Out-Null
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'Azure CLI did not create the downloaded file.' }
}

function Test-BundleTransferBlob {
    param($Plan, [string]$AccountName, [string]$Container, [string]$Name)
    $exists = Invoke-BundleTransferBlob $Plan $AccountName $Container @('exists', '--name', $Name) | ConvertFrom-Json
    if ($exists.exists -isnot [bool]) { throw 'Malformed blob existence response.' }
    return $exists.exists
}

function Assert-BundleTransferManifest {
    param($Manifest, $Plan, [int]$Checkpoint)
    $version = Get-BundleTransferVersion $Plan $Checkpoint
    if ($Manifest.schemaVersion -ne 1 -or $Manifest.version -cne $version -or
        $Manifest.subscriptionId -ne $Plan.subscriptionId -or $Manifest.tenantId -ne $Plan.tenantId -or
        $Manifest.checkpoint -ne $Checkpoint -or $Manifest.bundleId -cne $Plan.bundleId -or
        $Manifest.requestId -cne $Plan.requests."$Checkpoint" -or $Manifest.hostName -cne $Plan.hostName -or
        [string]$Manifest.selectionRevision -cne [string]$Plan.selectionRevision) { throw 'Manifest binding differs from the requested plan.' }
    $seen = @{}
    if (@($Manifest.files).Count -lt 4 -or @($Manifest.files).Count -gt @(Get-BundleTransferFiles).Count) { throw 'Invalid manifest file count.' }
    foreach ($file in $Manifest.files) {
        if ($file.path -isnot [string] -or $file.path -cnotin @(Get-BundleTransferFiles) -or $seen.ContainsKey($file.path) -or
            $file.sha256 -cnotmatch '^[a-f0-9]{64}$' -or
            ($file.length -isnot [long] -and $file.length -isnot [int]) -or $file.length -lt 1 -or $file.length -gt 10MB) {
            throw 'Invalid, duplicate, or non-allowlisted manifest entry.'
        }
        $seen[$file.path] = $true
    }
    foreach ($required in @(Get-BundleTransferFiles | Where-Object { $_ -cne 'host/Get-PhaseTwoGuestInventory.ps1' })) {
        if (-not $seen.ContainsKey($required)) { throw "Manifest is missing $required." }
    }
}

function Assert-BundleTransferReceipt {
    param($Receipt, $Plan, [int]$Checkpoint, [switch]$AllowFailure)
    Assert-BundleTransferPlan $Plan $Checkpoint
    if ($Receipt.bundleId -cne $Plan.bundleId -or $Receipt.requestId -cne $Plan.requests."$Checkpoint" -or
        $Receipt.checkpoint -ne $Checkpoint -or $Receipt.hostName -cne $Plan.hostName -or
        [string]$Receipt.selectionRevision -cne [string]$Plan.selectionRevision) { throw 'Receipt identity differs from the plan request/selection.' }
    $expected = @(Get-PhaseTwoMachines $Plan | Sort-Object)
    if (@($Receipt.machines).Count -ne $expected.Count -or
        @(Compare-Object $expected @($Receipt.machines | Sort-Object)).Count) { throw 'Receipt participant set differs from the plan.' }
    if ($AllowFailure -and $Receipt.status -cin 'Failed', 'AwaitingWorkloads') { return }
    Assert-PhaseTwoReceipt $Receipt $Plan $Checkpoint
    if ($Checkpoint -eq 8) {
        $workloads = if (Get-Command Get-PhaseTwoWorkloads -ErrorAction SilentlyContinue) { @(Get-PhaseTwoWorkloads $Plan) } else { @('SQL', 'RHEL') }
        foreach ($workload in $workloads) {
            if (-not $Receipt.parts.$workload) { throw "Receipt lacks $workload workload verification." }
        }
    }
}

function Publish-BundleTransfer {
    param($Plan, [int]$Checkpoint, [string]$BundleRoot, [string]$AccountName, [string]$WorkRoot)
    $version = Get-BundleTransferVersion $Plan $Checkpoint
    $stage = New-BundleTransferDirectory $WorkRoot
    try {
        $files = @()
        foreach ($relative in Get-BundleTransferFiles) {
            $source = Get-BundleTransferPath $BundleRoot $relative
            if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { continue }
            $target = Get-BundleTransferPath $stage $relative
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            Copy-Item -LiteralPath $source -Destination $target
            $files += [ordered]@{ path = $relative; sha256 = Get-BundleTransferHash $target; length = (Get-Item -LiteralPath $target).Length }
        }
        $snapshotPlan = Get-Content -LiteralPath (Join-Path $stage 'plan.json') -Raw | ConvertFrom-Json
        Assert-BundleTransferPlan $snapshotPlan $Checkpoint
        # A caller cannot bind another bundle's files to an unrelated plan.
        if (($snapshotPlan | ConvertTo-Json -Depth 30 -Compress) -cne ($Plan | ConvertTo-Json -Depth 30 -Compress)) {
            throw 'Bundle plan changed during publishing. Retry with the current plan.'
        }
        $manifest = [ordered]@{
            schemaVersion = 1; version = $version; checkpoint = $Checkpoint
            subscriptionId = $Plan.subscriptionId; tenantId = $Plan.tenantId; bundleId = $Plan.bundleId
            requestId = $Plan.requests."$Checkpoint"; hostName = $Plan.hostName
            selectionRevision = $Plan.selectionRevision; files = $files
        }
        $manifestPath = Join-Path $stage 'manifest.json'
        Write-DeploymentJson $manifestPath $manifest
        Assert-BundleTransferManifest (Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json) $Plan $Checkpoint
        $hash = Get-BundleTransferHash $manifestPath
        $prefix = "$version/$hash"
        foreach ($relative in @($files | ForEach-Object { $_.path }) + @('manifest.json')) {
            $path = if ($relative -eq 'manifest.json') { $manifestPath } else { Get-BundleTransferPath $stage $relative }
            $name = "$prefix/$relative"
            $exists = Invoke-BundleTransferBlob $Plan $AccountName bundles @('exists', '--name', $name) | ConvertFrom-Json
            if ($exists.exists -isnot [bool]) { throw 'Malformed blob existence response.' }
            if ($exists.exists) {
                $check = Join-Path $stage ('existing-' + [guid]::NewGuid().ToString('N'))
                Receive-BundleTransferBlob $Plan $AccountName bundles $name $check
                if ((Get-BundleTransferHash $check) -cne (Get-BundleTransferHash $path)) { throw 'Immutable published blob differs. No overwrite permitted.' }
                Remove-Item -LiteralPath $check
            }
            else {
                Invoke-BundleTransferBlob $Plan $AccountName bundles @('upload', '--name', $name, '--file', $path, '--overwrite', 'false') | Out-Null
            }
        }
        $publication = New-BundleTransferPublication $snapshotPlan $Checkpoint $AccountName $hash
        return [pscustomobject]@{
            schemaVersion = 1; accountName = $AccountName; version = $version; manifestHash = $hash; checkpoint = $Checkpoint
            publication = $publication; downloadCommand = Get-BundleTransferDownloadCommand $publication
        }
    }
    finally { Remove-Item -LiteralPath $stage -Recurse -Force }
}

function Copy-BundleTransferPriorReceipts {
    param($Plan, [int]$Checkpoint, [string]$PreviousBundlePath, [string]$Destination)
    if ($Checkpoint -notin 7, 8) { return }
    if (-not $PreviousBundlePath) {
        if ($Checkpoint -eq 7) { throw 'Checkpoint 7 requires -PreviousBundlePath with its matching completed checkpoint 6 receipt.' }
        return
    }
    $previous = Get-Content -LiteralPath (Join-Path $PreviousBundlePath 'plan.json') -Raw | ConvertFrom-Json
    foreach ($field in 'subscriptionId', 'tenantId', 'resourceGroup', 'resourcePrefix', 'hostName', 'bundleId', 'selectionRevision') {
        if ([string]$previous.$field -cne [string]$Plan.$field) { throw "Previous host bundle differs from this plan: $field." }
    }
    $copied = @()
    $needed = if ($Checkpoint -eq 7) { @(6) } else { @(8) }
    foreach ($number in $needed) {
        $source = Join-Path (Join-Path $PreviousBundlePath 'results') "$number.json"
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { continue }
        $receipt = Get-Content -LiteralPath $source -Raw | ConvertFrom-Json
        $partial = ($number -eq 8 -and $number -eq $Checkpoint)
        Assert-BundleTransferReceipt $receipt $Plan $number -AllowFailure:$partial
        if ($partial) {
            $workloads = @(Get-PhaseTwoWorkloads $Plan)
            foreach ($part in $receipt.parts.PSObject.Properties) {
                if ($part.Name -cnotin $workloads) { throw 'Partial receipt contains an unselected workload.' }
                $age = [datetime]::UtcNow - [datetime]::Parse($part.Value).ToUniversalTime()
                if ($age.TotalMinutes -lt -5 -or $age.TotalHours -gt 24) { throw 'Partial workload receipt is stale or future-dated.' }
            }
        }
        $target = Join-Path (Join-Path $Destination 'results') "$number.json"
        if (Test-Path -LiteralPath $target) { throw 'Prior receipt would overwrite an existing result.' }
        Write-DeploymentJson $target $receipt
        $copied += $number
    }
    if ($Checkpoint -eq 7 -and 6 -notin $copied) { throw 'Previous host bundle lacks the matching completed checkpoint 6 receipt required by checkpoint 7.' }
}

function Download-BundleTransfer {
    param($Plan, [int]$Checkpoint, [string]$AccountName, [string]$ManifestHash, [string]$DestinationRoot, [string]$PreviousBundlePath)
    if ($ManifestHash -cnotmatch '^[a-f0-9]{64}$') { throw 'Supply the exact manifest SHA256 printed by Publish over your trusted operator channel.' }
    $version = Get-BundleTransferVersion $Plan $Checkpoint
    $stage = New-BundleTransferDirectory $DestinationRoot
    try {
        $manifestPath = Join-Path $stage 'manifest.json'
        Receive-BundleTransferBlob $Plan $AccountName bundles "$version/$ManifestHash/manifest.json" $manifestPath
        if ((Get-BundleTransferHash $manifestPath) -cne $ManifestHash) { throw 'Pinned manifest hash mismatch.' }
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        Assert-BundleTransferManifest $manifest $Plan $Checkpoint
        foreach ($file in $manifest.files) {
            $target = Get-BundleTransferPath $stage $file.path
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            Receive-BundleTransferBlob $Plan $AccountName bundles "$version/$ManifestHash/$($file.path)" $target
            if ((Get-Item -LiteralPath $target).Length -ne $file.length -or (Get-BundleTransferHash $target) -cne $file.sha256) {
                throw "Bundle file failed consistency check: $($file.path)"
            }
        }
        $downloadedPlan = Get-Content -LiteralPath (Join-Path $stage 'plan.json') -Raw | ConvertFrom-Json
        Assert-BundleTransferPlan $downloadedPlan $Checkpoint
        if (($downloadedPlan | ConvertTo-Json -Depth 30 -Compress) -cne ($Plan | ConvertTo-Json -Depth 30 -Compress)) {
            throw 'Downloaded plan differs from the trusted requested plan.'
        }
        Copy-BundleTransferPriorReceipts $Plan $Checkpoint $PreviousBundlePath $stage
        Write-DeploymentJson (Join-Path $stage 'transfer.json') @{
            schemaVersion = 1; accountName = $AccountName; version = $version; manifestHash = $ManifestHash; checkpoint = $Checkpoint
        }
        # Always a fresh folder, even when downloading the same version twice. Never touch live results.
        $destination = Join-Path $DestinationRoot ("bundle-$Checkpoint-$($ManifestHash.Substring(0, 12))-" + [guid]::NewGuid().ToString('N').Substring(0, 12))
        Move-Item -LiteralPath $stage -Destination $destination
        return $destination
    }
    finally { if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force } }
}

function Send-BundleTransferReceipt {
    param($Plan, [int]$Checkpoint, [string]$BundleRoot, [string]$AccountName, [string]$ManifestHash, [string]$WorkRoot)
    $version = Get-BundleTransferVersion $Plan $Checkpoint
    if ($ManifestHash -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid manifest pin.' }
    $binding = Get-Content -LiteralPath (Join-Path $BundleRoot 'transfer.json') -Raw | ConvertFrom-Json
    if ($binding.schemaVersion -ne 1 -or $binding.accountName -cne $AccountName -or $binding.version -cne $version -or
        $binding.checkpoint -ne $Checkpoint -or $binding.manifestHash -cne $ManifestHash -or
        (Get-BundleTransferHash (Join-Path $BundleRoot 'manifest.json')) -cne $ManifestHash) { throw 'Downloaded bundle transfer binding differs.' }
    $manifest = Get-Content -LiteralPath (Join-Path $BundleRoot 'manifest.json') -Raw | ConvertFrom-Json
    Assert-BundleTransferManifest $manifest $Plan $Checkpoint
    $planEntry = @($manifest.files | Where-Object path -ceq 'plan.json')[0]
    if ((Get-BundleTransferHash (Join-Path $BundleRoot 'plan.json')) -cne $planEntry.sha256) { throw 'Downloaded plan changed; do not upload against another request.' }
    $receipt = Get-Content -LiteralPath (Join-Path (Join-Path $BundleRoot 'results') "$Checkpoint.json") -Raw | ConvertFrom-Json
    Assert-BundleTransferReceipt $receipt $Plan $Checkpoint -AllowFailure
    $stage = New-BundleTransferDirectory $WorkRoot
    try {
        $path = Join-Path $stage 'receipt.json'
        Write-DeploymentJson $path @{ schemaVersion = 1; version = $version; manifestHash = $ManifestHash; receipt = $receipt }
        Invoke-BundleTransferBlob $Plan $AccountName receipts @('upload', '--name', "$version/$ManifestHash/receipt.json", '--file', $path, '--overwrite', 'true') | Out-Null
        return $receipt.status
    }
    finally { Remove-Item -LiteralPath $stage -Recurse -Force }
}

function Receive-BundleTransferReceipt {
    param($Plan, [int]$Checkpoint, [string]$BundleRoot, [string]$AccountName, [string]$ManifestHash, [string]$WorkRoot, [switch]$AllowMissing)
    $version = Get-BundleTransferVersion $Plan $Checkpoint
    if ($ManifestHash -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid manifest pin.' }
    if ($AllowMissing -and -not (Test-BundleTransferBlob $Plan $AccountName receipts "$version/$ManifestHash/receipt.json")) {
        return [pscustomobject]@{ status = 'NotAvailable'; checkpoint = $Checkpoint; version = $version; manifestHash = $ManifestHash }
    }
    $stage = New-BundleTransferDirectory $WorkRoot
    $temporary = $null
    try {
        $path = Join-Path $stage 'receipt.json'
        Receive-BundleTransferBlob $Plan $AccountName receipts "$version/$ManifestHash/receipt.json" $path
        $envelope = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        if ($envelope.schemaVersion -ne 1 -or $envelope.version -cne $version -or $envelope.manifestHash -cne $ManifestHash) {
            throw 'Receipt envelope does not match the pinned published version.'
        }
        if ($envelope.receipt.status -cin 'Failed', 'AwaitingWorkloads') {
            Assert-BundleTransferReceipt $envelope.receipt $Plan $Checkpoint -AllowFailure
            throw "Host receipt is not Completed ($($envelope.receipt.status)). $($envelope.receipt.error) Local last-good receipt retained."
        }
        Assert-BundleTransferReceipt $envelope.receipt $Plan $Checkpoint
        $results = Join-Path $BundleRoot 'results'
        New-Item -ItemType Directory -Path $results -Force | Out-Null
        $destination = Join-Path $results "$Checkpoint.json"
        $temporary = Join-Path $results ([guid]::NewGuid().ToString('N') + '.incoming')
        Write-DeploymentJson $temporary $envelope.receipt
        if (Test-Path -LiteralPath $destination) { [IO.File]::Replace($temporary, $destination, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $destination) }
        return $destination
    }
    finally {
        if ($temporary -and (Test-Path -LiteralPath $temporary)) { Remove-Item -LiteralPath $temporary -Force }
        Remove-Item -LiteralPath $stage -Recurse -Force
    }
}

function Get-BundleTransferAccountName {
    param($Plan)
    $text = "$($Plan.subscriptionId)/$($Plan.resourceGroup)/$($Plan.resourcePrefix)".ToLowerInvariant()
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { $suffix = ([BitConverter]::ToString($algorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)))).Replace('-', '').ToLowerInvariant().Substring(0, 13) }
    finally { $algorithm.Dispose() }
    return "st$($Plan.resourcePrefix)$suffix"
}

function Assert-BundleTransferStorage {
    param($Account, $Plan, [string]$AccountName)
    $expectedId = "/subscriptions/$($Plan.subscriptionId)/resourceGroups/$($Plan.resourceGroup)/providers/Microsoft.Storage/storageAccounts/$AccountName"
    if ($Account.id -ne $expectedId -or $Account.tags.managedBy -cne 'interactive-deployment' -or
        $Account.tags.labPrefix -cne $Plan.resourcePrefix -or $Account.tags.bundleTransfer -cne 'v1' -or
        $Account.tags.tenantId -ne $Plan.tenantId) { throw 'Storage account collision: only owned, transfer-tagged resources may be reused.' }
    if ($Account.kind -cne 'StorageV2' -or $Account.sku.name -cne 'Standard_LRS' -or $Account.location -ne $Plan.region -or
        $Account.minimumTlsVersion -cne 'TLS1_2' -or $Account.enableHttpsTrafficOnly -ne $true -or
        $Account.allowBlobPublicAccess -ne $false -or $Account.allowSharedKeyAccess -ne $false -or
        $Account.defaultToOAuthAuthentication -ne $true) { throw 'Existing storage account has unsafe or unexpected configuration; no automatic overwrite.' }
}

function Assert-BundleTransferContainers {
    param($Plan, [string]$AccountName, [switch]$RequireBoth)
    $id = "/subscriptions/$($Plan.subscriptionId)/resourceGroups/$($Plan.resourceGroup)/providers/Microsoft.Storage/storageAccounts/$AccountName"
    $response = Invoke-DeploymentAz $Plan.subscriptionId @('rest', '--method', 'get', '--url', "$id/blobServices/default/containers?api-version=2023-05-01", '-o', 'json') | ConvertFrom-Json
    if ($response.nextLink) { throw 'Unexpected paginated container list; inspect storage ownership before reuse.' }
    foreach ($container in @($response.value)) {
        if ($container.name -notin 'bundles', 'receipts' -or $container.properties.publicAccess -notin $null, 'None') {
            throw 'Existing storage account contains unexpected or public containers; no automatic overwrite.'
        }
    }
    if ($RequireBoth -and @($response.value).Count -ne 2) { throw 'Provisioning did not produce both private containers.' }
}

function Initialize-BundleTransferStorage {
    param($Plan, [string]$TemplatePath, [string]$SettingsPath, [string]$OperatorPrincipalId, [string]$HostPrincipalId)
    if (-not $OperatorPrincipalId) {
        $user = Invoke-DeploymentAz $Plan.subscriptionId @('rest', '--method', 'get',
            '--url', 'https://graph.microsoft.com/v1.0/me', '--resource', 'https://graph.microsoft.com/', '-o', 'json') | ConvertFrom-Json
        $OperatorPrincipalId = $user.id
    }
    if (-not $HostPrincipalId) { $HostPrincipalId = $OperatorPrincipalId }
    foreach ($id in $OperatorPrincipalId, $HostPrincipalId) {
        if (-not (Test-DeploymentInput subscriptionId $id)) { throw 'Supply a valid Entra user object ID (not an application/client ID).' }
    }
    $name = Get-BundleTransferAccountName $Plan
    Write-Host "COST/RBAC: create/reuse StorageV2 Standard_LRS $name in $($Plan.resourceGroup), $($Plan.region). Storage, transactions and egress can incur charges."
    Write-Host "Container-scoped Entra roles: operator $OperatorPrincipalId = bundles Storage Blob Data Contributor / receipts Storage Blob Data Reader."
    Write-Host "Host $HostPrincipalId = bundles Storage Blob Data Reader / receipts Storage Blob Data Contributor."
    Write-Host 'Both identities are interactive Entra USERS. No VM identity, keys, SAS, or VM firewall changes. RBAC assignment permission is required; propagation can take several minutes.'
    if ((Read-Host "Type CREATE $name to approve storage costs and these RBAC assignments") -cne "CREATE $name") { throw 'Storage/RBAC provisioning was not approved.' }
    $accounts = Invoke-DeploymentAz $Plan.subscriptionId @('storage', 'account', 'list', '-g', $Plan.resourceGroup, '-o', 'json') | ConvertFrom-Json
    $existing = @($accounts | Where-Object name -eq $name)
    if ($existing.Count) {
        if ($existing.Count -ne 1) { throw 'Ambiguous storage ownership.' }
        Assert-BundleTransferStorage $existing[0] $Plan $name
        Assert-BundleTransferContainers $Plan $name
    }
    else {
        $availability = Invoke-DeploymentAz $Plan.subscriptionId @('storage', 'account', 'check-name', '--name', $name, '-o', 'json') | ConvertFrom-Json
        if ($availability.nameAvailable -ne $true) { throw 'Deterministic storage name is already taken. No existing account will be adopted.' }
    }
    Invoke-DeploymentAz $Plan.subscriptionId @(
        'deployment', 'group', 'create', '-g', $Plan.resourceGroup, '--name', "bundle-storage-$($Plan.resourcePrefix)",
        '--template-file', $TemplatePath, '--parameters', "location=$($Plan.region)", "resourcePrefix=$($Plan.resourcePrefix)",
        "accountName=$name", "tenantId=$($Plan.tenantId)", "operatorPrincipalId=$OperatorPrincipalId", "hostPrincipalId=$HostPrincipalId", '-o', 'none'
    ) | Out-Null
    $account = Invoke-DeploymentAz $Plan.subscriptionId @('storage', 'account', 'show', '-g', $Plan.resourceGroup, '--name', $name, '-o', 'json') | ConvertFrom-Json
    Assert-BundleTransferStorage $account $Plan $name
    Assert-BundleTransferContainers $Plan $name -RequireBoth
    $settings = [ordered]@{
        schemaVersion = 1; accountName = $name; subscriptionId = $Plan.subscriptionId; tenantId = $Plan.tenantId
        resourceGroup = $Plan.resourceGroup; resourcePrefix = $Plan.resourcePrefix; region = $Plan.region
    }
    Write-DeploymentJson $SettingsPath $settings
    return [pscustomobject]$settings
}
