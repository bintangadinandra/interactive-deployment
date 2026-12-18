# OFFLINE ONLY. Azure CLI, Bicep, prompts and polling sleeps are mocked.
$ErrorActionPreference = 'Stop'
$sourceRoot = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('hv-win-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture -Force | Out-Null
foreach ($name in 'Start-Deployment.ps1', 'shared', 'checkpoints', 'infra') {
    Copy-Item -LiteralPath (Join-Path $sourceRoot $name) -Destination $fixture -Recurse
}
$originalLocalAppData = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path $fixture 'private-profile'
. "$fixture\shared\Common.ps1"
$global:WindowsGuestTest = @{ passed = 0; failed = 0; secret = 'Offline-Guest-Password-7!' }

function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($failure -and $failure -match $Pattern) "Expected '$Pattern'; received '$failure'."
}
function Read-Host {
    param([string]$Prompt, [switch]$AsSecureString)
    if ($AsSecureString) {
        $global:WindowsGuestTest.passwordPrompts++
        return (ConvertTo-SecureString $global:WindowsGuestTest.secret -AsPlainText -Force)
    }
    Assert ($global:WindowsGuestTest.answers.Count -gt 0) "Unexpected prompt: $Prompt"
    return $global:WindowsGuestTest.answers.Dequeue()
}
function bicep {
    $a = @($args)
    [IO.File]::WriteAllText($a[[Array]::IndexOf($a, '--outfile') + 1], '{"resources":[]}')
    $global:LASTEXITCODE = 0
}
function Start-Sleep {
    param([int]$Seconds)
    $global:WindowsGuestTest.sleeps++
    if ($global:WindowsGuestTest.interruptPoll) { throw 'Offline polling interrupted' }
    $global:WindowsGuestTest.job.instanceView.executionState = 'Succeeded'
}
function az {
    $a = @($args)
    $global:LASTEXITCODE = 0
    $global:WindowsGuestTest.calls.Add(($a -join ' '))
    Assert ($a -contains '--subscription') 'Missing explicit subscription.'
    Assert ($a[[Array]::IndexOf($a, '--subscription') + 1] -eq $global:WindowsGuestTest.configuration.subscriptionId) 'Wrong subscription.'
    Assert (($a -join ' ') -notmatch [regex]::Escape($global:WindowsGuestTest.secret)) 'Password exposed in command arguments.'
    Assert (@($a | Where-Object { $_ -match '&' }).Count -eq 0) 'Shell-sensitive ampersand passed through the Windows Azure CLI launcher.'
    $result = switch ($a[0..1] -join ' ') {
        'account show' { @{ id = $global:WindowsGuestTest.configuration.subscriptionId; state = 'Enabled' }; break }
        'vm show' { $global:WindowsGuestTest.vm; break }
        'vm get-instance-view' {
            $power = if ($global:WindowsGuestTest.stopped) { 'PowerState/deallocated' } else { 'PowerState/running' }
            @{ statuses = @(@{ code = $power }); vmAgent = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }) } }; break
        }
        'rest --method' {
            $url = $a[[Array]::IndexOf($a, '--url') + 1]
            if ($url -like '/subscriptions/*/locations*') { @(@{ name = 'southeastasia' }); break }
            if ($url -like '*/runCommands?api-version=*') {
                $listed = @($global:WindowsGuestTest.otherCommands)
                if ($global:WindowsGuestTest.exists) { $listed += @{ id = $global:WindowsGuestTest.commandId } }
                $listed
                break
            }
            if ($url -like '*/runCommands/other-command') {
                @{ executionState = $global:WindowsGuestTest.otherExecution; provisioningState = 'Succeeded' }
                break
            }
            Assert ($url -eq $global:WindowsGuestTest.commandId) "Unexpected REST URL: $url"
            $queryIndex = [Array]::IndexOf($a, '--url-parameters')
            Assert ($queryIndex -ge 0 -and $a[$queryIndex + 1] -eq 'api-version=2024-07-01' -and
                $a[$queryIndex + 2] -ceq '$expand=instanceView') 'Instance view and API version must be separate REST query parameters.'
            $global:WindowsGuestTest.job
            break
        }
        'deployment group' {
            Assert ($a[2] -eq 'create') 'Unexpected deployment operation.'
            $path = $a[[Array]::IndexOf($a, '--parameters') + 1].Substring(1)
            $global:WindowsGuestTest.privatePath = $path
            Assert ((Get-Acl -LiteralPath (Split-Path -Parent $path)).AreAccessRulesProtected) 'Guest parameter directory ACL is not protected.'
            $parameters = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            Assert ($parameters.parameters.guestPassword.value -ceq $global:WindowsGuestTest.secret) 'Incorrect protected guest password.'
            Assert ($parameters.parameters.guestName.value -eq $global:WindowsGuestTest.selectedGuest) 'Wrong guest passed to managed template.'
            $global:WindowsGuestTest.job.parameters[0].value = $parameters.parameters.runId.value
            $resultData = $global:WindowsGuestTest.job.instanceView.output.Substring('ARCMONITOR_GUEST_RESULT='.Length) | ConvertFrom-Json
            $resultData.runId = $parameters.parameters.runId.value
            $global:WindowsGuestTest.job.instanceView.output = 'ARCMONITOR_GUEST_RESULT=' + ($resultData | ConvertTo-Json -Compress)
            $global:WindowsGuestTest.exists = $true
            if ($global:WindowsGuestTest.deploymentFails) { $global:LASTEXITCODE = 9 }
            return ''
        }
        default { throw "Unmocked Azure command: $a" }
    }
    return (ConvertTo-Json -InputObject $result -Depth 20 -Compress)
}
function Reset-Mocks {
    $c = [ordered]@{
        subscriptionId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'; resourceGroup = 'rg-offline'
        region = 'southeastasia'; resourcePrefix = 'demo'; hostVmSize = 'Standard_E8s_v6'
    }
    $global:WindowsGuestTest.configuration = $c
    $global:WindowsGuestTest.selectedGuest = 'WIN2022-GUEST'
    $global:WindowsGuestTest.otherCommands = @()
    $global:WindowsGuestTest.otherExecution = 'Succeeded'
    $vmId = '/subscriptions/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/resourceGroups/rg-offline/providers/Microsoft.Compute/virtualMachines/vm-demo'
    $global:WindowsGuestTest.commandId = "$vmId/runCommands/rc-demo-win22"
    $base = Join-Path $fixture '.local\aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\rg-offline\demo'
    $global:WindowsGuestTest.statePath = Join-Path $base 'windows-guest\state.json'
    $global:WindowsGuestTest.hyperVPath = Join-Path $base 'hyperv\state.json'
    if (Test-Path -LiteralPath $global:WindowsGuestTest.statePath) { Remove-Item -LiteralPath $global:WindowsGuestTest.statePath }
    Write-DeploymentJson -Path $global:WindowsGuestTest.hyperVPath -Value @{
        checkpoint = '03-ConfigureHyperV'; status = 'Completed'; configuration = $c
        outputs = @{ vmId = $vmId; switchName = 'VmNAT'; natName = 'LocalNAT'; guestSubnet = '192.168.100.0/24'; vmPath = 'F:\VMs'; isoPath = 'F:\ISO' }
    }
    Write-DeploymentJson -Path (Join-Path $fixture 'deployment.json') -Value $c
    $tags = @{ managedBy = 'interactive-deployment'; labPrefix = 'demo'; Workload = 'ArcMonitor'; Environment = 'Lab' }
    $global:WindowsGuestTest.vm = @{
        id = $vmId; location = 'southeastasia'; tags = $tags; provisioningState = 'Succeeded'
        hardwareProfile = @{ vmSize = 'Standard_E8s_v6' }; securityProfile = @{ securityType = 'Standard' }
        osProfile = @{ computerName = 'vm-demo'; windowsConfiguration = @{ provisionVMAgent = $true } }
    }
    $global:WindowsGuestTest.job = @{
        id = $global:WindowsGuestTest.commandId; location = 'southeastasia'; tags = @{} + $tags
        parameters = @(@{ name = 'RunId'; value = 'old-run' }); provisioningState = 'Succeeded'
        instanceView = @{
            executionState = 'Succeeded'; exitCode = 0
            output = 'ARCMONITOR_GUEST_RESULT=' + (@{
                ok = $true; runId = 'old-run'; hostName = 'vm-demo'; guestName = 'WIN2022-GUEST'; ipv4 = '192.168.100.12'; memoryGB = 8; cpu = 4
            } | ConvertTo-Json -Compress)
        }
    }
    foreach ($flag in 'exists', 'stopped', 'deploymentFails', 'interruptPoll') { $global:WindowsGuestTest[$flag] = $false }
    $global:WindowsGuestTest.passwordPrompts = 0
    $global:WindowsGuestTest.sleeps = 0
    $global:WindowsGuestTest.privatePath = $null
    $global:WindowsGuestTest.calls = New-Object 'System.Collections.Generic.List[string]'
    $global:WindowsGuestTest.answers = New-Object 'System.Collections.Generic.Queue[string]'
}
function Invoke-Checkpoint { & "$fixture\checkpoints\04-WindowsGuest.ps1" -Configuration $global:WindowsGuestTest.configuration -GuestName $global:WindowsGuestTest.selectedGuest }
function Test([string]$Name, [scriptblock]$Action) {
    Reset-Mocks
    try { & $Action; $global:WindowsGuestTest.passed++; Write-Host "PASS $Name" }
    catch { $global:WindowsGuestTest.failed++; Write-Host "FAIL $Name : $($_.Exception.Message)" -ForegroundColor Red }
}
try {
    Test 'Checkpoint 4 dispatches and declining BUILD submits no job or credentials' {
        foreach ($answer in '', '', '', '', '', '') { $global:WindowsGuestTest.answers.Enqueue($answer) }
        & "$fixture\Start-Deployment.ps1" -Checkpoint 4 -ConfigurationPath (Join-Path $fixture 'deployment.json')
        $state = Get-Content -LiteralPath $global:WindowsGuestTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Cancelled' -and $global:WindowsGuestTest.passwordPrompts -eq 0) 'Cancellation requested credentials or reported success.'
        Assert (@($global:WindowsGuestTest.calls | Where-Object { $_ -like 'deployment *' }).Count -eq 0) 'Cancellation submitted deployment.'
    }
    Test 'Missing Hyper-V state and unsafe output paths stop before Azure access' {
        Remove-Item -LiteralPath $global:WindowsGuestTest.hyperVPath
        Assert-Throws { Invoke-Checkpoint } 'state is missing'
        Assert ($global:WindowsGuestTest.calls.Count -eq 0) 'Missing prerequisite contacted Azure.'
        Write-DeploymentJson -Path $global:WindowsGuestTest.hyperVPath -Value @{
            checkpoint = '03-ConfigureHyperV'; status = 'Completed'; configuration = $global:WindowsGuestTest.configuration; outputs = @{ vmId = '/outside' }
        }
        Assert-Throws { Invoke-Checkpoint } 'outputs differ'
    }
    Test 'Guest selector retries invalid input and dispatches the selected SQL OS guest' {
        foreach ($answer in '', '', '', '', 'invalid', 'SQL2019-GUEST', '') { $global:WindowsGuestTest.answers.Enqueue($answer) }
        & "$fixture\Start-Deployment.ps1" -Checkpoint 4 -ConfigurationPath (Join-Path $fixture 'deployment.json')
        $sqlPath = Join-Path (Split-Path -Parent $global:WindowsGuestTest.statePath) 'SQL2019-GUEST\state.json'
        $state = Get-Content -LiteralPath $sqlPath -Raw | ConvertFrom-Json
        Assert ($state.guestName -eq 'SQL2019-GUEST' -and $state.status -eq 'Cancelled') 'Selector did not dispatch the chosen guest.'
        Assert (-not (Test-Path -LiteralPath $global:WindowsGuestTest.statePath)) 'SQL selection wrote WIN2022 state.'
    }
    Test 'Stopped host or security drift cannot start a managed build' {
        $global:WindowsGuestTest.stopped = $true
        Assert-Throws { Invoke-Checkpoint } 'running with a ready'
        $global:WindowsGuestTest.stopped = $false
        $global:WindowsGuestTest.vm.securityProfile.securityType = 'TrustedLaunch'
        Assert-Throws { Invoke-Checkpoint } 'configuration or ownership differs'
        Assert ($global:WindowsGuestTest.passwordPrompts -eq 0) 'Unready host requested a password.'
    }
    Test 'Fresh managed execution records only verified outputs and cleans temporary secrets' {
        $global:WindowsGuestTest.answers.Enqueue('BUILD')
        Invoke-Checkpoint
        $text = Get-Content -LiteralPath $global:WindowsGuestTest.statePath -Raw
        $state = $text | ConvertFrom-Json
        Assert ($state.status -eq 'Completed' -and $state.outputs.guestName -eq 'WIN2022-GUEST') 'Verified guest output was not persisted.'
        Assert ($text -notmatch [regex]::Escape($global:WindowsGuestTest.secret)) 'Password leaked into state.'
        Assert (-not (Test-Path -LiteralPath $global:WindowsGuestTest.privatePath)) 'Protected parameter file was not cleaned.'
    }
    Test 'Additional Windows guests isolate state and managed jobs while preserving existing WIN2022 completion' {
        $win22Path = $global:WindowsGuestTest.statePath
        $win22State = '{"checkpoint":"04-WindowsGuest","status":"Completed","guestName":"WIN2022-GUEST"}'
        [IO.Directory]::CreateDirectory((Split-Path -Parent $win22Path)) | Out-Null
        [IO.File]::WriteAllText($win22Path, $win22State)
        $cases = @(
            @{ name = 'WIN2025-GUEST-01'; suffix = 'win25'; ip = '192.168.100.13'; memory = 8 }
            @{ name = 'WIN2019-GUEST'; suffix = 'win19'; ip = '192.168.100.11'; memory = 8 }
            @{ name = 'SQL2019-GUEST'; suffix = 'sql19'; ip = '192.168.100.15'; memory = 12 }
        )
        $baseCommand = $global:WindowsGuestTest.commandId -replace '/rc-demo-win22$', ''
        foreach ($case in $cases) {
            $global:WindowsGuestTest.selectedGuest = $case.name
            $global:WindowsGuestTest.commandId = "$baseCommand/rc-demo-$($case.suffix)"
            $global:WindowsGuestTest.job.id = $global:WindowsGuestTest.commandId
            $global:WindowsGuestTest.job.instanceView.output = 'ARCMONITOR_GUEST_RESULT=' + (@{
                ok = $true; runId = 'old-run'; hostName = 'vm-demo'; guestName = $case.name; ipv4 = $case.ip; memoryGB = $case.memory; cpu = 4
            } | ConvertTo-Json -Compress)
            $global:WindowsGuestTest.exists = $false
            $global:WindowsGuestTest.answers.Enqueue('BUILD')
            Invoke-Checkpoint
            $statePath = Join-Path (Split-Path -Parent $win22Path) "$($case.name)\state.json"
            $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
            Assert ($state.status -eq 'Completed' -and $state.outputs.guestName -eq $case.name) 'Additional guest state not isolated/verified.'
            Assert ((Get-Content -LiteralPath $win22Path -Raw) -ceq $win22State) 'Existing WIN2022 state was modified.'
            Assert (@($global:WindowsGuestTest.calls | Where-Object { $_ -like "deployment group create*--name guest-demo-$($case.suffix) *" }).Count -eq 1) 'Guest-specific deployment name missing.'
        }
    }
    Test 'A different active managed command blocks new guest submission but finished commands do not' {
        $global:WindowsGuestTest.otherCommands = @(@{ id = ($global:WindowsGuestTest.commandId -replace 'rc-demo-win22$', 'other-command') })
        $global:WindowsGuestTest.otherExecution = 'Running'
        Assert-Throws { Invoke-Checkpoint } 'Another managed command is active'
        Assert ($global:WindowsGuestTest.passwordPrompts -eq 0) 'Concurrent build requested credentials.'
        $global:WindowsGuestTest.otherExecution = 'Succeeded'
        $global:WindowsGuestTest.answers.Enqueue('')
        Invoke-Checkpoint
        $state = Get-Content -LiteralPath $global:WindowsGuestTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Cancelled') 'Finished command blocked normal selection.'
    }
    Test 'An active command resumes observation without prompting or redeploying' {
        $global:WindowsGuestTest.exists = $true
        $global:WindowsGuestTest.job.instanceView.executionState = 'Running'
        Invoke-Checkpoint
        $state = Get-Content -LiteralPath $global:WindowsGuestTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Completed' -and $global:WindowsGuestTest.sleeps -eq 1) 'Active command did not poll to completion.'
        Assert ($global:WindowsGuestTest.passwordPrompts -eq 0) 'Resume prompted for credentials.'
        Assert (@($global:WindowsGuestTest.calls | Where-Object { $_ -like 'deployment *' }).Count -eq 0) 'Resume submitted a competing job.'
    }
    Test 'An interrupted observer can harvest its finished execution without rebuilding' {
        $global:WindowsGuestTest.exists = $true
        Write-DeploymentJson -Path $global:WindowsGuestTest.statePath -Value @{ status = 'Running'; runId = 'old-run' }
        Invoke-Checkpoint
        Assert ($global:WindowsGuestTest.passwordPrompts -eq 0) 'Finished-run recovery prompted for credentials.'
        $state = Get-Content -LiteralPath $global:WindowsGuestTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Completed') 'Finished execution was not recovered.'
    }
    Test 'Polling interruption preserves the execution ID for the next run' {
        $global:WindowsGuestTest.exists = $true
        $global:WindowsGuestTest.job.instanceView.executionState = 'Running'
        $global:WindowsGuestTest.interruptPoll = $true
        Assert-Throws { Invoke-Checkpoint } 'Offline polling interrupted'
        $state = Get-Content -LiteralPath $global:WindowsGuestTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Running' -and $state.runId -eq 'old-run') 'Active job was lost after observer interruption.'
    }
    Test 'Unowned managed command cannot be updated or adopted' {
        $global:WindowsGuestTest.exists = $true
        $global:WindowsGuestTest.job.tags.managedBy = 'someone-else'
        Assert-Throws { Invoke-Checkpoint } 'ownership'
        Assert ($global:WindowsGuestTest.passwordPrompts -eq 0) 'Collision requested credentials.'
    }
    Test 'Guest failure and unverified success are never reported as Completed' {
        $global:WindowsGuestTest.exists = $true
        Write-DeploymentJson -Path $global:WindowsGuestTest.statePath -Value @{ status = 'Running'; runId = 'old-run' }
        $global:WindowsGuestTest.job.instanceView.executionState = 'Running'
        $global:WindowsGuestTest.job.instanceView.exitCode = 1
        Assert-Throws { Invoke-Checkpoint } 'exit 1'
        $state = Get-Content -LiteralPath $global:WindowsGuestTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -eq 'Failed') 'Script failure was not persisted.'
        $global:WindowsGuestTest.job.instanceView.executionState = 'Running'
        $global:WindowsGuestTest.job.instanceView.exitCode = 0
        $global:WindowsGuestTest.job.instanceView.output = 'Ping succeeded but no verification result'
        Assert-Throws { Invoke-Checkpoint } 'unique verification result'
    }
    Test 'Deployment transport failure cleans secrets and never marks completion' {
        $global:WindowsGuestTest.answers.Enqueue('BUILD')
        $global:WindowsGuestTest.deploymentFails = $true
        Assert-Throws { Invoke-Checkpoint } 'Azure CLI failed'
        Assert (-not (Test-Path -LiteralPath $global:WindowsGuestTest.privatePath)) 'Failed submission left credentials.'
        $state = Get-Content -LiteralPath $global:WindowsGuestTest.statePath -Raw | ConvertFrom-Json
        Assert ($state.status -ne 'Completed') 'Failed submission was treated as success.'
    }
}
finally {
    $env:LOCALAPPDATA = $originalLocalAppData
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
Write-Host "OFFLINE ONLY: $($global:WindowsGuestTest.passed) passed; $($global:WindowsGuestTest.failed) failed. No Azure deployment occurred."
$failed = $global:WindowsGuestTest.failed
Remove-Variable -Name WindowsGuestTest -Scope Global
if ($failed) { throw "$failed Windows guest checkpoint test(s) failed." }
