# OFFLINE ONLY. Guest, firewall, disk and process commands are mocked.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. "$root\shared\Common.ps1"
. "$root\shared\PhaseTwo.ps1"
$global:PhaseTwoHostTest = @{
    passed = 0; failed = 0; ip = '192.168.100.11'; gateway = $true; https = $true; imds = $false
    rule = $null; address = '169.254.169.254'; mutations = 0; ram = 8GB; vmState = 'Running'
    networkCount = 1; formats = 0; ambiguous = $false; started = 0; stopped = @(); reusedPid = $false; cleanupFails = $false
    sqlInstalled = $false; sqlEdition = 'Developer Edition (64-bit)'; sqlMajor = 15; sqlSetups = 0
    sqlSignature = 'Valid'; sqlSetupProductVersion = '15.0.2000.5'
    rawDisk = $null; diskChanges = @(); keepReadOnly = $false
    collectorState = 'Running'; collectorLogs = @(); collectorErrors = @(); collectorJson = '{"PhysicalMB":12288}'
    collectorStartOnSleep = $false
}
function Assert([bool]$Value, [string]$Message) { if (-not $Value) { throw $Message } }
function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($failure -and $failure -match $Pattern) "Expected '$Pattern'; received '$failure'."
}
function Test([string]$Name, [scriptblock]$Action) {
    try { & $Action; $global:PhaseTwoHostTest.passed++; Write-Host "PASS $Name" }
    catch { $global:PhaseTwoHostTest.failed++; Write-Host "FAIL ${Name}: $($_.Exception.Message)" -ForegroundColor Red }
}
function Get-NetIPAddress { param([string]$AddressFamily); return @{ IPAddress = $global:PhaseTwoHostTest.ip } }
function Get-NetRoute { param([string]$AddressFamily, [string]$DestinationPrefix); if ($global:PhaseTwoHostTest.gateway) { @{ NextHop = '192.168.100.1' } } }
function Test-NetConnection {
    param([string]$ComputerName, [int]$Port, [string]$InformationLevel, [string]$WarningAction)
    if ($ComputerName -eq '169.254.169.254') { return $global:PhaseTwoHostTest.imds }
    return $global:PhaseTwoHostTest.https
}
function Get-ChildItem {
    param([string]$Path, [string]$Filter, [switch]$Recurse, [switch]$File)
    if ($Path -eq 'C:\Windows\Panther') { return @() }
    if ($Path -eq 'C:\HV-Demo\logs\sql-memory-*.json') { return $global:PhaseTwoHostTest.collectorLogs }
    throw 'Unexpected child-item query.'
}
function Get-Content {
    param([string]$LiteralPath, [int]$Tail)
    if ($LiteralPath -eq 'C:\HV-Demo\logs\sql-memory-test.json') { return $global:PhaseTwoHostTest.collectorJson }
    if ($LiteralPath -eq 'C:\HV-Demo\logs\collector-errors.log') { return $global:PhaseTwoHostTest.collectorErrors }
    throw 'Unexpected collector content query.'
}
function Test-Path {
    param([string]$LiteralPath)
    if ($LiteralPath -eq 'C:\HV-Demo\logs\collector-errors.log') { return $global:PhaseTwoHostTest.collectorErrors.Count -gt 0 }
    return (Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath)
}
function Get-ScheduledTask { param($TaskName); return @{ State = $global:PhaseTwoHostTest.collectorState } }
function Get-ScheduledTaskInfo { param($TaskName); return @{ LastTaskResult = 267011; LastRunTime = [datetime]'1999-11-29T17:00:00' } }
function Get-NetFirewallRule { param([string]$Name, [string]$ErrorAction); return $global:PhaseTwoHostTest.rule }
function Get-NetFirewallAddressFilter { param([Parameter(ValueFromPipeline = $true)]$InputObject); process { return @{ RemoteAddress = $global:PhaseTwoHostTest.address } } }
function New-NetFirewallRule {
    param($Name, $DisplayName, $Enabled, $Profile, $Direction, $Action, $RemoteAddress)
    Assert ($Name -eq 'BlockAzureIMDS' -and $RemoteAddress -eq '169.254.169.254' -and $Direction -eq 'Outbound') 'Wrong firewall mutation.'
    $global:PhaseTwoHostTest.mutations++
}
function Get-WindowsFeature { param($Name); return @{ Installed = $true } }
function Get-VMSwitch { param($Name); return @{ SwitchType = 'Internal' } }
function Get-NetNat { param($Name); return @{ InternalIPInterfaceAddressPrefix = '192.168.100.0/24' } }
function Get-VM {
    param($Name)
    return @{
        State = $global:PhaseTwoHostTest.vmState; Generation = 2; ProcessorCount = 4
        MemoryStartup = $(if ($Name -eq 'SQL2019-GUEST') { 12GB } else { $global:PhaseTwoHostTest.ram })
        DynamicMemoryEnabled = $false; AutomaticStopAction = 'Save'; AutomaticStartAction = 'Start'
    }
}
function Get-VMNetworkAdapter { param($VMName); for ($i = 0; $i -lt $global:PhaseTwoHostTest.networkCount; $i++) { @{ SwitchName = 'VmNAT' } } }
function Get-Volume {
    param($DriveLetter, $ErrorAction)
    if (-not $global:PhaseTwoHostTest.ambiguous -and -not $global:PhaseTwoHostTest.rawDisk) { return @{ FileSystem = 'NTFS'; FileSystemLabel = 'UNRELATED'; AllocationUnitSize = 65536 } }
}
function Get-Partition { param($DriveLetter); return @{ DiskNumber = 1 } }
function Get-Disk {
    param([Parameter(ValueFromPipeline = $true)]$InputObject, [int]$Number)
    process {
        if ($global:PhaseTwoHostTest.rawDisk) { return $global:PhaseTwoHostTest.rawDisk.Clone() }
        elseif ($global:PhaseTwoHostTest.ambiguous) {
            foreach ($i in 1, 2) { @{ IsBoot = $false; IsSystem = $false; PartitionStyle = 'RAW'; Size = 64GB; Number = $i } }
        }
        else { @{ IsBoot = $false; IsSystem = $false; PartitionStyle = 'GPT'; Size = 64GB; LogicalSectorSize = 512; PhysicalSectorSize = 4096 } }
    }
}
function Set-Disk {
    param([int]$Number, [bool]$IsOffline, [bool]$IsReadOnly)
    Assert ($global:PhaseTwoHostTest.rawDisk -and $Number -eq 1) 'Unexpected disk attribute change.'
    $global:PhaseTwoHostTest.diskChanges += $PSBoundParameters.Keys -join ','
    if ($PSBoundParameters.ContainsKey('IsOffline')) { $global:PhaseTwoHostTest.rawDisk.IsOffline = $IsOffline }
    if ($PSBoundParameters.ContainsKey('IsReadOnly') -and -not $global:PhaseTwoHostTest.keepReadOnly) { $global:PhaseTwoHostTest.rawDisk.IsReadOnly = $IsReadOnly }
}
function Initialize-Disk {
    $global:PhaseTwoHostTest.formats++
    if ($global:PhaseTwoHostTest.rawDisk) {
        Assert (-not $global:PhaseTwoHostTest.rawDisk.IsReadOnly -and -not $global:PhaseTwoHostTest.rawDisk.IsOffline) 'Initialization attempted before disk was writable/online.'
        throw 'Reached approved initialization.'
    }
    throw 'Unexpected disk initialization.'
}
function Format-Volume { $global:PhaseTwoHostTest.formats++; throw 'Unexpected disk formatting.' }
function Get-Credential {
    param($UserName, $Message)
    return (New-Object Management.Automation.PSCredential('labadmin', (ConvertTo-SecureString 'OfflineTestOnly!' -AsPlainText -Force)))
}
function Start-Process {
    param($FilePath, $ArgumentList, $WindowStyle, [switch]$PassThru, [switch]$Wait)
    if ($FilePath -like '*setup.exe') {
        Assert ($ArgumentList -contains '/IACCEPTSQLSERVERLICENSETERMS') 'SQL license terms flag missing.'
        $global:PhaseTwoHostTest.sqlSetups++
        return @{ ExitCode = 0 }
    }
    Assert ($FilePath -eq 'powershell.exe') 'Unexpected worker executable.'
    $global:PhaseTwoHostTest.started++
    return @{ Id = $global:PhaseTwoHostTest.started; StartTime = $(if ($global:PhaseTwoHostTest.workerTime) { $global:PhaseTwoHostTest.workerTime } else { [datetime]'2026-01-01T00:00:00Z' }) }
}
function Get-Process {
    param($Id, $ErrorAction)
    return @{ Id = $Id; ProcessName = 'powershell'; StartTime = $(if ($global:PhaseTwoHostTest.reusedPid) { [datetime]'2026-01-02T00:00:00Z' } elseif ($global:PhaseTwoHostTest.workerTime) { $global:PhaseTwoHostTest.workerTime } else { [datetime]'2026-01-01T00:00:00Z' }) }
}
function Stop-Process {
    param($Id, [switch]$Force, $ErrorAction)
    if ($global:PhaseTwoHostTest.cleanupFails -and $Id -eq 1) { throw 'Mock cleanup failure.' }
    $global:PhaseTwoHostTest.stopped += $Id
}
function Start-Sleep {
    param($Seconds)
    if ($global:PhaseTwoHostTest.collectorStartOnSleep) {
        $global:PhaseTwoHostTest.collectorState = 'Running'
        $global:PhaseTwoHostTest.collectorStartOnSleep = $false
    }
}
function Invoke-Command {
    param($VMName, $Credential, $ArgumentList, [scriptblock]$ScriptBlock)
    Assert ($VMName -in 'WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01') 'CPU scene touched SQL or RHEL.'
    & $ScriptBlock @ArgumentList
}
function Get-Service { param($Name, $ErrorAction); if ($global:PhaseTwoHostTest.sqlInstalled) { return @{ Status = 'Running' } } }
$fixture = Join-Path $root ('.hv-phase-two-host-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path "$fixture\assets" -Force | Out-Null
Copy-Item -LiteralPath "$root\host\PhaseTwoSql.ps1" -Destination $fixture
Copy-Item -LiteralPath "$root\assets\guest-sql.ps1" -Destination "$fixture\assets"
Copy-Item -LiteralPath "$root\assets\Start-LabCpuScene.ps1" -Destination "$fixture\assets"
$originalName = $env:COMPUTERNAME
try {
    $testMachineName = [Net.Dns]::GetHostName()
    Test 'Windows verification rejects incorrect guest IP before mutation' {
        Assert-Throws { & "$root\host\PhaseTwoWindows.ps1" -Action Verify -ExpectedName $testMachineName -ExpectedIp '192.168.100.12' } 'IPv4'
        Assert ($global:PhaseTwoHostTest.mutations -eq 0) 'Verification mutated firewall.'
    }
    Test 'Windows verification requires the planned gateway' {
        $global:PhaseTwoHostTest.gateway = $false
        Assert-Throws { & "$root\host\PhaseTwoWindows.ps1" -Action Verify -ExpectedName $testMachineName -ExpectedIp '192.168.100.11' } 'gateway'
        $global:PhaseTwoHostTest.gateway = $true
    }
    Test 'Windows preparation creates only the narrow metadata block' {
        & "$root\host\PhaseTwoWindows.ps1" -Action Prepare -ExpectedName $testMachineName -ExpectedIp '192.168.100.11'
        Assert ($global:PhaseTwoHostTest.mutations -eq 1) 'Expected one firewall creation.'
    }
    Test 'Existing incompatible metadata rule is never overwritten' {
        $global:PhaseTwoHostTest.rule = @{ Enabled = 'True'; Direction = 'Inbound'; Action = 'Block'; Profile = 'Any' }
        Assert-Throws { & "$root\host\PhaseTwoWindows.ps1" -Action Prepare -ExpectedName $testMachineName -ExpectedIp '192.168.100.11' } 'differs'
        Assert ($global:PhaseTwoHostTest.mutations -eq 1) 'Incompatible rule was overwritten.'
    }
    Test 'Existing correct metadata rule is verified without changes' {
        $global:PhaseTwoHostTest.rule.Direction = 'Outbound'
        & "$root\host\PhaseTwoWindows.ps1" -Action Prepare -ExpectedName $testMachineName -ExpectedIp '192.168.100.11'
        Assert ($global:PhaseTwoHostTest.mutations -eq 1) 'Existing rule was recreated.'
    }
    Test 'Preparation fails when IMDS remains reachable' {
        $global:PhaseTwoHostTest.imds = $true
        Assert-Throws { & "$root\host\PhaseTwoWindows.ps1" -Action Prepare -ExpectedName $testMachineName -ExpectedIp '192.168.100.11' } 'IMDS remains'
        $global:PhaseTwoHostTest.imds = $false
    }
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile("$root\host\Invoke-PhaseTwoHost.ps1", [ref]$tokens, [ref]$errors)
    Test 'Arc service-principal authentication protects its config, cleans failures and never falls back to device code' {
        & {
            $windowsAst = [Management.Automation.Language.Parser]::ParseFile("$root\host\PhaseTwoWindows.ps1", [ref]$tokens, [ref]$errors)
            $body = @($windowsAst.EndBlock.Statements | Where-Object {
                $_ -isnot [Management.Automation.Language.AssignmentStatementAst] -or $_.Left.Extent.Text -ne '$agent'
            } | ForEach-Object { $_.Extent.Text }) -join "`n"
            $windows = [scriptblock]::Create($windowsAst.ParamBlock.Extent.Text + "`n`$agent = 'Test-ArcAgent'`n" + $body)
            $clientId = '33333333-3333-3333-3333-333333333333'
            $secretText = 'OfflineArcSecret-NotARealCredential!"\+'
            $secure = ConvertTo-SecureString $secretText -AsPlainText -Force
            $sp = New-Object Management.Automation.PSCredential($clientId, $secure)
            $settings = @{
                Action = 'Arc'; ExpectedName = $testMachineName
                SubscriptionId = '11111111-1111-1111-1111-111111111111'
                TenantId = '22222222-2222-2222-2222-222222222222'
                ResourceGroup = 'rg-lab'; Location = 'eastus'; ResourcePrefix = 'demo'
            }
            $state = @{ connected = $false; config = $null; connects = 0; fail = $false; throws = $false; aclFails = $false; wrongScope = $false; expectSp = $true }
            function Test-Path {
                param($LiteralPath)
                if ($LiteralPath -eq 'Test-ArcAgent') { return $true }
                Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath
            }
            function Set-Acl {
                param($LiteralPath, $AclObject, $ErrorAction)
                $state.config = $LiteralPath
                Assert ([IO.File]::ReadAllText($LiteralPath) -eq '') 'Credentials were written before restricting file access.'
                if ($state.aclFails) { throw 'Offline ACL denied.' }
                Microsoft.PowerShell.Security\Set-Acl -LiteralPath $LiteralPath -AclObject $AclObject -ErrorAction Stop
            }
            function Test-ArcAgent {
                $a = @($args)
                $global:LASTEXITCODE = 0
                switch ($a[0]) {
                    show {
                        @{
                            status = 'Connected'; resourceName = $testMachineName
                            subscriptionId = $(if ($state.connected) { if ($state.wrongScope) { 'other' } else { $settings.SubscriptionId } } else { $null })
                            tenantId = $settings.TenantId; resourceGroup = $settings.ResourceGroup; location = $settings.Location
                        } | ConvertTo-Json -Compress
                    }
                    check { }
                    connect {
                        $state.connects++
                        Assert (($a -join ' ') -notmatch [regex]::Escape($secretText)) 'Client secret leaked into agent arguments.'
                        Assert ($a[[array]::IndexOf($a, '--tenant-id') + 1] -eq $settings.TenantId) 'Agent used a tenant outside the plan.'
                        if ($state.expectSp) {
                            Assert ($a -contains '--config' -and $a -notcontains '--use-device-code' -and $a -notcontains '--service-principal-secret') 'Service-principal auth used an unsafe argument or device-code fallback.'
                            $path = $a[[array]::IndexOf($a, '--config') + 1]
                            $config = [IO.File]::ReadAllText($path) | ConvertFrom-Json
                            Assert ($config.'service-principal-id' -eq $clientId -and $config.'service-principal-secret' -ceq $secretText) 'Agent config changed the client ID or secret.'
                            $acl = Get-Acl -LiteralPath $path
                            $allowed = @([Security.Principal.WindowsIdentity]::GetCurrent().User.Value, 'S-1-5-18')
                            $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
                            Assert ($acl.AreAccessRulesProtected -and $rules.Count -eq 2) 'Credential file inherits access or has unexpected permissions.'
                            Assert (@($rules | Where-Object { $_.IdentityReference.Value -notin $allowed -or $_.AccessControlType -ne 'Allow' }).Count -eq 0) 'Credential file permits another principal.'
                            & $env:ComSpec /c 'echo Offline native agent progress 1>&2 & exit /b 0'
                        }
                        else { Assert ($a -contains '--use-device-code' -and $a -notcontains '--config') 'Default device-code authentication changed.' }
                        if ($state.throws) { throw "Offline authentication failure containing $secretText" }
                        if ($state.fail) { $global:LASTEXITCODE = 42; Write-Output $secretText; return }
                        $state.connected = $true
                    }
                    default { throw 'Unexpected agent action.' }
                }
            }
            try {
                $output = (& $windows @settings -ServicePrincipalCredential $sp 6>&1 | Out-String)
                Assert ($state.connected -and $state.connects -eq 1) 'Service-principal registration was not completed.'
                Assert (-not (Test-Path $state.config)) 'Successful authentication left a credential file.'
                Assert (-not $output.Contains($secretText)) 'Agent output exposed the secret.'
                & $windows @settings -ServicePrincipalCredential $sp
                Assert ($state.connects -eq 1) 'Matching registration was reconnected.'
                $state.wrongScope = $true
                Assert-Throws { & $windows @settings -ServicePrincipalCredential $sp } 'another identity or scope'
                $state.wrongScope = $false
                foreach ($failure in 'fail', 'throws', 'aclFails') {
                    $state.connected = $false; $state[$failure] = $true
                    $before = $state.connects
                    $pattern = if ($failure -eq 'aclFails') { 'ACL denied' } else { 'Arc service-principal' }
                    $failureText = $null
                    try { & $windows @settings -ServicePrincipalCredential $sp } catch { $failureText = $_.Exception.Message }
                    Assert ($failureText -match $pattern -and -not $failureText.Contains($secretText)) 'Authentication failure was hidden or exposed the secret.'
                    Assert (-not (Test-Path $state.config)) 'Failed authentication left a credential file.'
                    $expected = if ($failure -eq 'aclFails') { $before } else { $before + 1 }
                    Assert ($state.connects -eq $expected) 'Authentication attempted a fallback connection or ran before protecting the config.'
                    $state[$failure] = $false
                }
                $state.expectSp = $false; $state.connected = $false
                & $windows @settings
                Assert ($state.connected) 'Default device-code registration failed.'
            }
            finally { $secure.Dispose() }
        }
    }
    Test 'Host service-principal mode prompts once, validates input and routes credentials only to Arc actions' {
        & {
            $checkpointSwitch = $ast.Find({
                param($node)
                $node -is [Management.Automation.Language.SwitchStatementAst] -and $node.Condition.Extent.Text -eq '$Checkpoint'
            }, $true)
            $onboardClause = $checkpointSwitch.Clauses | Where-Object { $_.Item1.Extent.Text -eq '7' }
            $onboard = [scriptblock]::Create(($onboardClause.Item2.Statements | ForEach-Object { $_.Extent.Text }) -join "`n")
            $clientId = '33333333-3333-3333-3333-333333333333'
            $state = @{ prompts = 0; calls = @(); clientId = $clientId; empty = $false }
            $plan = [pscustomobject]@{
                hostName = 'vm-demo'; bundleId = ('a' * 32); selectionRevision = ('b' * 32)
                requests = [pscustomobject]@{ '6' = ('c' * 32) }
                guests = @('WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'SQL2019-GUEST')
                subscriptionId = '11111111-1111-1111-1111-111111111111'; tenantId = '22222222-2222-2222-2222-222222222222'
                resourceGroup = 'rg-lab'; region = 'eastus'; sqlArcRegion = 'malaysiawest'; resourcePrefix = 'demo'
            }
            $results = $fixture
            function Get-Content {
                param($LiteralPath, [switch]$Raw)
                @{
                    checkpoint = 6; status = 'Completed'; bundleId = $plan.bundleId; requestId = $plan.requests.'6'
                    hostName = $plan.hostName; machines = @(Get-PhaseTwoMachines $plan)
                    completedUtc = [datetime]::UtcNow.ToString('o'); selectionRevision = $plan.selectionRevision
                } | ConvertTo-Json -Depth 10
            }
            function Read-Host {
                param($Prompt, [switch]$AsSecureString)
                if ($AsSecureString) {
                    $state.prompts++
                    if ($state.empty) { return (New-Object Security.SecureString) }
                    return (ConvertTo-SecureString 'OfflineArcSecret-NotARealCredential!' -AsPlainText -Force)
                }
                if ($Prompt -like 'Type ONBOARD*') { return 'ONBOARD' }
                return $state.clientId
            }
            function Invoke-WindowsAction {
                param($Machine, $Action)
                $state.calls += "$Machine/$Action"
                if ($Action -eq 'Arc' -and $UseServicePrincipal) {
                    Assert ($servicePrincipalCredential.UserName -eq $clientId) 'Host lost the shared onboarding credential.'
                }
            }
            $UseServicePrincipal = $true
            $servicePrincipalCredential = $null; $servicePrincipalSecret = $null
            try {
                & $onboard
                Assert ($state.prompts -eq 1 -and $state.calls.Count -eq 10) 'Host did not prepare/onboard exactly the host and four guests with one secret prompt.'
                $plan.guests += 'RHEL94-GUEST'
                Assert-Throws { & $onboard } 'Windows participants only'
                $plan.guests = @($plan.guests | Where-Object { $_ -ne 'RHEL94-GUEST' })
                $state.clientId = 'not-an-application-id'
                Assert-Throws { & $onboard } 'must be a GUID'
                $state.clientId = $clientId; $state.empty = $true
                Assert-Throws { & $onboard } 'non-empty'
                $UseServicePrincipal = $false
                $before = $state.prompts
                & $onboard
                Assert ($state.prompts -eq $before) 'Default onboarding asked for a service-principal secret.'
                $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-WindowsAction' }, $true)
                . ([scriptblock]::Create($definition.Extent.Text))
                $servicePrincipalCredential = New-Object Management.Automation.PSCredential($clientId, (ConvertTo-SecureString 'OfflineArcSecret-NotARealCredential!' -AsPlainText -Force))
                function Get-PhaseTwoCredential { param($Machine); return (Get-Credential -UserName labadmin) }
                function Invoke-Command {
                    param($VMName, $Credential, $FilePath, $ArgumentList)
                    Assert ($ArgumentList[4] -eq $plan.tenantId -and $ArgumentList[6] -eq 'malaysiawest') 'Onboarding changed the SQL tenant/region.'
                    if ($ArgumentList[0] -eq 'Arc') {
                        Assert ($ArgumentList.Count -eq 9 -and $ArgumentList[8] -is [Management.Automation.PSCredential]) 'Service principal was not sent as a credential over PowerShell Direct.'
                    }
                    else { Assert ($ArgumentList.Count -eq 8) 'Service-principal credential was sent to an unrelated action.' }
                }
                Invoke-WindowsAction SQL2019-GUEST Arc
                Invoke-WindowsAction SQL2019-GUEST Prepare
            }
            finally {
                if ($servicePrincipalSecret) { $servicePrincipalSecret.Dispose() }
                if ($servicePrincipalCredential) { $servicePrincipalCredential.Password.Dispose() }
            }
        }
    }
    Test 'Host service-principal credentials are disposed even if receipt writing fails' {
        & {
            $outerTry = $ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] }
            $cleanup = [scriptblock]::Create(($outerTry.Finally.Statements | ForEach-Object { $_.Extent.Text }) -join "`n")
            $servicePrincipalSecret = ConvertTo-SecureString 'OfflineArcSecret-NotARealCredential!' -AsPlainText -Force
            $credentials = @{}
            function Write-DeploymentJson { param($Path, $Value); throw 'Offline receipt write failure.' }
            Assert-Throws { & $cleanup } 'receipt write failure'
            Assert-Throws { $servicePrincipalSecret.Copy() } 'disposed'
        }
        Assert-Throws { & "$root\host\Invoke-PhaseTwoHost.ps1" -Checkpoint 6 -UseServicePrincipal } 'only to host checkpoint 7'
    }
    Test 'CPU monitoring prerequisite accepts older verification but rejects a missing proof' {
        $guard = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -match 'monitoringVerifiedUtc'
        }, $true)
        Assert ($null -ne $guard) 'CPU monitoring prerequisite was removed entirely.'
        $check = [scriptblock]::Create($guard.Extent.Text)
        $plan = @{ monitoringVerifiedUtc = [datetime]::UtcNow.AddDays(-7).ToString('o') }
        & $check
        $plan.monitoringVerifiedUtc = $null
        Assert-Throws { & $check } 'Monitoring has not been verified'
    }
    $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Assert-HostEstate' }, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
    $plan = @{ hostName = 'vm-demo' }
    Test 'Host estate accepts the five correctly sized running guests' { Assert-HostEstate }
    Test 'Host estate rejects stopped guests and additional adapters' {
        $global:PhaseTwoHostTest.vmState = 'Off'
        Assert-Throws { Assert-HostEstate } 'configuration'
        $global:PhaseTwoHostTest.vmState = 'Running'; $global:PhaseTwoHostTest.networkCount = 2
        Assert-Throws { Assert-HostEstate } 'configuration'
        $global:PhaseTwoHostTest.networkCount = 1
    }
    $env:COMPUTERNAME = 'SQL2019-GUEST'
    . "$root\assets\guest-sql.ps1"
    # Replace only the native LSA boundary; never modify local user rights in offline tests.
    Add-Type -TypeDefinition @'
namespace ArcMonitor {
    public static class BatchLogon {
        public static int Calls;
        public static string LastSid;
        public static bool Fail;
        public static void Grant(string sid) {
            Calls++;
            LastSid = sid;
            if (Fail) throw new System.InvalidOperationException("Offline LSA access denied");
        }
    }
}
'@
    Test 'Batch-logon helper targets only the enabled collector and is safe to rerun' {
        & {
            $state = @{ enabled = $true; missing = $false }
            function Get-LocalUser {
                param($Name, $ErrorAction)
                Assert ($Name -eq 'HvSqlCollector') 'Batch logon targeted another account.'
                if ($state.missing) { throw 'Offline collector account missing' }
                return @{ Enabled = $state.enabled; SID = @{ Value = 'S-1-5-21-1-2-3-1001' } }
            }
            $before = [ArcMonitor.BatchLogon]::Calls
            Grant-LabSqlCollectorBatchLogon
            Grant-LabSqlCollectorBatchLogon
            Assert ([ArcMonitor.BatchLogon]::Calls -eq ($before + 2) -and [ArcMonitor.BatchLogon]::LastSid -eq 'S-1-5-21-1-2-3-1001') 'Rerun did not ensure the collector SID.'
            $state.enabled = $false
            Assert-Throws { Grant-LabSqlCollectorBatchLogon } 'disabled'
            $state.missing = $true
            Assert-Throws { Grant-LabSqlCollectorBatchLogon } 'account missing'
            $env:COMPUTERNAME = 'vm-demo'
            try { Assert-Throws { Grant-LabSqlCollectorBatchLogon } 'only on SQL2019-GUEST' }
            finally { $env:COMPUTERNAME = 'SQL2019-GUEST' }
            Assert ([ArcMonitor.BatchLogon]::Calls -eq ($before + 2)) 'Rejected repair reached native LSA.'
        }
    }
    Test 'Collector installation grants batch logon before task registration and fails explicitly on denied grants' {
        & {
            $collectorAst = [Management.Automation.Language.Parser]::ParseFile(
                "$root\assets\Install-LabSqlMemoryCollector.ps1", [ref]$tokens, [ref]$errors)
            $body = @($collectorAst.EndBlock.Statements | Where-Object {
                $_ -isnot [Management.Automation.Language.PipelineAst] -or
                $_.PipelineElements[0] -isnot [Management.Automation.Language.CommandAst] -or
                $_.PipelineElements[0].InvocationOperator -ne [Management.Automation.Language.TokenKind]::Dot
            } | ForEach-Object { $_.Extent.Text }) -join "`n"
            $installCollector = [scriptblock]::Create($collectorAst.ParamBlock.Extent.Text + "`n" + $body)
            $state = @{ exists = $true; created = 0; registered = 0; started = 0; grantsBeforeRun = 0 }
            function Get-LocalUser {
                param($Name, $ErrorAction)
                Assert ($Name -eq 'HvSqlCollector') 'Unexpected collector account.'
                if ($state.exists) { return @{ Enabled = $true; SID = @{ Value = 'S-1-5-21-1-2-3-1001' } } }
            }
            function New-LocalUser {
                param($Name, $Password, [switch]$PasswordNeverExpires, [switch]$UserMayNotChangePassword)
                Assert ($Name -eq 'HvSqlCollector') 'Created another account.'
                $state.exists = $true; $state.created++
            }
            function New-Item { param($ItemType, $Path, [switch]$Force) }
            function Copy-Item { param($Path, $Destination, [switch]$Force) }
            function Test-Path { param($Path); return $true }
            function icacls.exe { $global:LASTEXITCODE = 0 }
            function Invoke-LabSql { param($Query) }
            function Invoke-LabSqlScalar {
                param($Query)
                if ($Query -like '*total_physical_memory*') { return 12288 }
                return 6000
            }
            function New-ScheduledTaskAction { param($Execute, $Argument); return @{ Execute = $Execute } }
            function New-ScheduledTaskTrigger { param([switch]$AtStartup); return @{ AtStartup = $true } }
            function New-ScheduledTaskSettingsSet {
                param($ExecutionTimeLimit, $RestartCount, $RestartInterval, $MultipleInstances,
                    [switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, [switch]$StartWhenAvailable)
                return @{}
            }
            function Register-ScheduledTask {
                param($TaskName, $Action, $Trigger, $Settings, $User, $Password, $RunLevel, [switch]$Force)
                Assert ($User -eq 'SQL2019-GUEST\HvSqlCollector' -and $RunLevel -eq 'Limited') 'Task did not retain its least-privilege account.'
                Assert ([ArcMonitor.BatchLogon]::Calls -gt $state.grantsBeforeRun -and -not [ArcMonitor.BatchLogon]::Fail) 'Task registered before a successful grant.'
                $state.registered++
            }
            function Start-ScheduledTask { param($TaskName); $state.started++ }
            function Wait-LabSqlMemoryCollector {
                param($StartedUtc)
                return @{ LastWriteTime = [datetime]::UtcNow }
            }
            $secret = ConvertTo-SecureString 'OfflineTestOnly!' -AsPlainText -Force
            try {
                $state.grantsBeforeRun = [ArcMonitor.BatchLogon]::Calls
                & $installCollector -CollectorPassword $secret
                Assert ($state.created -eq 0 -and $state.registered -eq 1 -and $state.started -eq 1) 'Existing collector installation did not start.'
                $state.exists = $false
                $state.grantsBeforeRun = [ArcMonitor.BatchLogon]::Calls
                & $installCollector -CollectorPassword $secret
                Assert ($state.created -eq 1 -and $state.registered -eq 2 -and $state.started -eq 2) 'New account was not granted batch logon before start.'
                [ArcMonitor.BatchLogon]::Fail = $true
                Assert-Throws { & $installCollector -CollectorPassword $secret } 'Offline LSA access denied'
                Assert ($state.registered -eq 2 -and $state.started -eq 2) 'Denied grant still registered or started a task.'
            }
            finally { [ArcMonitor.BatchLogon]::Fail = $false; $secret.Dispose() }
        }
    }
    Test 'Standalone batch-logon repair reuses the shared helper and validates the task account' {
        & {
            $repairAst = [Management.Automation.Language.Parser]::ParseFile(
                "$root\host\Grant-SqlCollectorBatchLogon.ps1", [ref]$tokens, [ref]$errors)
            $remote = $repairAst.Find({
                param($node)
                $node -is [Management.Automation.Language.ScriptBlockExpressionAst] -and
                $node.ScriptBlock.ParamBlock.Parameters[0].Name.VariablePath.UserPath -eq 'SqlHelperSource'
            }, $true).ScriptBlock.GetScriptBlock()
            $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
            $state = @{ principal = $identity.Name; started = 0 }
            function Get-LocalUser {
                param($Name, $ErrorAction)
                Assert ($Name -eq 'HvSqlCollector') 'Repair targeted another account.'
                return @{ Enabled = $true; SID = $identity.User }
            }
            function Get-ScheduledTask {
                param($TaskName)
                return @{ State = 'Running'; Principal = @{ UserId = $state.principal } }
            }
            function Start-ScheduledTask { param($TaskName); $state.started++ }
            $source = [IO.File]::ReadAllText("$root\assets\guest-sql.ps1")
            $before = [ArcMonitor.BatchLogon]::Calls
            & $remote -SqlHelperSource $source
            Assert ([ArcMonitor.BatchLogon]::Calls -eq ($before + 1) -and $state.started -eq 1) 'Standalone repair did not grant through the shared helper.'
            $state.principal = 'NT AUTHORITY\SYSTEM'
            Assert-Throws { & $remote -SqlHelperSource $source } 'different account'
            Assert ([ArcMonitor.BatchLogon]::Calls -eq ($before + 1) -and $state.started -eq 1) 'Mismatched task account received a grant or start.'
        }
    }
    Test 'Collector waits for delayed task start and accepts a fresh parseable row' {
        $global:PhaseTwoHostTest.collectorLogs = @([pscustomobject]@{
            FullName = 'C:\HV-Demo\logs\sql-memory-test.json'; Length = 24
            LastWriteTimeUtc = [datetime]::UtcNow
        })
        $global:PhaseTwoHostTest.collectorState = 'Ready'
        $global:PhaseTwoHostTest.collectorStartOnSleep = $true
        $log = Wait-LabSqlMemoryCollector -StartedUtc ([datetime]::UtcNow.AddSeconds(-1))
        Assert ($log.FullName -eq 'C:\HV-Demo\logs\sql-memory-test.json') 'Collector did not accept fresh output.'
    }
    Test 'Collector does not accept an old log just because the task is running' {
        $global:PhaseTwoHostTest.collectorLogs[0].LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-1)
        Assert-Throws { Wait-LabSqlMemoryCollector -StartedUtc ([datetime]::UtcNow) -TimeoutSeconds 0 } 'freshLog=False'
    }
    Test 'Never-run collector reports exact task result rather than suggesting SQL reinstall' {
        $global:PhaseTwoHostTest.collectorLogs = @()
        $global:PhaseTwoHostTest.collectorState = 'Ready'
        Assert-Throws { Wait-LabSqlMemoryCollector -StartedUtc ([datetime]::UtcNow) -TimeoutSeconds 0 } 'LastTaskResult=0x00041303'
        $global:PhaseTwoHostTest.collectorErrors = @('SQL login test error')
        Assert-Throws { Wait-LabSqlMemoryCollector -StartedUtc ([datetime]::UtcNow) -TimeoutSeconds 0 } 'SQL login test error'
        $global:PhaseTwoHostTest.collectorErrors = @()
    }
    Test 'Collector rejects malformed JSON even when the task and timestamp look healthy' {
        $global:PhaseTwoHostTest.collectorState = 'Running'
        $global:PhaseTwoHostTest.collectorLogs = @([pscustomobject]@{
            FullName = 'C:\HV-Demo\logs\sql-memory-test.json'; Length = 24
            LastWriteTimeUtc = [datetime]::UtcNow
        })
        $global:PhaseTwoHostTest.collectorJson = '{invalid'
        Assert-Throws { Wait-LabSqlMemoryCollector -StartedUtc ([datetime]::UtcNow.AddSeconds(-1)) -TimeoutSeconds 0 } 'JSON|Invalid|primitive'
        $global:PhaseTwoHostTest.collectorJson = '{"PhysicalMB":12288}'
    }
    Test 'SQL 2019 and newer are accepted while Developer remains opt-in' {
        Assert-LabSql2019Edition -Edition 'Developer Edition (64-bit)' -Major 15 -SqlEdition Developer
        Assert-LabSql2019Edition -Edition 'Enterprise Edition: Core-based Licensing (64-bit)' -Major 15
        Assert-LabSql2019Edition -Edition 'Developer Edition (64-bit)' -Major 16 -SqlEdition Developer
        foreach ($edition in 'Enterprise Developer Edition (64-bit)', 'Standard Developer Edition (64-bit)') {
            Assert-LabSql2019Edition -Edition $edition -Major 17 -SqlEdition Developer
            Assert-Throws { Assert-LabSql2019Edition -Edition $edition -Major 17 } 'Expected SQL Server 2019 or newer EnterpriseCore'
        }
        Assert-LabSql2019Edition -Edition 'Enterprise Edition: Core-based Licensing (64-bit)' -Major 17
        Assert-Throws { Assert-LabSql2019Edition -Edition 'Developer Edition (64-bit)' -Major 15 } 'Expected SQL Server 2019 or newer EnterpriseCore'
        Assert-Throws { Assert-LabSql2019Edition -Edition 'Enterprise Evaluation Edition (64-bit)' -Major 17 -SqlEdition Developer } 'Expected SQL Server 2019 or newer Developer'
        Assert-Throws { Assert-LabSql2019Edition -Edition 'Developer Edition (64-bit)' -Major 14 -SqlEdition Developer } 'major 14'
    }
    Test 'SQL never reformats an unrelated existing E volume' {
        Assert-Throws { & "$fixture\PhaseTwoSql.ps1" } 'No reformat'
        Assert ($global:PhaseTwoHostTest.formats -eq 0) 'Existing volume was formatted.'
        Assert ($global:PhaseTwoHostTest.diskChanges.Count -eq 0) 'Existing volume disk attributes were changed.'
    }
    Test 'SQL refuses ambiguous blank disks' {
        $global:PhaseTwoHostTest.ambiguous = $true
        Assert-Throws { & "$fixture\PhaseTwoSql.ps1" } 'exactly one blank'
        Assert ($global:PhaseTwoHostTest.formats -eq 0) 'Ambiguous disk was initialized.'
        Assert ($global:PhaseTwoHostTest.diskChanges.Count -eq 0) 'Ambiguous disk attributes were changed.'
    }
    Test 'Unique blank SQL disk is brought online and made writable before initialization' {
        $global:PhaseTwoHostTest.ambiguous = $false
        $global:PhaseTwoHostTest.rawDisk = @{
            Number = 1; UniqueId = 'sql-data-test'; Size = 64GB; PartitionStyle = 'RAW'
            IsBoot = $false; IsSystem = $false; IsOffline = $true; IsReadOnly = $true
        }
        Assert-Throws { & "$fixture\PhaseTwoSql.ps1" } 'Reached approved initialization'
        Assert ($global:PhaseTwoHostTest.diskChanges.Count -eq 2) 'Expected targeted online and read-only attribute updates.'
        Assert ($global:PhaseTwoHostTest.formats -eq 1) 'Writable blank disk did not reach initialization.'
    }
    Test 'Read-only disk that cannot be made writable is never initialized' {
        $global:PhaseTwoHostTest.rawDisk.IsReadOnly = $true
        $global:PhaseTwoHostTest.keepReadOnly = $true
        $before = $global:PhaseTwoHostTest.formats
        Assert-Throws { & "$fixture\PhaseTwoSql.ps1" } 'No initialization performed'
        Assert ($global:PhaseTwoHostTest.formats -eq $before) 'Still-read-only disk was initialized.'
        $global:PhaseTwoHostTest.keepReadOnly = $false
        $global:PhaseTwoHostTest.rawDisk = $null
    }
    $installerAst = [Management.Automation.Language.Parser]::ParseFile(
        "$root\assets\Install-LabSql2019.ps1", [ref]$tokens, [ref]$errors)
    # Keep the real installer flow; the already-loaded SQL helper is replaced only at the database boundary.
    $installerBody = @($installerAst.EndBlock.Statements | Where-Object {
        $_ -isnot [Management.Automation.Language.PipelineAst] -or
        $_.PipelineElements[0] -isnot [Management.Automation.Language.CommandAst] -or
        $_.PipelineElements[0].InvocationOperator -ne [Management.Automation.Language.TokenKind]::Dot
    } | ForEach-Object { $_.Extent.Text }) -join "`n"
    $installer = [scriptblock]::Create($installerAst.ParamBlock.Extent.Text + "`n" + $installerBody)
    function Invoke-LabSql {
        param($Query)
        if ($Query -like 'SELECT*') { return [pscustomobject]@{ Edition = $global:PhaseTwoHostTest.sqlEdition; Major = $global:PhaseTwoHostTest.sqlMajor; Version = '15.0.2000.5' } }
    }
    function Get-AuthenticodeSignature {
        param($FilePath)
        return @{ Status = $global:PhaseTwoHostTest.sqlSignature; SignerCertificate = @{ Subject = 'O=Microsoft Corporation' } }
    }
    function Get-Item {
        param($Path)
        return @{ VersionInfo = @{
            FileMajorPart = 2019; FileMinorPart = 150; FileVersion = '2019.0150.2000.05 ((SQLServer).190924-2033)'
            ProductVersion = $global:PhaseTwoHostTest.sqlSetupProductVersion
        } }
    }
    function New-Item { param($Path, $ItemType, [switch]$Force); Assert ($Path -like 'E:\*' -or $Path -like 'L:\*') 'Unexpected SQL folder.' }
    function Set-Service { param($Name, $StartupType) }
    function Start-Service { param($Name) }
    Test 'SQL installer accepts Developer media only when explicitly selected' {
        $result = & $installer -MediaPath $fixture -SqlEdition Developer
        Assert ($global:PhaseTwoHostTest.sqlSetups -eq 1 -and $result.Edition -eq 'Developer Edition (64-bit)' -and $result.RestartRequired -eq $false) 'Developer install was not validated.'
        Assert-Throws { & $installer -MediaPath $fixture } 'Expected SQL Server 2019 or newer EnterpriseCore'
    }
    Test 'SQL installer accepts 2022 and 2025 media and reuses an installed 2025 engine' {
        $before = $global:PhaseTwoHostTest.sqlSetups
        try {
            foreach ($version in '16.0.1000.6', '17.0.1000.7') {
                $global:PhaseTwoHostTest.sqlSetupProductVersion = $version
                $global:PhaseTwoHostTest.sqlMajor = ([version]$version).Major
                $global:PhaseTwoHostTest.sqlEdition = if ($global:PhaseTwoHostTest.sqlMajor -eq 17) { 'Enterprise Developer Edition (64-bit)' } else { 'Developer Edition (64-bit)' }
                $result = & $installer -MediaPath $fixture -SqlEdition Developer
                Assert ($result.Major -eq $global:PhaseTwoHostTest.sqlMajor -and $result.RestartRequired -eq $false) 'Newer SQL installation failed verification.'
            }
            Assert ($global:PhaseTwoHostTest.sqlSetups -eq ($before + 2)) 'Newer SQL media did not reach setup.'
            $global:PhaseTwoHostTest.sqlInstalled = $true
            & $installer -MediaPath $fixture -SqlEdition Developer | Out-Null
            Assert ($global:PhaseTwoHostTest.sqlSetups -eq ($before + 2)) 'Existing SQL 2025 engine was reinstalled.'
        }
        finally {
            $global:PhaseTwoHostTest.sqlInstalled = $false
            $global:PhaseTwoHostTest.sqlMajor = 15
            $global:PhaseTwoHostTest.sqlEdition = 'Developer Edition (64-bit)'
            $global:PhaseTwoHostTest.sqlSetupProductVersion = '15.0.2000.5'
        }
    }
    Test 'SQL installer preserves signature/version checks in Developer mode' {
        $before = $global:PhaseTwoHostTest.sqlSetups
        $global:PhaseTwoHostTest.sqlSignature = 'NotSigned'
        Assert-Throws { & $installer -MediaPath $fixture -SqlEdition Developer } 'signature'
        $global:PhaseTwoHostTest.sqlSignature = 'Valid'; $global:PhaseTwoHostTest.sqlSetupProductVersion = '14.0.1000.6'
        Assert-Throws { & $installer -MediaPath $fixture -SqlEdition Developer } 'must be SQL Server 2019 or newer'
        $global:PhaseTwoHostTest.sqlSetupProductVersion = 'unknown'
        Assert-Throws { & $installer -MediaPath $fixture -SqlEdition Developer } 'must be SQL Server 2019 or newer'
        Assert ($global:PhaseTwoHostTest.sqlSetups -eq $before) 'Invalid installer was launched.'
        $global:PhaseTwoHostTest.sqlSetupProductVersion = '15.0.2000.5'
    }
    Test 'Matching installed Developer is verified without reinstall; mismatches fail' {
        $global:PhaseTwoHostTest.sqlInstalled = $true
        $before = $global:PhaseTwoHostTest.sqlSetups
        & $installer -MediaPath $fixture -SqlEdition Developer | Out-Null
        Assert-Throws { & $installer -MediaPath $fixture } 'Expected SQL Server 2019 or newer EnterpriseCore'
        Assert ($global:PhaseTwoHostTest.sqlSetups -eq $before) 'Existing engine was reinstalled.'
        $global:PhaseTwoHostTest.sqlInstalled = $false
    }
    Test 'CPU scene supports Windows-only Full mode and preserves selected workload health checks and cleanup' {
        & {
            $switch = $ast.Find({
                param($node)
                $node -is [Management.Automation.Language.SwitchStatementAst] -and $node.Condition.Extent.Text -eq '$Checkpoint'
            }, $true)
            $clause = $switch.Clauses | Where-Object { $_.Item1.Extent.Text -eq '10' }
            $scene = [scriptblock]::Create("param(`$PSScriptRoot)`n" + (($clause.Item2.Statements | ForEach-Object { $_.Extent.Text }) -join "`n"))
            $Seconds = 30
            $logical = 8
            $global:PhaseTwoHostTest.observerChecks = 0
            $global:PhaseTwoHostTest.observerFails = $false
            $global:PhaseTwoHostTest.serviceChecks = 0
            $global:PhaseTwoHostTest.linuxChecks = 0
            $global:PhaseTwoHostTest.sessionsClosed = 0
            $sqlServiceRunning = $true
            function Read-Host { param($Prompt); return 'LOAD' }
            function Get-CimInstance { param($ClassName); return @{ NumberOfLogicalProcessors = $logical } }
            function Get-PhaseTwoCredential { param($Machine); Get-Credential -UserName labadmin }
            function New-PSSession {
                param($VMName, $Credential)
                Assert ($VMName -eq 'SQL2019-GUEST') 'Wrong passive observer.'
                return @{ observer = $true }
            }
            function Remove-PSSession { param($Session); $global:PhaseTwoHostTest.sessionsClosed++ }
            function Invoke-LinuxAction { param($Action); $global:PhaseTwoHostTest.linuxChecks++ }
            function Get-Service {
                param($Name)
                $global:PhaseTwoHostTest.serviceChecks++
                return @{ Status = $(if ($sqlServiceRunning) { 'Running' } else { 'Stopped' }) }
            }
            function Invoke-Command {
                param($VMName, $Credential, [object[]]$ArgumentList, [scriptblock]$ScriptBlock, $Session)
                if ($Session) {
                    $global:PhaseTwoHostTest.observerChecks++
                    if ($global:PhaseTwoHostTest.observerFails -and $global:PhaseTwoHostTest.observerChecks -eq 2) { throw 'Observer became unreachable.' }
                    $name = $env:COMPUTERNAME
                    try { $env:COMPUTERNAME = 'SQL2019-GUEST'; & $ScriptBlock @ArgumentList }
                    finally { $env:COMPUTERNAME = $name }
                }
                else {
                    Assert ($VMName -in 'WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01') 'CPU scene loaded the observer or Linux.'
                    & $ScriptBlock @ArgumentList
                }
            }
            $env:COMPUTERNAME = 'vm-demo'
            try {
                foreach ($case in @(
                    @{ mode = 'CpuOnly'; rhel = $false },
                    @{ mode = 'Full'; rhel = $false },
                    @{ mode = 'Full'; rhel = $true }
                )) {
                    $mode = $case.mode
                    $plan = [pscustomobject]@{
                        hostName = 'vm-demo'; hostVmSize = 'Standard_E8s_v6'; workloadMode = $mode
                        monitoringVerifiedUtc = [datetime]::UtcNow.ToString('o'); selectionRevision = ('a' * 32)
                        guests = @('WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'SQL2019-GUEST')
                    }
                    if ($case.rhel) { $plan.guests += 'RHEL94-GUEST' }
                    $receipt = @{}
                    $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
                    $global:PhaseTwoHostTest.serviceChecks = 0; $global:PhaseTwoHostTest.linuxChecks = 0
                    & $scene -PSScriptRoot $fixture
                    Assert ($receipt.seconds -eq 30 -and $receipt.startedUtc -and $receipt.workloadMode -eq $mode) 'Scene lost its mode or bounded observation window.'
                    Assert (-not $receipt.ContainsKey('sqlLatency')) 'Default path introduced SQL measurement results.'
                    Assert ($global:PhaseTwoHostTest.started -eq 12 -and $global:PhaseTwoHostTest.stopped.Count -eq 12) 'Wrong bounded worker/cleanup count.'
                    Assert ($global:PhaseTwoHostTest.observerChecks -eq 2) 'Passive observer was not checked before and after the load.'
                    if ($mode -eq 'CpuOnly') {
                        Assert ($global:PhaseTwoHostTest.serviceChecks -eq 0 -and $global:PhaseTwoHostTest.linuxChecks -eq 0) 'CPU-only path still requires SQL or RHEL applications.'
                    }
                    else {
                        $expectedLinuxChecks = if ($case.rhel) { 2 } else { 0 }
                        Assert ($global:PhaseTwoHostTest.serviceChecks -eq 2 -and $global:PhaseTwoHostTest.linuxChecks -eq $expectedLinuxChecks) 'Full scene did not preserve selected SQL/RHEL health checks.'
                    }
                    $global:PhaseTwoHostTest.observerChecks = 0
                }
                $plan.guests = @($plan.guests | Where-Object { $_ -ne 'RHEL94-GUEST' })
                $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
                $sqlServiceRunning = $false
                Assert-Throws { & $scene -PSScriptRoot $fixture } 'SQL must remain running'
                Assert ($global:PhaseTwoHostTest.started -eq 0) 'Full Windows-only scene started load with SQL stopped.'
                $sqlServiceRunning = $true
                $global:PhaseTwoHostTest.observerChecks = 0
                $plan.workloadMode = 'CpuOnly'
                $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
                $plan.hostVmSize = 'Standard_D16s_v6'
                Assert-Throws { & $scene -PSScriptRoot $fixture } 'eight logical processors'
                $plan.hostVmSize = 'Standard_E8s_v6'; $logical = 16
                Assert-Throws { & $scene -PSScriptRoot $fixture } 'eight logical processors'
                Assert ($global:PhaseTwoHostTest.started -eq 0) 'Unsupported host started workers.'
                $logical = 8; $global:PhaseTwoHostTest.observerFails = $true
                Assert-Throws { & $scene -PSScriptRoot $fixture } 'Observer became unreachable'
                Assert ($global:PhaseTwoHostTest.stopped.Count -eq 12 -and $global:PhaseTwoHostTest.sessionsClosed -eq 5) 'Observer failure bypassed bounded cleanup or session disposal.'
            }
            finally {
                $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
                $global:PhaseTwoHostTest.observerFails = $false
            }
        }
    }
    $env:COMPUTERNAME = 'vm-demo'
    $cpu = Join-Path $root 'assets\Start-LabCpuScene.ps1'
    Test 'CPU scene starts twelve workers only on Windows neighbours and cleans their exact PIDs' {
        & $cpu -ExpectedHostName vm-demo -Seconds 30
        Assert ($global:PhaseTwoHostTest.started -eq 12 -and $global:PhaseTwoHostTest.stopped.Count -eq 12) 'Wrong worker/cleanup count.'
    }
    Test 'CPU cleanup never kills a reused PID' {
        $global:PhaseTwoHostTest.reusedPid = $true
        $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
        & $cpu -ExpectedHostName vm-demo -Seconds 30
        Assert ($global:PhaseTwoHostTest.stopped.Count -eq 0) 'Reused PIDs were killed.'
        $global:PhaseTwoHostTest.reusedPid = $false
    }
    Test 'SQL latency switch rejects other checkpoints and CpuOnly before starting workers' {
        Assert-Throws { & "$root\host\Invoke-PhaseTwoHost.ps1" -Checkpoint 8 -MeasureSqlLatency } 'only to host checkpoint 10'
        & {
            $guard = $ast.Find({
                param($node)
                $node -is [Management.Automation.Language.IfStatementAst] -and
                $node.Extent.Text -match 'MeasureSqlLatency -and \(Get-PhaseTwoWorkloadMode'
            }, $true)
            $MeasureSqlLatency = $true
            $plan = @{ workloadMode = 'CpuOnly' }
            Assert-Throws { & ([scriptblock]::Create($guard.Extent.Text)) } 'not supported in CpuOnly'
            $plan.workloadMode = 'Full'
            & ([scriptblock]::Create($guard.Extent.Text))
        }
    }
    Test 'Load callback runs after twelve verified workers and consumes remaining hold time' {
        & {
            $state = @{ calls = 0; sleeps = @() }
            function Start-Sleep { param($Seconds); $state.sleeps += $Seconds }
            $global:PhaseTwoHostTest.workerTime = [datetime]::UtcNow
            $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
            & $cpu -ExpectedHostName vm-demo -Seconds 30 -LoadStarted {
                param([datetime]$DeadlineUtc)
                Assert ($global:PhaseTwoHostTest.started -eq 12 -and $global:PhaseTwoHostTest.stopped.Count -eq 0) 'Callback did not align with actual neighbouring load.'
                Assert ($DeadlineUtc -gt [datetime]::UtcNow -and $DeadlineUtc -lt $global:PhaseTwoHostTest.workerTime.AddSeconds(30)) 'Deadline exceeds verified worker lifetime.'
                $state.calls++
                # Simulate callback time consumption without any real sleep.
                Set-Variable -Name holdDeadline -Scope 1 -Value ([datetime]::UtcNow.AddSeconds(3))
            }
            Assert ($state.calls -eq 1 -and $state.sleeps.Count -eq 1 -and $state.sleeps[0] -le 3) 'Callback added another full Seconds hold.'
            Assert ($global:PhaseTwoHostTest.stopped.Count -eq 12) 'Callback bypassed exact worker cleanup.'
            $global:PhaseTwoHostTest.workerTime = $null
        }
    }
    Test 'Callback query failure and partial worker startup both clean recorded PIDs' {
        & {
            $global:PhaseTwoHostTest.workerTime = [datetime]::UtcNow
            $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
            Assert-Throws { & $cpu -ExpectedHostName vm-demo -Seconds 30 -LoadStarted { throw 'SQL Contention query failed (timeout 5s).' } } 'SQL Contention query failed'
            Assert ($global:PhaseTwoHostTest.stopped.Count -eq 12) 'SQL callback exception leaked workers.'
            $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
            function Start-Process {
                param($FilePath, $ArgumentList, $WindowStyle, [switch]$PassThru)
                if ($global:PhaseTwoHostTest.started -eq 5) { throw 'Mock partial startup failure' }
                $global:PhaseTwoHostTest.started++
                @{ Id = $global:PhaseTwoHostTest.started; StartTime = $global:PhaseTwoHostTest.workerTime }
            }
            Assert-Throws { & $cpu -ExpectedHostName vm-demo -Seconds 30 -LoadStarted { throw 'Unexpected callback' } } 'partial startup failure'
            Assert ($global:PhaseTwoHostTest.stopped.Count -eq 5) 'Partial remote startup lost already-emitted worker records.'
            $global:PhaseTwoHostTest.workerTime = $null
        }
    }
    Test 'Expired or mismatched neighbouring workers never invoke the sampling callback' {
        $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
        Assert-Throws { & $cpu -ExpectedHostName vm-demo -Seconds 30 -LoadStarted { throw 'Unexpected callback' } } 'Insufficient verified neighbouring load'
        Assert ($global:PhaseTwoHostTest.stopped.Count -eq 12) 'Expired load window bypassed cleanup.'
        $global:PhaseTwoHostTest.workerTime = [datetime]::UtcNow
        $global:PhaseTwoHostTest.reusedPid = $true
        Assert-Throws { & $cpu -ExpectedHostName vm-demo -Seconds 30 -LoadStarted { throw 'Unexpected callback' } } 'no longer matches'
        $global:PhaseTwoHostTest.workerTime = $null; $global:PhaseTwoHostTest.reusedPid = $false
    }
    Test 'Opt-in host phases align baseline, live contention and recovery and retain failed receipt data' {
        & {
            $switch = $ast.Find({ param($node) $node -is [Management.Automation.Language.SwitchStatementAst] -and $node.Condition.Extent.Text -eq '$Checkpoint' }, $true)
            $clause = $switch.Clauses | Where-Object { $_.Item1.Extent.Text -eq '10' }
            $scene = [scriptblock]::Create("param(`$PSScriptRoot)`n" + (($clause.Item2.Statements | ForEach-Object { $_.Extent.Text }) -join "`n"))
            $MeasureSqlLatency = $true; $Seconds = 30
            $state = @{ phases = @(); fail = $false; closed = 0; snapshots = 0 }
            $plan = [pscustomobject]@{
                hostName = 'vm-demo'; hostVmSize = 'Standard_E8s_v6'; workloadMode = 'Full'
                selectionRevision = ('a' * 32)
                monitoringVerifiedUtc = [datetime]::UtcNow.ToString('o')
                guests = @('WIN2019-GUEST','WIN2022-GUEST','WIN2025-GUEST-01','SQL2019-GUEST')
            }
            function Get-CimInstance { param($ClassName); @{ NumberOfLogicalProcessors = 8 } }
            function Get-PhaseTwoCredential { param($Machine); Get-Credential -UserName labadmin }
            function New-PSSession { param($VMName, $Credential); 'OfflineSqlSession' }
            function Remove-PSSession { param($Session); $state.closed++ }
            function Read-Host { param($Prompt); 'LOAD' }
            function Invoke-Command {
                param($VMName, $Credential, $ArgumentList, $ScriptBlock, $Session)
                if (-not $Session) { & $ScriptBlock @ArgumentList }
            }
            function Initialize-LabSqlLatency { param($Session); $state.phases += 'Warmup' }
            function Invoke-LabSqlLatencyPhase {
                param($Session, $Phase, $DeadlineUtc)
                $state.phases += $Phase
                if ($Phase -eq 'Baseline') { Assert ($global:PhaseTwoHostTest.started -eq 0) 'Baseline sampled during load.' }
                if ($Phase -eq 'Contention') {
                    Assert ($global:PhaseTwoHostTest.started -eq 12 -and $global:PhaseTwoHostTest.stopped.Count -eq 0 -and $DeadlineUtc -gt [datetime]::UtcNow) 'Contention not aligned with actual live worker window.'
                    if ($state.fail) { throw 'Offline SQL timeout' }
                }
                if ($Phase -eq 'Recovery') { Assert ($global:PhaseTwoHostTest.stopped.Count -eq 12) 'Recovery started before worker cleanup.' }
            }
            function Complete-LabSqlLatency {
                param($Session)
                $state.snapshots++
                [pscustomobject]@{ synthetic = $true; errors = @($(if ($state.fail) { 'Offline SQL timeout' })) }
            }
            $receipt = @{}
            $global:PhaseTwoHostTest.workerTime = [datetime]::UtcNow
            $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
            & $scene -PSScriptRoot $fixture
            Assert (($state.phases -join ',') -eq 'Warmup,Baseline,Contention,Recovery' -and $receipt.sqlLatency.synthetic) 'Host lost phase order or structured result.'
            $state.fail = $true; $state.phases = @(); $receipt = @{}
            $global:PhaseTwoHostTest.workerTime = [datetime]::UtcNow
            $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.stopped = @()
            Assert-Throws { & $scene -PSScriptRoot $fixture } 'Offline SQL timeout'
            Assert (($state.phases -join ',') -eq 'Warmup,Baseline,Contention' -and $receipt.sqlLatency.errors.Count -eq 1) 'Failed scene claimed recovery or dropped partial result.'
            Assert ($global:PhaseTwoHostTest.stopped.Count -eq 12 -and $state.closed -eq 2 -and $state.snapshots -eq 2) 'Failure leaked workers or SQL session.'
            $global:PhaseTwoHostTest.workerTime = $null
        }
    }
    Test 'Guest sampler uses one bounded query and connection, excludes warmup and disposes after timeout' {
        & {
            . "$root\assets\Measure-LabSqlLatency.ps1"
            $mock = @{ calls = 0; opens = 0; disposed = 0; fail = $false; timeouts = @(); queries = @() }
            $command = [pscustomobject]@{ CommandText = ''; CommandTimeout = 0 }
            $command | Add-Member ScriptMethod ExecuteScalar {
                $mock.calls++; $mock.timeouts += $this.CommandTimeout; $mock.queries += $this.CommandText
                if ($mock.fail) { throw 'Offline SQL execution timeout' }
                return 42
            }
            $command | Add-Member ScriptMethod Dispose { $mock.disposed++ }
            $connection = [pscustomobject]@{}
            $connection | Add-Member ScriptMethod Open { $mock.opens++ }
            $connection | Add-Member ScriptMethod CreateCommand { return $command }
            $connection | Add-Member ScriptMethod Dispose { $mock.disposed++ }
            function New-Object {
                param($TypeName, $ArgumentList)
                Assert ($TypeName -eq 'Data.SqlClient.SqlConnection' -and $ArgumentList -like '*Database=OrdersDemo;Integrated Security=true;*Connect Timeout=5') 'Sampler changed SQL authentication/database or removed connection timeout.'
                return $connection
            }
            function Invoke-Command { param($Session, $ArgumentList, $ScriptBlock); & $ScriptBlock @ArgumentList }
            $name = $env:COMPUTERNAME
            try {
                $env:COMPUTERNAME = 'SQL2019-GUEST'
                Initialize-LabSqlLatency -Session offline
                foreach ($phase in 'Baseline','Contention','Recovery') { Invoke-LabSqlLatencyPhase -Session offline -Phase $phase }
                $result = Complete-LabSqlLatency -Session offline
                Assert ($mock.opens -eq 1 -and $mock.calls -eq 62 -and $mock.disposed -eq 2) 'Sampler reopened connection, repeated warmup, exceeded counts or leaked SQL resources.'
                Assert ($result.warmupCount -eq 2 -and $result.samples.Count -eq 60 -and @($result.samples | Where-Object phase -eq 'Warmup').Count -eq 0) 'Warmup contaminated measured samples.'
                Assert (@($mock.queries | Select-Object -Unique).Count -eq 1 -and $mock.queries[0] -match 'MAXDOP 1' -and @($mock.timeouts | Where-Object { $_ -lt 1 -or $_ -gt 5 }).Count -eq 0) 'Query or bounded timeout changed across phases.'
                $sample = $result.samples[0]
                Assert ($sample.elapsedMs -ge 0 -and $sample.timestampUtc.EndsWith('Z') -and $sample.completedUtc.EndsWith('Z') -and $sample.deadlineUtc.EndsWith('Z') -and $sample.status -eq 'Completed') 'Sample lost guest elapsed time/UTC/deadline/status.'
                Assert ($result.summaries.Count -eq 3 -and @($result.summaries | Where-Object successCount -ne 20).Count -eq 0) 'Wrong summary counts.'
                $null = $result | ConvertTo-Json -Depth 30 | ConvertFrom-Json
                Initialize-LabSqlLatency -Session offline
                $before = $mock.calls
                Assert-Throws { Invoke-LabSqlLatencyPhase -Session offline -Phase Contention -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1)) } 'Insufficient bounded time'
                Assert ($mock.calls -eq $before) 'Expired load window still executed SQL.'
                $mock.fail = $true
                Assert-Throws { Invoke-LabSqlLatencyPhase -Session offline -Phase Baseline } 'timeout'
                $failed = Complete-LabSqlLatency -Session offline
                Assert ($failed.samples.Count -eq 1 -and $failed.samples[0].status -eq 'Failed' -and $failed.errors.Count -eq 2 -and $failed.summaries[0].failedCount -eq 1) 'Timeout or insufficient load window lost explicit error or became successful latency.'
                Assert ($failed.comparison -like 'Incomplete*' -and $mock.disposed -eq 4 -and $null -eq $global:LabSqlLatencyBenchmark) 'Failure claimed comparison or leaked connection.'
                Assert-Throws { Initialize-LabSqlLatency -Session offline } 'Warmup query failed'
                $failedWarmup = Complete-LabSqlLatency -Session offline
                Assert ($failedWarmup.samples.Count -eq 0 -and $failedWarmup.warmupCount -eq 0 -and $failedWarmup.errors[0].phase -eq 'Warmup' -and $mock.disposed -eq 6) 'Failed warmup contaminated samples or leaked the SQL connection.'
            }
            finally { $env:COMPUTERNAME = $name; $global:LabSqlLatencyBenchmark = $null }
        }
    }
    Test 'Phase summaries use median and nearest-rank p95 and do not guarantee slowdown' {
        & {
            . "$root\assets\Measure-LabSqlLatency.ps1"
            $samples = @()
            foreach ($row in @(
                @{ phase = 'Baseline'; values = @(10,20,30,40) },
                @{ phase = 'Contention'; values = @(9,20,30,40) },
                @{ phase = 'Recovery'; values = @(8,16,24) }
            )) {
                foreach ($value in $row.values) { $samples += [pscustomobject]@{ phase = $row.phase; elapsedMs = $value; status = 'Completed' } }
            }
            function Invoke-Command {
                param($Session, $ScriptBlock)
                [pscustomobject]@{ samples = $samples; errors = @() }
            }
            $result = Complete-LabSqlLatency -Session offline
            Assert ($result.summaries[0].meanMs -eq 25 -and $result.summaries[0].medianMs -eq 25 -and $result.summaries[0].p95Ms -eq 40 -and $result.summaries[2].medianMs -eq 16) 'Incorrect phase statistics.'
            Assert ($result.comparison -like 'No material increase observed*' -and $result.medianChangeMs.contention -eq 0 -and $result.medianChangeMs.recovery -eq -9) 'Flat latency reported success-shaped slowdown or lost saved comparisons.'
            foreach ($sample in $samples | Where-Object phase -eq 'Contention') { $sample.elapsedMs += 100 }
            $result = Complete-LabSqlLatency -Session offline
            Assert ($result.comparison -like 'Measured contention median increased*does not guarantee*') 'Actual increase lost caveat.'
        }
    }
    Test 'CPU cleanup failure is explicit rather than a Completed-shaped result' {
        $global:PhaseTwoHostTest.started = 0; $global:PhaseTwoHostTest.cleanupFails = $true
        Assert-Throws { & $cpu -ExpectedHostName vm-demo -Seconds 30 } 'cleanup could not be verified'
    }
}
finally {
    $env:COMPUTERNAME = $originalName
    Remove-Item -LiteralPath $fixture -Recurse -Force
    Write-Host "Phase two host: $($global:PhaseTwoHostTest.passed) passed; $($global:PhaseTwoHostTest.failed) failed."
}
if ($global:PhaseTwoHostTest.failed) { throw 'Phase-two host offline tests failed.' }
