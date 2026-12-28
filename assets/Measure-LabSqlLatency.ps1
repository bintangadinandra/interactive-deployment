# Host helpers; SQL connection and timing stay inside the existing PowerShell Direct session.
function Initialize-LabSqlLatency {
    param($Session)
    Invoke-Command -Session $Session -ScriptBlock {
        $ErrorActionPreference = 'Stop'
        if ($env:COMPUTERNAME -ne 'SQL2019-GUEST') { throw 'SQL latency measurement requires SQL2019-GUEST.' }
        $global:LabSqlLatencyBenchmark = @{
            database = 'OrdersDemo'; warmupCount = 0; samples = @(); errors = @()
            connection = $null; command = $null
        }
        $state = $global:LabSqlLatencyBenchmark
        try {
            $state.connection = New-Object Data.SqlClient.SqlConnection -ArgumentList (
                'Server=localhost;Database=OrdersDemo;Integrated Security=true;Application Name=HV-SyntheticLatency;Connect Timeout=5')
            $state.connection.Open()
            $state.command = $state.connection.CreateCommand()
            $state.command.CommandTimeout = 5
            $state.command.CommandText = @'
WITH digits(n) AS (
    SELECT n FROM (VALUES(0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) AS d(n)
)
SELECT SUM(CONVERT(bigint, CHECKSUM(HASHBYTES('SHA2_256',
    CONVERT(varchar(20), a.n + 10*b.n + 100*c.n + 1000*d.n + 10000*e.n)))))
FROM digits a CROSS JOIN digits b CROSS JOIN digits c CROSS JOIN digits d CROSS JOIN digits e
OPTION (MAXDOP 1);
'@
        }
        catch {
            $state.errors += [pscustomobject]@{ phase = 'Initialize'; timestampUtc = [datetime]::UtcNow.ToString('o'); error = $_.Exception.Message }
            throw "Cannot open synthetic benchmark in OrdersDemo as labadmin: $($_.Exception.Message)"
        }
    }
    Invoke-LabSqlLatencyPhase -Session $Session -Phase Warmup
}

function Invoke-LabSqlLatencyPhase {
    param($Session, [ValidateSet('Warmup', 'Baseline', 'Contention', 'Recovery')][string]$Phase,
        [datetime]$DeadlineUtc = [datetime]::UtcNow.AddSeconds(10))
    Invoke-Command -Session $Session -ArgumentList $Phase, $DeadlineUtc -ScriptBlock {
        param($Phase, [datetime]$DeadlineUtc)
        $ErrorActionPreference = 'Stop'
        $state = $global:LabSqlLatencyBenchmark
        if (-not $state.command) { throw 'SQL benchmark connection has not been initialized.' }
        $limit = if ($Phase -eq 'Warmup') { 2 } else { 20 }
        $count = 0
        for ($i = 0; $i -lt $limit; $i++) {
            $remaining = ($DeadlineUtc.ToUniversalTime() - [datetime]::UtcNow).TotalSeconds
            if ($remaining -lt 2) { break }
            $state.command.CommandTimeout = [math]::Min(5, [math]::Floor($remaining - 1))
            $timestamp = [datetime]::UtcNow.ToString('o')
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $failure = $null
            try { $null = $state.command.ExecuteScalar() }
            catch { $failure = $_.Exception.Message }
            finally { $timer.Stop() }
            if (-not $failure -and $Phase -eq 'Contention' -and [datetime]::UtcNow -ge $DeadlineUtc.ToUniversalTime()) {
                $failure = 'Query exceeded verified neighbouring load window; no aligned result claimed.'
            }
            $sample = [pscustomobject]@{
                phase = $Phase; timestampUtc = $timestamp; completedUtc = [datetime]::UtcNow.ToString('o')
                deadlineUtc = $DeadlineUtc.ToUniversalTime().ToString('o')
                elapsedMs = [math]::Round($timer.Elapsed.TotalMilliseconds, 3)
                timeoutSeconds = $state.command.CommandTimeout
                status = $(if ($failure) { 'Failed' } else { 'Completed' }); error = $failure
            }
            if ($Phase -ne 'Warmup') { $state.samples += $sample }
            if ($failure) {
                $state.errors += [pscustomobject]@{ phase = $Phase; timestampUtc = $timestamp; error = $failure }
                throw "SQL $Phase query failed (timeout $($sample.timeoutSeconds)s): $failure"
            }
            $count++
            if ($Phase -eq 'Warmup') { $state.warmupCount++ }
            else { Write-Host ("SQL {0} {1}: {2:N3} ms UTC {3}" -f $Phase, $count, $sample.elapsedMs, $timestamp) }
        }
        if (($Phase -eq 'Warmup' -and $count -ne 2) -or $count -eq 0) {
            $message = "Insufficient bounded time to collect SQL $Phase samples."
            $state.errors += [pscustomobject]@{ phase = $Phase; timestampUtc = [datetime]::UtcNow.ToString('o'); error = $message }
            throw $message
        }
    }
}

function Complete-LabSqlLatency {
    param($Session)
    $result = Invoke-Command -Session $Session -ScriptBlock {
        $state = $global:LabSqlLatencyBenchmark
        if (-not $state) { return }
        try {
            [pscustomobject]@{
                database = $state.database; query = $(if ($state.command) { $state.command.CommandText } else { $null })
                synthetic = $true; maxDop = 1; maxSamplesPerPhase = 20; queryTimeoutSeconds = 5
                warmupCount = $state.warmupCount; samples = @($state.samples); errors = @($state.errors)
            }
        }
        finally {
            try { if ($state.command) { $state.command.Dispose() } }
            finally {
                if ($state.connection) { $state.connection.Dispose() }
                $global:LabSqlLatencyBenchmark = $null
            }
        }
    }
    if (-not $result) { return }
    $summaries = @()
    foreach ($phase in 'Baseline', 'Contention', 'Recovery') {
        $all = @($result.samples | Where-Object phase -eq $phase)
        $values = @($all | Where-Object status -eq 'Completed' | ForEach-Object elapsedMs | Sort-Object)
        $mean = $null; $median = $null; $p95 = $null
        if ($values.Count) {
            $mean = ($values | Measure-Object -Average).Average
            $middle = [int][math]::Floor($values.Count / 2)
            $median = if ($values.Count % 2) { $values[$middle] } else { ($values[$middle - 1] + $values[$middle]) / 2 }
            $p95 = $values[[int][math]::Ceiling(0.95 * $values.Count) - 1]
            Write-Host ("SQL {0}: n={1}, mean={2:N3}, median={3:N3}, p95={4:N3} ms" -f $phase, $values.Count, $mean, $median, $p95)
        }
        $summaries += [pscustomobject]@{
            phase = $phase; count = $all.Count; successCount = $values.Count
            failedCount = $all.Count - $values.Count; meanMs = $mean; medianMs = $median; p95Ms = $p95
        }
    }
    $comparison = 'Incomplete measurement; no latency comparison claimed.'
    $contentionDelta = $null; $recoveryDelta = $null
    if ($result.errors.Count -eq 0 -and @($summaries | Where-Object successCount -eq 0).Count -eq 0) {
        $baseline = $summaries[0].medianMs
        $contentionDelta = $summaries[1].medianMs - $baseline
        $recoveryDelta = $summaries[2].medianMs - $baseline
        $comparison = if ($contentionDelta -gt [math]::Max(1, $baseline * 0.1)) {
            'Measured contention median increased; this synthetic run does not guarantee a repeatable slowdown.'
        } else { 'No material increase observed (median threshold: greater than both 1 ms and 10%).' }
        Write-Host ("SQL median change: contention {0:N3} ms; recovery {1:N3} ms versus baseline." -f $contentionDelta, $recoveryDelta)
    }
    Write-Host $comparison
    $result | Add-Member -NotePropertyName summaries -NotePropertyValue $summaries
    $result | Add-Member -NotePropertyName comparison -NotePropertyValue $comparison
    $result | Add-Member -NotePropertyName medianChangeMs -NotePropertyValue ([pscustomobject]@{
        contention = $contentionDelta; recovery = $recoveryDelta
    })
    return $result
}
