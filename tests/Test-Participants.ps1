# OFFLINE ONLY. Host discovery, prompts and workload actions are mocked.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. "$root\shared\PhaseTwo.ps1"
$passed = 0
function Assert([bool]$Value, [string]$Message) { if (-not $Value) { throw $Message } }
function Assert-Throws([scriptblock]$Action, [string]$Pattern) {
    $failure = $null
    try { & $Action | Out-Null } catch { $failure = $_.Exception.Message }
    Assert ($failure -and $failure -match $Pattern) "Expected '$Pattern'; received '$failure'."
}
function Read-Host {
    param([string]$Prompt)
    if ($Prompt -like 'Guests to include*') { return $script:selection }
    if ($Prompt -like 'Type SELECT*') { return 'SELECT' }
    if ($Prompt -like 'Type PREPARE*') { return 'PREPARE' }
    if ($Prompt -like 'Type ONBOARD*') { return 'ONBOARD' }
    if ($Prompt -like 'Type WORKLOADS*') { return 'WORKLOADS' }
    throw "Unexpected prompt: $Prompt"
}
function Get-WindowsFeature { param($Name); return @{ Installed = $true } }
function Get-VM {
    @(
        @{ Name = 'WIN2022-GUEST'; State = 'Running'; Heartbeat = 'OkApplicationsHealthy' }
        @{ Name = 'WIN2025-GUEST-01'; State = 'Off'; Heartbeat = 'Off' }
    )
}
$originalName = $env:COMPUTERNAME
try {
    $env:COMPUTERNAME = 'vm-demo'
    $text = & "$root\host\Get-PhaseTwoGuestInventory.ps1" -ExpectedComputerName vm-demo
    $inventory = $text.Substring('ARCMONITOR_INVENTORY='.Length) | ConvertFrom-Json
    Assert ($inventory.ok -and $inventory.guests.Count -eq 5) 'Discovery lost absent guests.'
    $script:selection = 'WIN2022-GUEST'
    Assert (@(Select-PhaseTwoGuests $inventory)[0] -eq 'WIN2022-GUEST') 'Running participant was not selectable.'
    foreach ($case in @(@('RHEL94-GUEST', 'does not exist'), @('WIN2025-GUEST-01', 'not running'), @('WIN2022-GUEST,WIN2022-GUEST', 'distinct'), @('', 'distinct'))) {
        $script:selection = $case[0]
        Assert-Throws { Select-PhaseTwoGuests $inventory } $case[1]
    }
    $passed++
    $plan = [pscustomobject]@{
        hostName = 'vm-demo'; guests = @('WIN2022-GUEST'); selectionRevision = ('a' * 32)
        bundleId = 'bundle'; requests = [pscustomobject]@{ '6' = 'request' }; arcVerifiedUtc = [datetime]::UtcNow.ToString('o')
    }
    $receipt = [ordered]@{
        checkpoint = 6; status = 'Completed'; hostName = 'vm-demo'; bundleId = 'bundle'
        requestId = 'request'; selectionRevision = ('a' * 32); completedUtc = [datetime]::UtcNow.ToString('o')
        machines = @('vm-demo', 'WIN2022-GUEST'); parts = @{}
    }
    Assert-PhaseTwoReceipt $receipt $plan 6
    $receipt.machines += 'RHEL94-GUEST'
    Assert-Throws { Assert-PhaseTwoReceipt $receipt $plan 6 } 'exactly'
    $receipt.machines = @('vm-demo', 'WIN2022-GUEST')
    $receipt.selectionRevision = 'old'
    Assert-Throws { Assert-PhaseTwoReceipt $receipt $plan 6 } 'another participant selection'
    $passed++
    $legacy = [pscustomobject]@{ hostName = 'vm-demo' }
    Assert (@(Get-PhaseTwoMachines $legacy).Count -eq 6) 'Legacy plan no longer selects the full estate.'
    Assert (@(Get-PhaseTwoWorkloads $plan).Count -eq 0) 'Windows-only demo requires workloads.'
    Assert-Throws { Assert-PhaseTwoCpuParticipants $plan } 'original CPU scene requires'
    $passed++
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile("$root\host\Invoke-PhaseTwoHost.ps1", [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw 'Host script failed to parse.' }
    $switch = $ast.Find({ param($node) $node -is [Management.Automation.Language.SwitchStatementAst] -and $node.Condition.Extent.Text -eq '$Checkpoint' }, $true)
    $hostSwitch = [scriptblock]::Create("param([int]`$Checkpoint)`n" + $switch.Extent.Text)
    function Invoke-HostCheckpointBody([int]$Number) {
        . $hostSwitch -Checkpoint $Number
    }
    $actions = New-Object 'System.Collections.Generic.List[string]'
    function Invoke-WindowsAction([string]$Machine, [string]$Action) { $actions.Add("$Machine/$Action") }
    function Invoke-LinuxAction([string]$Action) { throw "Unselected RHEL invoked: $Action" }
    function Install-SqlWorkload { throw 'Unselected SQL installation invoked.' }
    $workloads = @(Get-PhaseTwoWorkloads $plan)
    Invoke-HostCheckpointBody 6
    Assert (($actions -join ',') -eq 'vm-demo/Verify,WIN2022-GUEST/Verify,vm-demo/Prepare,WIN2022-GUEST/Prepare') 'Preparation did not stay within selected participants.'
    $passed++
    $receipt.selectionRevision = $plan.selectionRevision
    $results = 'fixture-results'
    function Get-Content {
        param([string]$LiteralPath, [switch]$Raw)
        if ($LiteralPath -notlike '*fixture-results\6.json') { throw "Unexpected receipt read: $LiteralPath" }
        return ($receipt | ConvertTo-Json -Depth 10)
    }
    $actions.Clear()
    Invoke-HostCheckpointBody 7
    Assert (($actions -join ',') -eq 'vm-demo/Prepare,WIN2022-GUEST/Prepare,vm-demo/Arc,WIN2022-GUEST/Arc') 'Onboarding touched an unselected guest.'
    $passed++
    $Workload = 'All'; $SqlEdition = 'EnterpriseCore'
    Invoke-HostCheckpointBody 8
    Assert ($receipt.workloads -eq 'NotApplicable') 'Windows-only host workload step was not NotApplicable.'
    $Workload = 'SQL'
    Assert-Throws { Invoke-HostCheckpointBody 8 } 'not selected'
    $passed++
}
finally {
    $env:COMPUTERNAME = $originalName
}
Write-Host "Participants: $passed passed; 0 failed. No host changes occurred."
