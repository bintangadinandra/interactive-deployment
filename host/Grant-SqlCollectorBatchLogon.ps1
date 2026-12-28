[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$ExpectedHostName)
$ErrorActionPreference = 'Stop'
if ($env:COMPUTERNAME -ne $ExpectedHostName) { throw "Run on Hyper-V host $ExpectedHostName." }
$helperPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'assets\guest-sql.ps1'
if (-not (Test-Path -LiteralPath $helperPath)) { $helperPath = Join-Path $PSScriptRoot 'guest-sql.ps1' }
$helperSource = Get-Content -LiteralPath $helperPath -Raw -ErrorAction Stop
$credential = Get-Credential -UserName 'SQL2019-GUEST\labadmin' -Message 'SQL guest administrator password'
if (-not $credential) { throw 'Credential prompt cancelled.' }
try {
    Invoke-Command -VMName SQL2019-GUEST -Credential $credential -ArgumentList $helperSource -ScriptBlock {
        param($SqlHelperSource)
        $ErrorActionPreference = 'Stop'
        if ($env:COMPUTERNAME -ne 'SQL2019-GUEST') { throw 'Unexpected guest identity.' }
        $user = Get-LocalUser -Name HvSqlCollector
        if (-not $user.Enabled) { throw 'HvSqlCollector is disabled. Investigate before granting rights.' }
        $task = Get-ScheduledTask -TaskName HV-SQL-Memory-Collector
        $principal = New-Object Security.Principal.NTAccount($task.Principal.UserId)
        if ($principal.Translate([Security.Principal.SecurityIdentifier]).Value -ne $user.SID.Value) {
            throw 'Collector task is configured for a different account. No permissions changed.'
        }
        . ([scriptblock]::Create($SqlHelperSource))
        Grant-LabSqlCollectorBatchLogon
        Start-ScheduledTask -TaskName HV-SQL-Memory-Collector
        for ($i = 0; $i -lt 6; $i++) {
            Start-Sleep -Seconds 5
            $task = Get-ScheduledTask -TaskName HV-SQL-Memory-Collector
            if ($task.State -eq 'Running') {
                Write-Host 'Collector task is Running. Rerun checkpoint 8 to verify fresh telemetry and save completion.'
                return
            }
        }
        $info = Get-ScheduledTaskInfo -TaskName HV-SQL-Memory-Collector
        throw ("Batch logon was granted, but collector state is {0}; LastTaskResult=0x{1:X8}. Inspect task History. Deny batch-logon rules or organization policy may override the grant; no deny rules were removed." -f $task.State, [long]$info.LastTaskResult)
    }
}
finally { $credential.Password.Dispose() }
