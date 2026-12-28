$ErrorActionPreference = 'Stop'
if ($env:COMPUTERNAME -ne 'SQL2019-GUEST') { throw 'Run SQL helpers only on SQL2019-GUEST.' }
function Assert-LabSql2019Edition {
    param(
        [string]$Edition,
        [int]$Major,
        [ValidateSet('EnterpriseCore', 'Developer')][string]$SqlEdition = 'EnterpriseCore'
    )
    $pattern = if ($SqlEdition -eq 'Developer') { '^(?:(?:Enterprise|Standard) )?Developer Edition(\s|$)' } else { '^Enterprise Edition: Core-based Licensing(\s|$)' }
    if ($Major -lt 15 -or $Edition -notmatch $pattern) {
        throw "Expected SQL Server 2019 or newer $SqlEdition; found '$Edition' (major $Major). No edition conversion or PAYG enrollment is performed."
    }
}
function Invoke-LabSql {
    param([string]$Query,[int]$TimeoutSeconds=120)
    $c=New-Object Data.SqlClient.SqlConnection('Server=localhost;Integrated Security=true;Application Name=HV-LabKit;Connect Timeout=15')
    try {
        $c.Open();$cmd=$c.CreateCommand();$cmd.CommandText=$Query;$cmd.CommandTimeout=$TimeoutSeconds
        $adapter=New-Object Data.SqlClient.SqlDataAdapter($cmd)
        $data=New-Object Data.DataSet
        $null=$adapter.Fill($data)
        foreach ($table in $data.Tables) { foreach ($row in $table.Rows) {
            $obj=[ordered]@{};foreach($column in $table.Columns){$obj[$column.ColumnName]=$row[$column]}
            [pscustomobject]$obj
        } }
    } finally {$c.Dispose()}
}
function Invoke-LabSqlScalar([string]$Query) {
    $c=New-Object Data.SqlClient.SqlConnection('Server=localhost;Integrated Security=true;Connect Timeout=15')
    try {$c.Open();$cmd=$c.CreateCommand();$cmd.CommandText=$Query;$cmd.ExecuteScalar()}finally{$c.Dispose()}
}

function Wait-LabSqlMemoryCollector {
    param([datetime]$StartedUtc, [int]$TimeoutSeconds = 120)
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        $task = Get-ScheduledTask -TaskName HV-SQL-Memory-Collector
        $log = Get-ChildItem 'C:\HV-Demo\logs\sql-memory-*.json' |
            Where-Object { $_.Length -gt 0 -and $_.LastWriteTimeUtc -ge $StartedUtc } |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        if ($task.State -eq 'Running' -and $log) {
            $null = Get-Content -LiteralPath $log.FullName -Tail 1 | ConvertFrom-Json
            return $log
        }
        if ([datetime]::UtcNow -ge $deadline) {
            $info = Get-ScheduledTaskInfo -TaskName HV-SQL-Memory-Collector
            $result = '0x{0:X8}' -f [long]$info.LastTaskResult
            $errorPath = 'C:\HV-Demo\logs\collector-errors.log'
            $details = if (Test-Path -LiteralPath $errorPath) {
                (Get-Content -LiteralPath $errorPath -Tail 3) -join ' | '
            } else { 'No collector error log exists; the task may not have launched.' }
            throw "Collector verification failed: task=$($task.State), LastTaskResult=$result, LastRunTime=$($info.LastRunTime), freshLog=$([bool]$log). $details Check Task Scheduler > HV-SQL-Memory-Collector > History for launch errors; do not reinstall SQL."
        }
        Write-Host "Waiting for SQL collector: task=$($task.State); fresh log=$([bool]$log)."
        Start-Sleep -Seconds 5
    } while ($true)
}
