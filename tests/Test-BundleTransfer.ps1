# OFFLINE ONLY: mock Azure CLI and keep disposable fixtures inside this repository.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'shared\Common.ps1')
. (Join-Path $root 'shared\PhaseTwo.ps1')
. (Join-Path $root 'shared\BundleTransfer.ps1')
. (Join-Path $root 'shared\RunCommandTransfer.ps1')
$fixture = Join-Path $root ('.bt-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $fixture | Out-Null
$script:passed = 0
$script:failed = 0
$script:blobs = @{}
$script:calls = New-Object 'System.Collections.Generic.List[string]'
$script:failExists = $false
$script:approval = ''
$script:accounts = @()
$script:available = $true
$script:deployments = 0
$plan = [pscustomobject][ordered]@{
    subscriptionId = '11111111-1111-1111-1111-111111111111'
    tenantId = '22222222-2222-2222-2222-222222222222'
    resourceGroup = 'rg-lab'; resourcePrefix = 'demo'; region = 'eastus'; hostVmSize = 'Standard_E8s_v6'
    bundleId = ('a' * 32); hostName = 'vm-demo'; sqlArcRegion = 'malaysiawest'
    requests = [pscustomobject]@{ '6' = ('b' * 32); '8' = ('e' * 32) }
    selectionRevision = ('c' * 32); guests = @('SQL2019-GUEST')
    arcVerifiedUtc = $null; monitoringVerifiedUtc = $null; arcRunCommandVerification = 'NotVerified'
}
$bundle = Join-Path $fixture 'operator-bundle'
$work = Join-Path $fixture 'work'
$downloads = Join-Path $fixture 'downloads'
$settingsPath = Join-Path $fixture 'bundle-storage.json'
$accountName = Get-BundleTransferAccountName $plan
$script:account = [pscustomobject]@{
    name = $accountName
    id = "/subscriptions/$($plan.subscriptionId)/resourceGroups/rg-lab/providers/Microsoft.Storage/storageAccounts/$accountName"
    tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo'; bundleTransfer = 'v1'; tenantId = $plan.tenantId }
    kind = 'StorageV2'; sku = @{ name = 'Standard_LRS' }; location = 'eastus'
    minimumTlsVersion = 'TLS1_2'; enableHttpsTrafficOnly = $true; allowBlobPublicAccess = $false
    allowSharedKeyAccess = $false; defaultToOAuthAuthentication = $true
}
$script:publicContainer = $false
$script:wrongTenant = $false
$script:graphFails = $false
$script:runCommandMode = ''
$script:runCommandRequests = New-Object 'System.Collections.Generic.List[object]'
function Assert([bool]$Value, [string]$Message) { if (-not $Value) { throw $Message } }
function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($failure -and $failure -match $Pattern) "Expected '$Pattern', got '$failure'."
}
function Test([string]$Name, [scriptblock]$Action) {
    try { & $Action; $script:passed++; Write-Host "PASS $Name" }
    catch { $script:failed++; Write-Host "FAIL ${Name}: $($_.Exception.Message)" -ForegroundColor Red }
}
function Read-Host { param([string]$Prompt); return $script:approval }
function Get-Argument([object[]]$Values, [string]$Name) {
    return $Values[[Array]::IndexOf($Values, $Name) + 1]
}
function az {
    $a = @($args)
    $script:calls.Add(($a -join ' '))
    $global:LASTEXITCODE = 0
    Assert ((Get-Argument $a '--subscription') -eq $plan.subscriptionId) 'Missing explicit subscription.'
    $result = switch ($a[0..1] -join ' ') {
        'account show' {
            @{ id = $plan.subscriptionId; tenantId = $(if ($script:wrongTenant) { [guid]::NewGuid().ToString() } else { $plan.tenantId }); state = 'Enabled' }; break
        }
        'storage account' {
            switch ($a[2]) {
                list { ConvertTo-Json -InputObject @($script:accounts) -Depth 20 -Compress; return }
                check-name { @{ nameAvailable = $script:available }; break }
                show { $script:account; break }
                default { throw 'Unexpected storage account operation.' }
            }
            break
        }
        'deployment group' { $script:deployments++; return '' }
        'vm run-command' {
            $sourcePath = (Get-Argument $a '--scripts').Substring(1)
            $source = [IO.File]::ReadAllText($sourcePath)
            Assert ([Text.Encoding]::UTF8.GetByteCount($source) -le 60000) 'Run Command script exceeded the upload bound.'
            $encoded = [regex]::Match($source, "Invoke-HostBundleTransfer -EncodedRequest '([A-Za-z0-9+/=]+)'").Groups[1].Value
            $request = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded)) | ConvertFrom-Json
            $script:runCommandRequests.Add($request)
            if ($script:runCommandMode -eq 'Native') { $global:LASTEXITCODE = 1; return '' }
            if ($script:runCommandMode -eq 'ChunkFailure' -and $request.operation -eq 'Chunk' -and $request.index -eq 1) {
                $global:LASTEXITCODE = 1; return ''
            }
            $oldProgramData = $env:ProgramData; $oldComputer = $env:COMPUTERNAME
            $env:ProgramData = Join-Path $fixture 'host-programdata'; $env:COMPUTERNAME = $plan.hostName.ToUpperInvariant()
            $failed = $false
            try { $messages = @(& $sourcePath) }
            catch { $failed = $true; $messages = @($_.Exception.Message) }
            finally { $env:ProgramData = $oldProgramData; $env:COMPUTERNAME = $oldComputer }
            $message = $messages -join "`n"
            if ($script:runCommandMode -eq 'Truncated') { $message = 'truncated output without a marker' }
            if ($script:runCommandMode -eq 'CorruptReceipt' -and $request.operation -eq 'Read') {
                $response = $message.Substring('ARCMONITOR_TRANSFER='.Length) | ConvertFrom-Json
                $bytes = [Convert]::FromBase64String($response.data); $bytes[0] = $bytes[0] -bxor 1
                $response.data = [Convert]::ToBase64String($bytes)
                $message = 'ARCMONITOR_TRANSFER=' + ($response | ConvertTo-Json -Compress)
            }
            Assert ([Text.Encoding]::UTF8.GetByteCount($message) -le 4096) 'Run Command output exceeded its real 4096-byte limit.'
            @{ value = @(@{ code = $(if ($failed) { 'ComponentStatus/StdErr/failed' } else { 'ComponentStatus/StdOut/succeeded' }); message = $message }) }; break
        }
        'rest --method' {
            if ((Get-Argument $a '--url') -eq 'https://graph.microsoft.com/v1.0/me') {
                Assert ((Get-Argument $a '--method') -eq 'get' -and
                    (Get-Argument $a '--resource') -eq 'https://graph.microsoft.com/') 'User lookup must request a Graph token in the selected subscription context.'
                if ($script:graphFails) { $global:LASTEXITCODE = 1; return '' }
                @{ id = '33333333-3333-3333-3333-333333333333' }; break
            }
            @{ value = @(
                @{ name = 'bundles'; properties = @{ publicAccess = $(if ($script:publicContainer) { 'Blob' } else { 'None' }) } },
                @{ name = 'receipts'; properties = @{ publicAccess = 'None' } }
            ) }; break
        }
        'storage blob' {
            Assert ((Get-Argument $a '--auth-mode') -ceq 'login') 'Blob operation did not use Entra login.'
            Assert (-not @($a | Where-Object { $_ -match '(?i)sas|account-key|connection-string' }).Count) 'Credential-based storage operation.'
            $key = (Get-Argument $a '--container-name') + '/' + (Get-Argument $a '--name')
            switch ($a[2]) {
                exists {
                    if ($script:failExists) { $global:LASTEXITCODE = 1; return '' }
                    @{ exists = $script:blobs.ContainsKey($key) }; break
                }
                upload {
                    if ((Get-Argument $a '--overwrite') -eq 'false' -and $script:blobs.ContainsKey($key)) { throw 'Immutable blob overwrite attempted.' }
                    $script:blobs[$key] = [IO.File]::ReadAllBytes((Get-Argument $a '--file'))
                    return '{}'
                }
                download {
                    Assert ($script:blobs.ContainsKey($key)) 'Download without existence check.'
                    $path = Get-Argument $a '--file'
                    Assert (-not (Test-Path -LiteralPath $path)) 'Download overwrote an existing file.'
                    [IO.File]::WriteAllBytes($path, $script:blobs[$key])
                    return '{}'
                }
                default { throw 'Unexpected blob operation.' }
            }
            break
        }
        default { throw "Unexpected Azure command: $($a -join ' ')" }
    }
    return ($result | ConvertTo-Json -Depth 30 -Compress)
}
function New-TestReceipt([int]$Checkpoint = 6) {
    return [pscustomobject]@{
        checkpoint = $Checkpoint; status = 'Completed'; bundleId = $plan.bundleId
        requestId = $plan.requests."$Checkpoint"; hostName = $plan.hostName
        selectionRevision = $plan.selectionRevision; machines = @(Get-PhaseTwoMachines $plan)
        completedUtc = [datetime]::UtcNow.ToString('o'); parts = @{ SQL = [datetime]::UtcNow.ToString('o') }
    }
}
try {
    foreach ($relative in @(Get-BundleTransferFiles | Where-Object { $_ -ne 'plan.json' })) {
        $path = Get-BundleTransferPath $bundle $relative
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        [IO.File]::WriteAllText($path, "# offline source $relative`n", (New-Object Text.UTF8Encoding($false)))
    }
    Write-DeploymentJson (Join-Path $bundle 'plan.json') $plan
    Write-DeploymentJson (Join-Path $bundle 'results\6.json') @{ secret = 'never publish this result' }
    Write-DeploymentJson (Join-Path $bundle 'credentials.json') @{ password = 'never publish' }
    Test 'subscription and tenant checked before transfer' {
        Assert-BundleTransferLogin $plan
        $script:wrongTenant = $true
        try { Assert-Throws { Assert-BundleTransferLogin $plan } 'subscription/tenant' }
        finally { $script:wrongTenant = $false }
    }
    Test 'user discovery uses scoped Graph REST and errors stop before provisioning' {
        $before = $script:calls.Count
        Assert-Throws { Initialize-BundleTransferStorage $plan 'unused.bicep' $settingsPath } 'not approved'
        $lookup = @($script:calls | Select-Object -Skip $before | Where-Object { $_ -match 'graph.microsoft.com/v1.0/me' })
        Assert ($lookup.Count -eq 1 -and $lookup[0] -like 'rest --method get*') 'Initializer used an unsupported signed-in-user command.'
        $deploymentsBefore = $script:deployments
        $script:graphFails = $true
        try {
            Assert-Throws { Initialize-BundleTransferStorage $plan 'unused.bicep' $settingsPath } 'Azure CLI failed'
            Assert ($script:deployments -eq $deploymentsBefore -and -not (Test-Path -LiteralPath $settingsPath)) 'Failed user discovery provisioned resources or saved settings.'
        }
        finally { $script:graphFails = $false }
    }
    Test 'typed approval required before provisioning' {
        Assert-Throws { Initialize-BundleTransferStorage $plan 'offline.bicep' $settingsPath } 'not approved'
        Assert ($script:deployments -eq 0 -and -not (Test-Path $settingsPath)) 'Unapproved provisioning saved settings.'
    }
    Test 'global account collisions never adopted' {
        $script:approval = "CREATE $accountName"; $script:available = $false
        try { Assert-Throws { Initialize-BundleTransferStorage $plan 'offline.bicep' $settingsPath } 'already taken' }
        finally { $script:available = $true }
        Assert ($script:deployments -eq 0) 'Collision deployed.'
    }
    Test 'unsafe or unowned existing storage is never overwritten' {
        $script:accounts = @($script:account)
        $script:account.allowSharedKeyAccess = $true
        Assert-Throws { Initialize-BundleTransferStorage $plan 'offline.bicep' $settingsPath } 'unsafe'
        Assert ($script:deployments -eq 0) 'Unsafe key-enabled storage deployed.'
        $script:account.allowSharedKeyAccess = $false
        $script:account.tags.bundleTransfer = 'other'
        Assert-Throws { Initialize-BundleTransferStorage $plan 'offline.bicep' $settingsPath } 'collision'
        Assert ($script:deployments -eq 0) 'Unowned storage deployed.'
        $script:account.tags.bundleTransfer = 'v1'
        $script:publicContainer = $true
        try { Assert-Throws { Initialize-BundleTransferStorage $plan 'offline.bicep' $settingsPath } 'public containers' }
        finally { $script:publicContainer = $false; $script:accounts = @() }
        Assert ($script:deployments -eq 0) 'Unsafe storage deployed.'
    }
    Test 'approved provisioning saves only scoped non-secret settings after verification' {
        $settings = Initialize-BundleTransferStorage $plan 'offline.bicep' $settingsPath
        Assert ($script:deployments -eq 1 -and $settings.accountName -ceq $accountName) 'Provisioning failed.'
        Assert ((Get-Content $settingsPath -Raw) -notmatch '(?i)token|sas|password|key') 'Secret settings saved.'
    }
    Test 'publish is allowlisted, immutable, versioned and repeatable' {
        $script:published = Publish-BundleTransfer $plan 6 $bundle $accountName $work
        $script:prefix = "$($script:published.version)/$($script:published.manifestHash)"
        Assert ($script:published.version -match "$($plan.bundleId)/$($plan.requests.'6')/6/$($plan.selectionRevision)") 'Version lost identity.'
        Assert (-not @($script:blobs.Keys | Where-Object { $_ -match 'results|credentials' }).Count) 'Private files published.'
        $again = Publish-BundleTransfer $plan 6 $bundle $accountName $work
        Assert ($again.manifestHash -ceq $script:published.manifestHash) 'Identical publication changed pin.'
        $key = "bundles/$script:prefix/shared/Common.ps1"
        $original = $script:blobs[$key]
        $script:blobs[$key] = [Text.Encoding]::UTF8.GetBytes('tampered')
        try { Assert-Throws { Publish-BundleTransfer $plan 6 $bundle $accountName $work } 'Immutable published blob differs' }
        finally { $script:blobs[$key] = $original }
    }
    Test 'workload mode survives transfer validation without allowing unknown modes' {
        $candidate = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        foreach ($mode in 'Full', 'CpuOnly') {
            $candidate | Add-Member -NotePropertyName workloadMode -NotePropertyValue $mode -Force
            Assert-BundleTransferPlan $candidate 6
            $snapshot = $candidate | ConvertTo-Json -Depth 20 | ConvertFrom-Json
            Assert ((Get-PhaseTwoWorkloadMode $snapshot) -eq $mode) 'Transfer plan lost the workload mode.'
        }
        $candidate.workloadMode = 'Unknown'
        Assert-Throws { Assert-BundleTransferPlan $candidate 6 } 'Invalid workload mode'
    }
    Test 'unexpected plan fields cannot leak in publications' {
        $bad = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $bad | Add-Member password 'secret'
        Assert-Throws { Assert-BundleTransferPlan $bad 6 } 'non-allowlisted'
    }
    Test 'real coordinator Arc verification field accepts only the three known states' {
        $candidate = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        foreach ($state in 'NotVerified', 'Skipped', 'Verified') {
            $candidate.arcRunCommandVerification = $state
            Assert-BundleTransferPlan $candidate 6
        }
        foreach ($state in 'Other', 'verified', '', $null, 1) {
            $candidate.arcRunCommandVerification = $state
            Assert-Throws { Assert-BundleTransferPlan $candidate 6 } 'arcRunCommandVerification'
        }
    }
    Test 'checkpoint eight and ten accept real ISO and PowerShell seven date-valued plan timestamps' {
        $candidate = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $candidate.requests | Add-Member '10' ('f' * 32)
        $candidate.arcRunCommandVerification = 'Verified'
        $candidate.arcVerifiedUtc = [datetime]::UtcNow.AddMinutes(-15).ToString('o')
        $candidate.monitoringVerifiedUtc = [datetime]::UtcNow.AddMinutes(-5).ToString('o')
        foreach ($checkpoint in 8, 10) {
            Assert-BundleTransferPlan $candidate $checkpoint
            $encoded = New-BundleTransferPublication $candidate $checkpoint $accountName $script:published.manifestHash
            $decoded = ConvertFrom-BundleTransferPublication $encoded
            Assert ($decoded.plan.arcVerifiedUtc -and $decoded.plan.monitoringVerifiedUtc -and $decoded.plan.arcRunCommandVerification -ceq 'Verified') 'Real plan timestamps or Arc verification were lost.'
        }
        $candidate.arcVerifiedUtc = [datetime]::UtcNow.AddMinutes(-15)
        $candidate.monitoringVerifiedUtc = [datetime]::UtcNow.AddMinutes(-5)
        foreach ($checkpoint in 8, 10) {
            Assert-BundleTransferPlan $candidate $checkpoint
            $encoded = New-BundleTransferPublication $candidate $checkpoint $accountName $script:published.manifestHash
            ConvertFrom-BundleTransferPublication $encoded | Out-Null
        }
        $candidate.arcVerifiedUtc = [datetimeoffset]::UtcNow.AddMinutes(-15)
        $candidate.monitoringVerifiedUtc = [datetimeoffset]::UtcNow.AddMinutes(-5)
        Assert-BundleTransferPlan $candidate 10
        $candidate.monitoringVerifiedUtc = 'not-a-timestamp'
        Assert-Throws { Assert-BundleTransferPlan $candidate 10 } 'Invalid non-secret plan timestamp'
    }
    Test 'publication descriptor contains exact validated plan snapshot and pin' {
        $descriptor = ConvertFrom-BundleTransferPublication $script:published.publication
        Assert ($descriptor.accountName -ceq $accountName -and $descriptor.manifestHash -ceq $script:published.manifestHash -and $descriptor.checkpoint -eq 6) 'Descriptor lost account, pin or checkpoint.'
        Assert (($descriptor.plan | ConvertTo-Json -Depth 30 -Compress) -ceq ($plan | ConvertTo-Json -Depth 30 -Compress)) 'Descriptor changed exact plan snapshot.'
        Assert ($script:published.downloadCommand -ceq ('$bundle = .\Sync-DeploymentBundle.ps1 -Mode Download -Publication ' + "'$($script:published.publication)'")) 'Download command was not exact and pasteable.'
        Assert-Throws { ConvertFrom-BundleTransferPublication 'not base64' } 'bounded base64'
        Assert-Throws { ConvertFrom-BundleTransferPublication 'a' } 'not valid base64'
        Assert-Throws { ConvertFrom-BundleTransferPublication ('a' * 131073) } 'bounded base64'
        foreach ($kind in 'schema', 'checkpoint', 'account', 'pin', 'version', 'plan', 'extra') {
            $bad = ConvertFrom-BundleTransferPublication $script:published.publication
            switch ($kind) {
                schema { $bad.schemaVersion = 2 }
                checkpoint { $bad.checkpoint = 9 }
                account { $bad.accountName = '../unsafe' }
                pin { $bad.manifestHash = 'invalid' }
                version { $bad.version = 'wrong-version' }
                plan { $bad.plan.arcRunCommandVerification = 'unsafe' }
                extra { $bad | Add-Member password 'not allowed' }
            }
            $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($bad | ConvertTo-Json -Depth 30 -Compress)))
            Assert-Throws { ConvertFrom-BundleTransferPublication $encoded } 'Invalid|differs|non-allowlisted'
        }
    }
    Test 'legacy plans retain the full original machine set and distinct namespace' {
        $legacy = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $legacy.PSObject.Properties.Remove('guests')
        $legacy.PSObject.Properties.Remove('selectionRevision')
        Assert-BundleTransferPlan $legacy 6
        Assert ((Get-BundleTransferVersion $legacy 6).EndsWith('/legacy')) 'Legacy plan lost separate namespace.'
        Assert (@(Get-PhaseTwoMachines $legacy).Count -eq 6) 'Legacy plan participant set changed.'
    }
    Test 'fresh download retains binding and never overwrites live results' {
        $script:hostBundle = Download-BundleTransfer $plan 6 $accountName $script:published.manifestHash $downloads
        $again = Download-BundleTransfer $plan 6 $accountName $script:published.manifestHash $downloads
        Assert ($script:hostBundle -cne $again) 'Reused live bundle directory.'
        Assert (-not (Test-Path (Join-Path $script:hostBundle 'results'))) 'Downloaded live results.'
        Assert (Test-Path (Join-Path $script:hostBundle 'transfer.json')) 'Lost download binding.'
    }
    Test 'existence errors and missing blobs propagate without download' {
        $before = @($script:calls | Where-Object { $_ -like 'storage blob download*' }).Count
        $script:failExists = $true
        try { Assert-Throws { Download-BundleTransfer $plan 6 $accountName $script:published.manifestHash $downloads } 'Azure CLI failed' }
        finally { $script:failExists = $false }
        Assert-Throws { Receive-BundleTransferBlob $plan $accountName receipts 'missing' (Join-Path $fixture 'missing') } 'not available yet'
        Assert (@($script:calls | Where-Object { $_ -like 'storage blob download*' }).Count -eq $before) 'Downloaded after failed existence check.'
        $absent = Receive-BundleTransferReceipt $plan 6 $bundle $accountName $script:published.manifestHash $work -AllowMissing
        Assert ($absent.status -ceq 'NotAvailable') 'Missing receipt did not return explicit NotAvailable status.'
        $script:failExists = $true
        try { Assert-Throws { Receive-BundleTransferReceipt $plan 6 $bundle $accountName $script:published.manifestHash $work -AllowMissing } 'Azure CLI failed' }
        finally { $script:failExists = $false }
    }
    Test 'manifest pin, traversal, duplicates and tampered files rejected' {
        Assert-Throws { Download-BundleTransfer $plan 6 $accountName ('0' * 64) $downloads } 'not available'
        $key = "bundles/$script:prefix/manifest.json"
        $manifest = [Text.Encoding]::UTF8.GetString($script:blobs[$key]) | ConvertFrom-Json
        $originalPath = $manifest.files[0].path
        $manifest.files[0].path = '../results/6.json'
        Assert-Throws { Assert-BundleTransferManifest $manifest $plan 6 } 'manifest entry'
        $manifest.files[0].path = $originalPath
        $manifest.files[1].path = $manifest.files[0].path
        Assert-Throws { Assert-BundleTransferManifest $manifest $plan 6 } 'manifest entry'
        $original = $script:blobs[$key]
        $script:blobs[$key] = [Text.Encoding]::UTF8.GetBytes('{}')
        try { Assert-Throws { Download-BundleTransfer $plan 6 $accountName $script:published.manifestHash $downloads } 'Pinned manifest hash mismatch' }
        finally { $script:blobs[$key] = $original }
        $key = "bundles/$script:prefix/shared/Common.ps1"
        $original = $script:blobs[$key]
        $script:blobs[$key] = [Text.Encoding]::UTF8.GetBytes('tampered source')
        try { Assert-Throws { Download-BundleTransfer $plan 6 $accountName $script:published.manifestHash $downloads } 'consistency check' }
        finally { $script:blobs[$key] = $original }
    }
    Test 'upload exact receipt and atomic receive preserve last good result on invalid data' {
        $receiptPath = Join-Path $script:hostBundle 'results\6.json'
        Write-DeploymentJson $receiptPath (New-TestReceipt)
        Send-BundleTransferReceipt $plan 6 $script:hostBundle $accountName $script:published.manifestHash $work | Out-Null
        $accepted = Receive-BundleTransferReceipt $plan 6 $bundle $accountName $script:published.manifestHash $work
        Assert ((Get-Content $accepted -Raw | ConvertFrom-Json).status -ceq 'Completed') 'Good receipt not promoted.'
        $goodHash = Get-BundleTransferHash $accepted
        $key = "receipts/$script:prefix/receipt.json"
        $good = $script:blobs[$key]
        foreach ($kind in 'selection', 'request', 'machines', 'stale', 'failed', 'pin') {
            $envelope = [Text.Encoding]::UTF8.GetString($good) | ConvertFrom-Json
            switch ($kind) {
                selection { $envelope.receipt.selectionRevision = 'd' * 32 }
                request { $envelope.receipt.requestId = 'd' * 32 }
                machines { $envelope.receipt.machines = @('vm-demo') }
                stale { $envelope.receipt.completedUtc = [datetime]::UtcNow.AddDays(-2).ToString('o') }
                failed { $envelope.receipt.status = 'Failed' }
                pin { $envelope.manifestHash = '0' * 64 }
            }
            $script:blobs[$key] = [Text.Encoding]::UTF8.GetBytes(($envelope | ConvertTo-Json -Depth 30))
            Assert-Throws { Receive-BundleTransferReceipt $plan 6 $bundle $accountName $script:published.manifestHash $work } 'differs|stale|not Completed|does not match'
            Assert ((Get-BundleTransferHash $accepted) -ceq $goodHash) "Bad $kind receipt replaced last good result."
        }
        $script:blobs[$key] = $good
    }
    Test 'Failed and AwaitingWorkloads upload without success-shaped fallback' {
        foreach ($status in 'Failed', 'AwaitingWorkloads') {
            $receipt = New-TestReceipt; $receipt.status = $status; $receipt.completedUtc = $null
            Write-DeploymentJson (Join-Path $script:hostBundle 'results\6.json') $receipt
            $uploaded = Send-BundleTransferReceipt $plan 6 $script:hostBundle $accountName $script:published.manifestHash $work
            Assert ($uploaded -ceq $status) 'Upload changed receipt status.'
            Assert-Throws { Receive-BundleTransferReceipt $plan 6 $bundle $accountName $script:published.manifestHash $work } 'not Completed'
        }
        $receipt = New-TestReceipt; $receipt.status = 'InProgress'
        Assert-Throws { Assert-BundleTransferReceipt $receipt $plan 6 -AllowFailure } 'not Completed'
        $receipt = New-TestReceipt; $receipt.requestId = 'd' * 32
        Write-DeploymentJson (Join-Path $script:hostBundle 'results\6.json') $receipt
        Assert-Throws { Send-BundleTransferReceipt $plan 6 $script:hostBundle $accountName $script:published.manifestHash $work } 'identity'
    }
    Test 'checkpoint eight requires only the selected workload receipts' {
        $receipt = New-TestReceipt 8
        Assert-BundleTransferReceipt $receipt $plan 8
        $receipt.parts = @{}
        Assert-Throws { Assert-BundleTransferReceipt $receipt $plan 8 } 'SQL'
    }
    Test 'changed plan content produces distinct pinned versions without overwriting prior inputs' {
        $changed = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $changed.arcVerifiedUtc = [datetime]::UtcNow.ToString('o')
        Write-DeploymentJson (Join-Path $bundle 'plan.json') $changed
        try {
            $newPin = Publish-BundleTransfer $changed 6 $bundle $accountName $work
            Assert ($newPin.version -ceq $script:published.version -and $newPin.manifestHash -cne $script:published.manifestHash) 'Content revision reused immutable input pin.'
            Assert ($script:blobs.ContainsKey("bundles/$script:prefix/manifest.json")) 'Old publication disappeared.'
        }
        finally { Write-DeploymentJson (Join-Path $bundle 'plan.json') $plan }
    }
    Test 'fresh checkpoint seven carries only matching checkpoint six receipts' {
        $next = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $next.requests | Add-Member '7' ('f' * 32)
        $next.arcVerifiedUtc = [datetime]::UtcNow.ToString('o')
        Write-DeploymentJson (Join-Path $script:hostBundle 'results\6.json') (New-TestReceipt)
        Write-DeploymentJson (Join-Path $bundle 'plan.json') $next
        try {
            $pin = Publish-BundleTransfer $next 7 $bundle $accountName $work
            Assert ((ConvertFrom-BundleTransferPublication $pin.publication).checkpoint -eq 7) 'Descriptor omitted non-default checkpoint.'
            Assert ($pin.downloadCommand.EndsWith('-PreviousBundlePath $bundle')) 'Checkpoint seven command lost result continuity.'
            Assert-Throws { Download-BundleTransfer $next 7 $accountName $pin.manifestHash $downloads } 'PreviousBundlePath'
            $continued = Download-BundleTransfer $next 7 $accountName $pin.manifestHash $downloads $script:hostBundle
            $prior = Get-Content -LiteralPath (Join-Path $continued 'results\6.json') -Raw | ConvertFrom-Json
            Assert-BundleTransferReceipt $prior $next 6
            Assert (-not (Test-Path -LiteralPath (Join-Path $continued 'results\7.json'))) 'Copied unrelated current receipt.'
            $prior.requestId = 'd' * 32
            Write-DeploymentJson (Join-Path $script:hostBundle 'results\6.json') $prior
            Assert-Throws { Download-BundleTransfer $next 7 $accountName $pin.manifestHash $downloads $script:hostBundle } 'identity'
        }
        finally {
            Write-DeploymentJson (Join-Path $bundle 'plan.json') $plan
            Write-DeploymentJson (Join-Path $script:hostBundle 'results\6.json') (New-TestReceipt)
        }
    }
    Test 'fresh checkpoint eight retains matching partial workload progress only' {
        $partial = New-TestReceipt 8
        $partial.status = 'AwaitingWorkloads'; $partial.completedUtc = $null
        Write-DeploymentJson (Join-Path $script:hostBundle 'results\8.json') $partial
        $pin = Publish-BundleTransfer $plan 8 $bundle $accountName $work
        $continued = Download-BundleTransfer $plan 8 $accountName $pin.manifestHash $downloads $script:hostBundle
        $copied = Get-Content -LiteralPath (Join-Path $continued 'results\8.json') -Raw | ConvertFrom-Json
        Assert ($copied.status -ceq 'AwaitingWorkloads' -and $copied.parts.SQL) 'Lost exact partial workload state.'
        $partial.parts.SQL = [datetime]::UtcNow.AddDays(1).ToString('o')
        Write-DeploymentJson (Join-Path $script:hostBundle 'results\8.json') $partial
        Assert-Throws { Download-BundleTransfer $plan 8 $accountName $pin.manifestHash $downloads $script:hostBundle } 'future-dated'
    }
    Test 'unrelated stale receipts never block checkpoint eight or ten downloads' {
        $stale = New-TestReceipt
        $stale.completedUtc = [datetime]::UtcNow.AddDays(-2).ToString('o')
        Write-DeploymentJson (Join-Path $script:hostBundle 'results\6.json') $stale
        $partial = New-TestReceipt 8
        $partial.status = 'AwaitingWorkloads'; $partial.completedUtc = $null
        Write-DeploymentJson (Join-Path $script:hostBundle 'results\8.json') $partial
        $pin = Publish-BundleTransfer $plan 8 $bundle $accountName $work
        $continued = Download-BundleTransfer $plan 8 $accountName $pin.manifestHash $downloads $script:hostBundle
        Assert (-not (Test-Path -LiteralPath (Join-Path $continued 'results\6.json'))) 'Unneeded checkpoint six receipt was carried.'
        Assert (Test-Path -LiteralPath (Join-Path $continued 'results\8.json')) 'Matching checkpoint eight progress was not carried.'
        $next = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $next.requests | Add-Member '10' ('f' * 32)
        $next.arcVerifiedUtc = [datetime]::UtcNow.ToString('o')
        $next.monitoringVerifiedUtc = [datetime]::UtcNow.ToString('o')
        $next.arcRunCommandVerification = 'Verified'
        Write-DeploymentJson (Join-Path $bundle 'plan.json') $next
        try {
            $pin = Publish-BundleTransfer $next 10 $bundle $accountName $work
            Assert ($pin.downloadCommand -notmatch 'PreviousBundlePath') 'Checkpoint ten command needlessly requested old evidence.'
            $continued = Download-BundleTransfer $next 10 $accountName $pin.manifestHash $downloads $script:hostBundle
            Assert (-not (Test-Path -LiteralPath (Join-Path $continued 'results'))) 'Checkpoint ten carried irrelevant old evidence.'
        }
        finally {
            Write-DeploymentJson (Join-Path $bundle 'plan.json') $plan
            Write-DeploymentJson (Join-Path $script:hostBundle 'results\6.json') (New-TestReceipt)
        }
    }
    $runWork = Join-Path $fixture 'run-command'
    Test 'Run Command resumes interrupted chunk uploads and installs only allowlisted bytes without executing them' {
        $source = Join-Path $bundle 'host\PhaseTwoWindows.ps1'
        $random = New-Object byte[] 90000
        (New-Object Random(42)).NextBytes($random)
        [IO.File]::WriteAllBytes($source, $random)
        $script:runCommandMode = 'ChunkFailure'
        try { Assert-Throws { Sync-RunCommandBundleTransfer $plan 6 $bundle $root $runWork } 'Azure CLI failed' }
        finally { $script:runCommandMode = '' }
        $partial = Get-Content (Join-Path $runWork '6-run-command.json') -Raw | ConvertFrom-Json
        Assert (-not $partial.ready -and $partial.request.chunks -gt 1) 'Interrupted upload was accepted or not chunked.'
        $script:runTransfer = Sync-RunCommandBundleTransfer $plan 6 $bundle $root $runWork
        $ready = Get-Content (Join-Path $runWork '6-run-command.json') -Raw | ConvertFrom-Json
        Assert ($ready.ready -and $ready.request.transferId -ceq $partial.request.transferId) 'Retry did not resume the pinned upload.'
        Assert ($script:runTransfer.status -ceq 'NotAvailable') 'Installing files was mistaken for completed host work.'
        Assert ((Get-BundleTransferHash (Join-Path $script:runTransfer.bundlePath 'host\PhaseTwoWindows.ps1')) -ceq (Get-BundleTransferHash $source)) 'Uploaded source bytes changed.'
        Assert (-not (Test-Path (Join-Path $script:runTransfer.bundlePath 'credentials.json'))) 'Credential file was transferred.'
        Assert (-not (Test-Path (Join-Path $script:runTransfer.bundlePath 'results\6.json'))) 'Current receipt was published with code.'
        $before = $script:runCommandRequests.Count
        $again = Sync-RunCommandBundleTransfer $plan 6 $bundle $root $runWork
        Assert ($again.status -ceq 'NotAvailable' -and $again.bundlePath -ceq $script:runTransfer.bundlePath) 'Waiting created a new host folder.'
        Assert (($script:runCommandRequests | Select-Object -Skip $before).operation -ceq 'Describe') 'Waiting unnecessarily uploaded the bundle again.'
    }
    Test 'Run Command retrieves a receipt larger than the output limit in verified chunks' {
        $receipt = New-TestReceipt
        $receipt | Add-Member details ('nonsecret diagnostic text ' * 500)
        Write-DeploymentJson (Join-Path $script:runTransfer.bundlePath 'results\6.json') $receipt
        $before = $script:runCommandRequests.Count
        $received = Sync-RunCommandBundleTransfer $plan 6 $bundle $root $runWork
        Assert ($received.status -ceq 'Received') 'Completed receipt not imported.'
        Assert ((Get-BundleTransferHash (Join-Path $bundle 'results\6.json')) -ceq
            (Get-BundleTransferHash (Join-Path $script:runTransfer.bundlePath 'results\6.json'))) 'Receipt bytes changed.'
        Assert (@($script:runCommandRequests | Select-Object -Skip $before | Where-Object operation -ceq 'Read').Count -gt 2) 'Large receipt was not chunked.'
    }
    Test 'Checkpoint ten SQL samples and new asset survive existing Blob and Run Command transfers' {
        $next = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $next.requests | Add-Member '10' ('f' * 32)
        $assetPath = Join-Path $bundle 'host\assets\Measure-LabSqlLatency.ps1'
        $originalAsset = [IO.File]::ReadAllBytes($assetPath)
        Copy-Item -LiteralPath (Join-Path $root 'assets\Measure-LabSqlLatency.ps1') -Destination $assetPath -Force
        Write-DeploymentJson (Join-Path $bundle 'plan.json') $next
        try {
            $pin = Publish-BundleTransfer $next 10 $bundle $accountName $work
            $hostTen = Download-BundleTransfer $next 10 $accountName $pin.manifestHash $downloads
            Assert ((Get-BundleTransferHash (Join-Path $hostTen 'host\assets\Measure-LabSqlLatency.ps1')) -ceq
                (Get-BundleTransferHash $assetPath)) 'New measurement asset omitted or changed by Blob packaging.'
            $receipt = New-TestReceipt
            $receipt.checkpoint = 10; $receipt.requestId = $next.requests.'10'
            $receipt | Add-Member seconds 60
            $receipt | Add-Member startedUtc ([datetime]::UtcNow.ToString('o'))
            $samples = @()
            foreach ($phase in 'Baseline','Contention','Recovery') {
                foreach ($i in 1..20) {
                    $samples += [pscustomobject]@{
                        phase = $phase; timestampUtc = [datetime]::UtcNow.ToString('o')
                        completedUtc = [datetime]::UtcNow.ToString('o'); elapsedMs = 12.345
                        timeoutSeconds = 5; status = 'Completed'; error = $null
                    }
                }
            }
            $receipt | Add-Member sqlLatency ([pscustomobject]@{
                synthetic = $true; database = 'OrdersDemo'; warmupCount = 2; samples = $samples
                errors = @(); comparison = 'No material increase observed.'
                summaries = @([pscustomobject]@{ phase = 'Baseline'; count = 20; meanMs = 12.345; medianMs = 12.345; p95Ms = 12.345 })
            })
            $remoteReceipt = Join-Path $hostTen 'results\10.json'
            Write-DeploymentJson $remoteReceipt $receipt
            Send-BundleTransferReceipt $next 10 $hostTen $accountName $pin.manifestHash $work | Out-Null
            $received = Receive-BundleTransferReceipt $next 10 $bundle $accountName $pin.manifestHash $work
            Assert ((Get-BundleTransferHash $received) -ceq (Get-BundleTransferHash $remoteReceipt)) 'Blob receipt dropped structured SQL results.'
            $runTen = Sync-RunCommandBundleTransfer $next 10 $bundle $root $runWork
            Assert ((Get-BundleTransferHash (Join-Path $runTen.bundlePath 'host\assets\Measure-LabSqlLatency.ps1')) -ceq
                (Get-BundleTransferHash $assetPath)) 'Run Command omitted the measurement asset.'
            Write-DeploymentJson (Join-Path $runTen.bundlePath 'results\10.json') $receipt
            $before = $script:runCommandRequests.Count
            $received = Sync-RunCommandBundleTransfer $next 10 $bundle $root $runWork
            $localReceipt = Join-Path $bundle 'results\10.json'
            Assert ($received.status -ceq 'Received' -and (Get-BundleTransferHash $localReceipt) -ceq (Get-BundleTransferHash $remoteReceipt)) 'Run Command changed measured receipt bytes.'
            Assert (@($script:runCommandRequests | Select-Object -Skip $before | Where-Object operation -ceq 'Read').Count -gt 2) 'Measured receipt did not exercise bounded chunk collection.'
            $decoded = Get-Content $localReceipt -Raw | ConvertFrom-Json
            Assert ($decoded.sqlLatency.samples.Count -eq 60 -and $decoded.sqlLatency.summaries[0].medianMs -eq 12.345) 'SQL sample shape did not survive result decoding.'
        }
        finally {
            Write-DeploymentJson (Join-Path $bundle 'plan.json') $plan
            [IO.File]::WriteAllBytes($assetPath, $originalAsset)
        }
    }
    Test 'Run Command errors and invalid receipts preserve the last good local result' {
        $destination = Join-Path $bundle 'results\6.json'
        $remote = Join-Path $script:runTransfer.bundlePath 'results\6.json'
        $lastGood = Get-BundleTransferHash $destination
        foreach ($kind in 'selection', 'request', 'machines', 'stale', 'failed', 'partial', 'json') {
            $receipt = New-TestReceipt
            switch ($kind) {
                selection { $receipt.selectionRevision = 'd' * 32 }
                request { $receipt.requestId = 'd' * 32 }
                machines { $receipt.machines = @('vm-demo') }
                stale { $receipt.completedUtc = [datetime]::UtcNow.AddDays(-2).ToString('o') }
                failed { $receipt.status = 'Failed' }
                partial { $receipt.status = 'AwaitingWorkloads' }
            }
            Write-DeploymentJson $remote $receipt
            if ($kind -eq 'json') { [IO.File]::WriteAllText($remote, '{invalid json') }
            Assert-Throws { Sync-RunCommandBundleTransfer $plan 6 $bundle $root $runWork } 'differs|stale|not Completed|Invalid|primitive'
            Assert ((Get-BundleTransferHash $destination) -ceq $lastGood) "Invalid $kind receipt replaced last-good receipt."
        }
        Write-DeploymentJson $remote (New-TestReceipt)
        foreach ($mode in 'Native', 'Truncated', 'CorruptReceipt') {
            $script:runCommandMode = $mode
            try { Assert-Throws { Sync-RunCommandBundleTransfer $plan 6 $bundle $root $runWork } 'Azure CLI failed|malformed|hash mismatch' }
            finally { $script:runCommandMode = '' }
            Assert ((Get-BundleTransferHash $destination) -ceq $lastGood) "$mode replaced last-good receipt."
        }
    }
    Test 'Run Command carries checkpoint six proof to seven and preserves partial eight progress in place' {
        $next = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $next.requests | Add-Member '7' ('f' * 32)
        Write-DeploymentJson (Join-Path $bundle 'results\6.json') (New-TestReceipt)
        Write-DeploymentJson (Join-Path $bundle 'plan.json') $next
        try {
            $seven = Sync-RunCommandBundleTransfer $next 7 $bundle $root $runWork
            $prior = Get-Content (Join-Path $seven.bundlePath 'results\6.json') -Raw | ConvertFrom-Json
            Assert-BundleTransferReceipt $prior $next 6
            Assert (-not (Test-Path (Join-Path $seven.bundlePath 'results\8.json'))) 'Unrelated prior result transferred.'
        }
        finally { Write-DeploymentJson (Join-Path $bundle 'plan.json') $plan }
        $eight = Sync-RunCommandBundleTransfer $plan 8 $bundle $root $runWork
        $partial = New-TestReceipt 8; $partial.status = 'AwaitingWorkloads'
        Write-DeploymentJson (Join-Path $eight.bundlePath 'results\8.json') $partial
        Assert-Throws { Sync-RunCommandBundleTransfer $plan 8 $bundle $root $runWork } 'AwaitingWorkloads'
        $continued = Get-Content (Join-Path $eight.bundlePath 'results\8.json') -Raw | ConvertFrom-Json
        Assert ([bool]$continued.parts.SQL) 'Partial SQL progress was removed.'
        Write-DeploymentJson (Join-Path $eight.bundlePath 'results\8.json') (New-TestReceipt 8)
        Assert ((Sync-RunCommandBundleTransfer $plan 8 $bundle $root $runWork).status -ceq 'Received') 'Retry could not finish workload receipt retrieval.'
    }
    Test 'Run Command refresh uses a fresh host folder and rejects corrupt uploads before installation' {
        $next = $plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        $next.requests.'6' = 'd' * 32
        $next.selectionRevision = 'd' * 32
        Write-DeploymentJson (Join-Path $bundle 'plan.json') $next
        try {
            $fresh = Sync-RunCommandBundleTransfer $next 6 $bundle $root $runWork
            Assert ($fresh.bundlePath -cne $script:runTransfer.bundlePath) 'New request reused a live host folder.'
            Assert (Test-Path (Join-Path $script:runTransfer.bundlePath 'results\6.json')) 'Refresh deleted an old host result.'
            $pin = Get-Content (Join-Path $runWork '6-run-command.json') -Raw | ConvertFrom-Json
            $pin.request.transferId = [guid]::NewGuid().ToString('N')
            $pin.request.operation = 'Chunk'; $pin.request.index = 0
            $packet = New-RunCommandTransferPacket $next 6 $bundle $runWork
            for ($i = 0; $i -lt $pin.request.chunks; $i++) {
                $pin.request.index = $i
                $pin.request.data = $packet.data.Substring($i * 24000, [Math]::Min(24000, $packet.data.Length - $i * 24000))
                if ($i -eq 0) { $pin.request.data = 'AAAA' + $pin.request.data.Substring(4) }
                Invoke-RunCommandTransferRequest $next $pin.request $root $runWork | Out-Null
            }
            $pin.request.operation = 'Commit'; $pin.request.data = ''
            Assert-Throws { Invoke-RunCommandTransferRequest $next $pin.request $root $runWork } 'Upload hash mismatch'
        }
        finally { Write-DeploymentJson (Join-Path $bundle 'plan.json') $plan }
    }
    Test 'public entrypoint uses deployment.json and scoped settings/pins end to end' {
        $runner = Join-Path $fixture 'r'
        New-Item -ItemType Directory -Path (Join-Path $runner 'shared') -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $root 'Sync-DeploymentBundle.ps1') -Destination $runner
        foreach ($file in 'Common.ps1', 'PhaseTwo.ps1', 'BundleTransfer.ps1') {
            Copy-Item -LiteralPath (Join-Path $root "shared\$file") -Destination (Join-Path $runner 'shared')
        }
        Write-DeploymentJson (Join-Path $runner 'deployment.json') @{
            subscriptionId = $plan.subscriptionId; resourceGroup = $plan.resourceGroup
            resourcePrefix = $plan.resourcePrefix; region = $plan.region; hostVmSize = $plan.hostVmSize
        }
        $scope = Join-Path $runner ".local\$($plan.subscriptionId)\$($plan.resourceGroup)\$($plan.resourcePrefix)"
        $phase = Join-Path $scope 'phase-two'
        New-Item -ItemType Directory -Path $phase -Force | Out-Null
        Copy-Item -LiteralPath $bundle -Destination (Join-Path $phase 'bundle') -Recurse
        $entrypoint = Join-Path $runner 'Sync-DeploymentBundle.ps1'
        . $entrypoint -Mode Initialize -ConfigPath (Join-Path $runner 'deployment.json') | Out-Null
        Assert (Test-Path -LiteralPath (Join-Path $scope 'bundle-storage.json')) 'Settings not saved under local scope.'
        $unpublished = . $entrypoint -Mode Receive -AllowMissing -ConfigPath (Join-Path $runner 'deployment.json')
        Assert ($unpublished.status -ceq 'NotPublished') 'First use did not distinguish an absent publication pin.'
        $pin = . $entrypoint -Mode Publish -ConfigPath (Join-Path $runner 'deployment.json')
        $downloaded = . $entrypoint -Mode Download -Publication $pin.publication -ConfigPath (Join-Path $fixture 'not-present.json') -DestinationRoot (Join-Path $fixture 'entry-downloads')
        Assert (Test-Path -LiteralPath (Join-Path $downloaded 'plan.json')) 'Descriptor download required a copied plan.'
        $alternative = . $entrypoint -Mode Download -PlanPath (Join-Path $phase 'bundle\plan.json') -StorageAccount $accountName -ManifestHash $pin.manifestHash -DestinationRoot (Join-Path $fixture 'entry-downloads')
        Assert ($alternative -cne $downloaded) 'PlanPath alternative no longer creates fresh downloads.'
        Assert-Throws { . $entrypoint -Mode Download -Publication $pin.publication -Checkpoint 7 } 'Checkpoint differs'
        Assert-Throws { . $entrypoint -Mode Download -Publication $pin.publication -StorageAccount 'otheraccount' } 'StorageAccount differs'
        Assert-Throws { . $entrypoint -Mode Download -Publication $pin.publication -ManifestHash ('0' * 64) } 'ManifestHash differs'
        Assert-Throws { . $entrypoint -Mode Download -Publication $pin.publication -PlanPath 'not-read.json' } 'cannot be combined'
        Assert-Throws { . $entrypoint -Mode Upload -Publication $pin.publication } 'only for Download'
        Write-DeploymentJson (Join-Path $downloaded 'results\6.json') (New-TestReceipt)
        . $entrypoint -Mode Upload -PlanPath (Join-Path $downloaded 'plan.json') -StorageAccount $accountName | Out-Null
        $received = . $entrypoint -Mode Receive -PlanPath (Join-Path $phase 'bundle\plan.json')
        Assert ((Get-Content -LiteralPath $received -Raw | ConvertFrom-Json).status -ceq 'Completed') 'Entrypoint receipt not promoted.'
        Assert-Throws { . $entrypoint -Mode Download } 'Host modes require'
    }
    Test 'publication decoding accepts PowerShell seven Int64 checkpoint numbers' {
        & {
            function ConvertFrom-Json {
                param([Parameter(ValueFromPipeline = $true)][string]$InputObject)
                process {
                    $decoded = Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject $InputObject
                    if ($decoded.PSObject.Properties['checkpoint']) { $decoded.checkpoint = [long]$decoded.checkpoint }
                    return $decoded
                }
            }
            $publication = New-BundleTransferPublication $plan 6 $accountName ('a' * 64)
            $decoded = ConvertFrom-BundleTransferPublication $publication
            Assert ($decoded.checkpoint -is [long] -and $decoded.checkpoint -eq 6) 'Int64 checkpoint did not survive publication validation.'
        }
    }
    Test 'named staging directories cleaned after success and failure' {
        Assert (@(Get-ChildItem -LiteralPath $work -Directory).Count -eq 0) 'Work staging directory leaked.'
        Assert (@(Get-ChildItem -LiteralPath $runWork -Directory).Count -eq 0) 'Run Command staging directory leaked.'
        Assert (@(Get-ChildItem -LiteralPath $downloads -Directory | Where-Object Name -like 'transfer-*').Count -eq 0) 'Download staging directory leaked.'
        Assert (@(Get-ChildItem -LiteralPath (Join-Path $bundle 'results') -Filter '*.incoming').Count -eq 0) 'Incoming receipt leaked.'
    }
}
finally { Remove-Item -LiteralPath $fixture -Recurse -Force }
Write-Host "Bundle transfer: $script:passed passed; $script:failed failed."
if ($script:failed) { throw 'Bundle transfer offline tests failed.' }
