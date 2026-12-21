$ErrorActionPreference = 'Stop'

function Invoke-RunCommandTransferRequest {
    param($Plan, $Request, [string]$Root, [string]$WorkRoot)
    $stage = New-BundleTransferDirectory $WorkRoot
    try {
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Request | ConvertTo-Json -Depth 30 -Compress)))
        $scriptPath = Join-Path $stage 'transfer.ps1'
        $source = [IO.File]::ReadAllText((Join-Path $Root 'host\Invoke-RunCommandTransfer.ps1'))
        $source += "`nInvoke-HostBundleTransfer -EncodedRequest '$encoded'`n"
        if ([Text.Encoding]::UTF8.GetByteCount($source) -gt 60000) { throw 'Run Command script exceeds the transfer size limit.' }
        [IO.File]::WriteAllText($scriptPath, $source, (New-Object Text.UTF8Encoding($false)))
        $response = Invoke-DeploymentAz $Plan.subscriptionId @(
            'vm', 'run-command', 'invoke', '--resource-group', $Plan.resourceGroup, '--name', $Plan.hostName,
            '--command-id', 'RunPowerShellScript', '--scripts', "@$scriptPath", '-o', 'json'
        ) | ConvertFrom-Json
        $lines = @($response.value | ForEach-Object { $_.message -split '\r?\n' } |
            Where-Object { $_.StartsWith('ARCMONITOR_TRANSFER=') })
        if ($lines.Count -ne 1 -or -not @($response.value).Count -or
            @($response.value | Where-Object { $_.code -notlike '*/succeeded' -or ($_.code -like '*/StdErr/*' -and $_.message) }).Count) {
            $details = ($response.value | ForEach-Object { $_.message }) -join "`n"
            throw "VM Run Command transfer failed or returned truncated/malformed output. $details"
        }
        return ($lines[0].Substring('ARCMONITOR_TRANSFER='.Length) | ConvertFrom-Json)
    }
    finally { Remove-Item -LiteralPath $stage -Recurse -Force }
}

function New-RunCommandTransferPacket {
    param($Plan, [int]$Checkpoint, [string]$BundleRoot, [string]$WorkRoot)
    $stage = New-BundleTransferDirectory $WorkRoot
    try {
        $paths = @(Get-BundleTransferFiles)
        if ($Checkpoint -eq 7) {
            Copy-BundleTransferPriorReceipts $Plan $Checkpoint $BundleRoot $stage
            $paths += 'results/6.json'
        }
        $files = @()
        $total = 0
        foreach ($relative in $paths) {
            $path = if ($relative -eq 'results/6.json') { Join-Path $stage 'results\6.json' } else { Get-BundleTransferPath $BundleRoot $relative }
            if ($relative -eq 'host/Get-PhaseTwoGuestInventory.ps1' -and -not (Test-Path -LiteralPath $path)) { continue }
            $length = (Get-Item -LiteralPath $path).Length
            $total += $length
            if ($length -lt 1 -or $total -gt 5MB) { throw 'Run Command bundles must contain nonempty files totaling at most 5 MiB; use manual or Blob transfer for larger bundles.' }
            $files += [ordered]@{
                path = $relative; length = $length; sha256 = Get-BundleTransferHash $path
                data = [Convert]::ToBase64String([IO.File]::ReadAllBytes($path))
            }
        }
        $planEntry = @($files | Where-Object path -ceq 'plan.json')[0]
        $snapshot = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($planEntry.data)) | ConvertFrom-Json
        Assert-BundleTransferPlan $snapshot $Checkpoint
        if (($snapshot | ConvertTo-Json -Depth 30 -Compress) -cne ($Plan | ConvertTo-Json -Depth 30 -Compress)) { throw 'Bundle plan changed during transfer preparation.' }
        $packet = @{ version = Get-BundleTransferVersion $Plan $Checkpoint; checkpoint = $Checkpoint; files = $files }
        $bytes = [Text.Encoding]::UTF8.GetBytes(($packet | ConvertTo-Json -Depth 30 -Compress))
        if ($bytes.Length -gt 10MB) { throw 'Expanded transfer packet exceeds 10 MiB.' }
        $outputStream = New-Object IO.MemoryStream
        $gzip = New-Object IO.Compression.GZipStream($outputStream, [IO.Compression.CompressionMode]::Compress, $true)
        try {
            $gzip.Write($bytes, 0, $bytes.Length)
            $gzip.Dispose()
            $compressed = $outputStream.ToArray()
        }
        finally { $gzip.Dispose(); $outputStream.Dispose() }
        $path = Join-Path $stage 'packet.gz'
        [IO.File]::WriteAllBytes($path, $compressed)
        $data = [Convert]::ToBase64String($compressed)
        if ($data.Length -gt 3MB) { throw 'Compressed Run Command transfer exceeds 3 MiB; use manual or Blob transfer.' }
        return [pscustomobject]@{ data = $data; sha256 = Get-BundleTransferHash $path; allowedPaths = $paths }
    }
    finally { Remove-Item -LiteralPath $stage -Recurse -Force }
}

function Sync-RunCommandBundleTransfer {
    param($Plan, [int]$Checkpoint, [string]$BundleRoot, [string]$Root, [string]$WorkRoot)
    $version = Get-BundleTransferVersion $Plan $Checkpoint
    Assert-BundleTransferLogin $Plan
    $pinPath = Join-Path $WorkRoot "$Checkpoint-run-command.json"
    $pin = $null
    if (Test-Path -LiteralPath $pinPath) {
        $saved = Get-Content -LiteralPath $pinPath -Raw | ConvertFrom-Json
        if ($saved.schemaVersion -ne 1) { throw 'Unsupported Run Command transfer pin.' }
        if ($saved.request.version -ceq $version) { $pin = $saved }
    }
    if ($pin -and ($pin.request.transferId -cnotmatch '^[a-f0-9]{32}$' -or
        $pin.request.hostName -cne $Plan.hostName -or $pin.request.checkpoint -ne $Checkpoint -or
        $pin.request.packetHash -cnotmatch '^[a-f0-9]{64}$')) { throw 'Invalid Run Command transfer pin.' }
    if (-not $pin -or -not $pin.ready) {
        $packet = New-RunCommandTransferPacket $Plan $Checkpoint $BundleRoot $WorkRoot
        if (-not $pin -or $pin.request.packetHash -cne $packet.sha256) {
            $request = [pscustomobject]@{
                operation = 'Chunk'; transferId = [guid]::NewGuid().ToString('N'); hostName = $Plan.hostName
                checkpoint = $Checkpoint; version = $version; requestId = $Plan.requests."$Checkpoint"; plan = $Plan
                packetHash = $packet.sha256; length = $packet.data.Length; chunks = [int][Math]::Ceiling($packet.data.Length / 24000)
                allowedPaths = $packet.allowedPaths; index = 0; data = ''; receiptHash = ''; offset = 0
            }
            $pin = [pscustomobject]@{ schemaVersion = 1; ready = $false; request = $request; bundlePath = $null }
            Write-DeploymentJson $pinPath $pin
        }
        $request = $pin.request
        for ($i = 0; $i -lt $request.chunks; $i++) {
            Write-Host "Sending host bundle chunk $($i + 1)/$($request.chunks)..."
            $request.operation = 'Chunk'; $request.index = $i
            $request.data = $packet.data.Substring($i * 24000, [Math]::Min(24000, $packet.data.Length - $i * 24000))
            $response = Invoke-RunCommandTransferRequest $Plan $request $Root $WorkRoot
            if ($response.status -ceq 'Ready') { break }
            if ($response.status -cne 'ChunkWritten' -or $response.index -ne $i) { throw 'Host did not acknowledge the upload chunk.' }
        }
        $request.operation = 'Commit'; $request.data = ''
        $response = Invoke-RunCommandTransferRequest $Plan $request $Root $WorkRoot
        if ($response.status -cne 'Ready' -or -not $response.bundlePath) { throw 'Host did not confirm bundle installation.' }
        $pin.ready = $true; $pin.bundlePath = $response.bundlePath
        Write-DeploymentJson $pinPath $pin
        return [pscustomobject]@{ status = 'NotAvailable'; bundlePath = $pin.bundlePath }
    }
    $request = $pin.request
    $request.operation = 'Describe'; $request.data = ''
    $description = Invoke-RunCommandTransferRequest $Plan $request $Root $WorkRoot
    if ($description.bundlePath -cne $pin.bundlePath) { throw 'Host bundle path differs from the pinned publication.' }
    if ($description.status -ceq 'NotAvailable') { return $description }
    if ($description.status -cne 'Available' -or $description.length -lt 1 -or $description.length -gt 1MB -or
        $description.sha256 -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid receipt description.' }
    $stage = New-BundleTransferDirectory $WorkRoot
    $temporary = $null
    $outputStream = New-Object IO.MemoryStream
    try {
        for ($offset = 0; $offset -lt $description.length; $offset += 1800) {
            $request.operation = 'Read'; $request.offset = $offset; $request.receiptHash = $description.sha256
            $response = Invoke-RunCommandTransferRequest $Plan $request $Root $WorkRoot
            if ($response.status -cne 'ReceiptChunk' -or $response.offset -ne $offset -or $response.data.Length -gt 2400) { throw 'Invalid receipt chunk response.' }
            $bytes = [Convert]::FromBase64String($response.data)
            if ($bytes.Length -ne [Math]::Min(1800, $description.length - $offset)) { throw 'Receipt chunk length mismatch.' }
            $outputStream.Write($bytes, 0, $bytes.Length)
        }
        $incoming = Join-Path $stage 'receipt.json'
        [IO.File]::WriteAllBytes($incoming, $outputStream.ToArray())
        if ((Get-BundleTransferHash $incoming) -cne $description.sha256) { throw 'Received receipt hash mismatch.' }
        $receipt = Get-Content -LiteralPath $incoming -Raw | ConvertFrom-Json
        Assert-BundleTransferReceipt $receipt $Plan $Checkpoint -AllowFailure
        if ($receipt.status -cin 'Failed', 'AwaitingWorkloads') {
            throw "Host receipt is not Completed ($($receipt.status)). $($receipt.error) Rerun host work in the same folder to preserve partial workload progress. Local last-good receipt retained."
        }
        Assert-BundleTransferReceipt $receipt $Plan $Checkpoint
        $results = Join-Path $BundleRoot 'results'
        New-Item -ItemType Directory -Path $results -Force | Out-Null
        $destination = Join-Path $results "$Checkpoint.json"
        $temporary = Join-Path $results ([guid]::NewGuid().ToString('N') + '.incoming')
        Copy-Item -LiteralPath $incoming -Destination $temporary
        if (Test-Path -LiteralPath $destination) { [IO.File]::Replace($temporary, $destination, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $destination) }
        return [pscustomobject]@{ status = 'Received'; bundlePath = $pin.bundlePath }
    }
    finally {
        $outputStream.Dispose()
        if ($temporary -and (Test-Path -LiteralPath $temporary)) { Remove-Item -LiteralPath $temporary -Force }
        Remove-Item -LiteralPath $stage -Recurse -Force
    }
}
