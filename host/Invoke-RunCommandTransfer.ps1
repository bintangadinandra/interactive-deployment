function Invoke-HostBundleTransfer {
    param([string]$EncodedRequest)
    $ErrorActionPreference = 'Stop'
    $request = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($EncodedRequest)) | ConvertFrom-Json
    if ($request.hostName -ne $env:COMPUTERNAME -or $request.transferId -cnotmatch '^[a-f0-9]{32}$' -or
        $request.packetHash -cnotmatch '^[a-f0-9]{64}$' -or $request.checkpoint -notin 6, 7, 8, 10 -or
        $request.operation -cnotin 'Chunk', 'Commit', 'Describe', 'Read' -or
        $request.length -lt 1 -or $request.length -gt 3MB -or
        $request.chunks -ne [Math]::Ceiling($request.length / 24000)) {
        throw 'Invalid transfer request or host identity.'
    }
    function Assert-TransferPath([string]$Path) {
        $current = $Path
        while ($current) {
            if ((Test-Path -LiteralPath $current) -and
                ((Get-Item -LiteralPath $current -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Transfer path contains a reparse point: $current"
            }
            $current = Split-Path -Parent $current
        }
    }
    function Get-TransferBytesHash([byte[]]$Bytes) {
        $algorithm = [Security.Cryptography.SHA256]::Create()
        try { return ([BitConverter]::ToString($algorithm.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
        finally { $algorithm.Dispose() }
    }
    function Complete-TransferResponse($Response) {
        Write-Output ('ARCMONITOR_TRANSFER=' + ($Response | ConvertTo-Json -Depth 5 -Compress))
    }
    $directory = Join-Path (Join-Path $env:ProgramData 'InteractiveDeployment\Transfers') $request.transferId
    Assert-TransferPath $directory
    $bundle = Join-Path $directory 'bundle'
    $readyPath = Join-Path $directory 'ready.json'
    $binding = [ordered]@{
        hostName = $request.hostName; version = $request.version; packetHash = $request.packetHash
        checkpoint = $request.checkpoint; length = $request.length; chunks = $request.chunks
    }
    $bindingJson = $binding | ConvertTo-Json -Compress
    $statePath = Join-Path $directory 'upload.json'
    if (Test-Path -LiteralPath $statePath) {
        Assert-TransferPath $statePath
        if ([IO.File]::ReadAllText($statePath) -cne $bindingJson) { throw 'Existing transfer has a different binding.' }
    }
    elseif ($request.operation -eq 'Chunk') {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
        [IO.File]::WriteAllText($statePath, $bindingJson)
    }
    else { throw 'Transfer upload state is missing. Refresh the host request to publish a new bundle.' }
    Assert-TransferPath $readyPath
    if (Test-Path -LiteralPath $readyPath) {
        if ([IO.File]::ReadAllText($readyPath) -cne $bindingJson) { throw 'Ready bundle has a different binding.' }
        Assert-TransferPath $bundle
        if (-not (Test-Path -LiteralPath $bundle -PathType Container)) { throw 'Ready bundle directory is missing.' }
        if ($request.operation -in 'Chunk', 'Commit') {
            Complete-TransferResponse @{ status = 'Ready'; bundlePath = $bundle }
            return
        }
    }
    elseif ($request.operation -in 'Describe', 'Read') { throw 'Host bundle upload is incomplete.' }
    switch ($request.operation) {
        Chunk {
            $expectedLength = [Math]::Min(24000, $request.length - ($request.index * 24000))
            if ($request.index -lt 0 -or $request.index -ge $request.chunks -or
                $request.data -cnotmatch '^[A-Za-z0-9+/]+={0,2}$' -or $request.data.Length -ne $expectedLength) {
                throw 'Invalid upload chunk.'
            }
            $path = Join-Path $directory ("chunk-{0:D4}.txt" -f [int]$request.index)
            Assert-TransferPath $path
            if (Test-Path -LiteralPath $path) {
                if ([IO.File]::ReadAllText($path) -cne $request.data) { throw 'Upload chunk differs; refusing overwrite.' }
            }
            else { [IO.File]::WriteAllText($path, $request.data) }
            Complete-TransferResponse @{ status = 'ChunkWritten'; index = $request.index }
        }
        Commit {
            $encoded = New-Object Text.StringBuilder
            for ($i = 0; $i -lt $request.chunks; $i++) {
                $path = Join-Path $directory ("chunk-{0:D4}.txt" -f $i)
                Assert-TransferPath $path
                [void]$encoded.Append([IO.File]::ReadAllText($path))
            }
            if ($encoded.Length -ne $request.length) { throw 'Upload length mismatch.' }
            $compressed = [Convert]::FromBase64String($encoded.ToString())
            if ((Get-TransferBytesHash $compressed) -cne $request.packetHash) { throw 'Upload hash mismatch.' }
            $inputStream = New-Object IO.MemoryStream(,$compressed)
            $gzip = New-Object IO.Compression.GZipStream($inputStream, [IO.Compression.CompressionMode]::Decompress)
            $outputStream = New-Object IO.MemoryStream
            try {
                $buffer = New-Object byte[] 8192
                while (($count = $gzip.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    if ($outputStream.Length + $count -gt 10MB) { throw 'Expanded bundle exceeds 10 MiB.' }
                    $outputStream.Write($buffer, 0, $count)
                }
                $packet = [Text.Encoding]::UTF8.GetString($outputStream.ToArray()) | ConvertFrom-Json
            }
            finally { $gzip.Dispose(); $inputStream.Dispose(); $outputStream.Dispose() }
            if ($packet.version -cne $request.version -or $packet.checkpoint -ne $request.checkpoint) { throw 'Bundle version mismatch.' }
            $seen = @{}
            foreach ($file in $packet.files) {
                if ($file.path -cnotin @($request.allowedPaths) -or $seen.ContainsKey($file.path) -or
                    $file.path -match '(^[/\\]|(^|[/\\])\.\.([/\\]|$)|:|\\)' -or
                    $file.sha256 -cnotmatch '^[a-f0-9]{64}$' -or $file.length -lt 1 -or $file.length -gt 5MB) {
                    throw 'Invalid or duplicate bundle path/entry.'
                }
                $bytes = [Convert]::FromBase64String($file.data)
                if ($bytes.Length -ne $file.length -or (Get-TransferBytesHash $bytes) -cne $file.sha256) { throw 'Bundle file hash/length mismatch.' }
                $seen[$file.path] = $true
            }
            foreach ($required in $request.allowedPaths) {
                if ($required -cne 'host/Get-PhaseTwoGuestInventory.ps1' -and -not $seen.ContainsKey($required)) {
                    throw "Bundle is missing $required."
                }
            }
            $planEntry = @($packet.files | Where-Object path -ceq 'plan.json')[0]
            $plan = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($planEntry.data)) | ConvertFrom-Json
            if ($plan.hostName -cne $request.hostName -or $plan.requests."$($request.checkpoint)" -cne $request.requestId -or
                ($plan | ConvertTo-Json -Depth 30 -Compress) -cne ($request.plan | ConvertTo-Json -Depth 30 -Compress)) {
                throw 'Bundle plan differs from the trusted request.'
            }
            $install = Join-Path $directory ('install-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $install | Out-Null
            try {
                foreach ($file in $packet.files) {
                    $target = $install
                    foreach ($part in $file.path.Split('/')) { $target = Join-Path $target $part }
                    New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
                    [IO.File]::WriteAllBytes($target, [Convert]::FromBase64String($file.data))
                }
                New-Item -ItemType Directory -Path (Join-Path $install 'results') -Force | Out-Null
                if (Test-Path -LiteralPath $bundle) { throw 'Bundle directory already exists without a ready marker; refresh the host request.' }
                Move-Item -LiteralPath $install -Destination $bundle
                [IO.File]::WriteAllText($readyPath, $bindingJson)
            }
            finally { if (Test-Path -LiteralPath $install) { Remove-Item -LiteralPath $install -Recurse -Force } }
            for ($i = 0; $i -lt $request.chunks; $i++) {
                Remove-Item -LiteralPath (Join-Path $directory ("chunk-{0:D4}.txt" -f $i))
            }
            Complete-TransferResponse @{ status = 'Ready'; bundlePath = $bundle }
        }
        default {
            $receiptPath = Join-Path $bundle "results\$($request.checkpoint).json"
            Assert-TransferPath $receiptPath
            if (-not (Test-Path -LiteralPath $receiptPath -PathType Leaf)) {
                if ($request.operation -ne 'Describe') { throw 'Receipt disappeared during retrieval.' }
                Complete-TransferResponse @{ status = 'NotAvailable'; bundlePath = $bundle }
                return
            }
            if ((Get-Item -LiteralPath $receiptPath).Length -gt 1MB) { throw 'Receipt exceeds 1 MiB.' }
            $bytes = [IO.File]::ReadAllBytes($receiptPath)
            $hash = Get-TransferBytesHash $bytes
            if ($request.operation -eq 'Describe') {
                Complete-TransferResponse @{ status = 'Available'; length = $bytes.Length; sha256 = $hash; bundlePath = $bundle }
            }
            else {
                if ($request.receiptHash -cne $hash -or $request.offset -lt 0 -or $request.offset -ge $bytes.Length -or
                    $request.offset % 1800 -ne 0) { throw 'Receipt changed or invalid read offset. Retry retrieval.' }
                $count = [Math]::Min(1800, $bytes.Length - $request.offset)
                Complete-TransferResponse @{
                    status = 'ReceiptChunk'; offset = $request.offset
                    data = [Convert]::ToBase64String($bytes, $request.offset, $count)
                }
            }
        }
    }
}
