param([ValidateRange(30,900)][int]$Seconds=240, [string]$ExpectedHostName='HV-HOST-01',
    [scriptblock]$LoadStarted)
$ErrorActionPreference='Stop'
if($env:COMPUTERNAME -ne $ExpectedHostName){throw 'Execute only on the expected host.'}
$credentials=@{}
foreach($machine in 'WIN2019-GUEST','WIN2022-GUEST','WIN2025-GUEST-01'){
    $credentials[$machine]=Get-Credential -UserName labadmin -Message "Private guest password for $machine"
    if(-not $credentials[$machine]){throw 'CPU scene credential prompt cancelled; no workers started.'}
}
$workers=@()
try{
    foreach($machine in $credentials.Keys){
        $created=@()
        try{Invoke-Command -VMName $machine -Credential $credentials[$machine] -ArgumentList $Seconds -ScriptBlock {
            param($Duration)
            $ErrorActionPreference='Stop'
            $code="`$end=[datetime]::UtcNow.AddSeconds($Duration);while([datetime]::UtcNow -lt `$end){for(`$i=0;`$i -lt 100000;`$i++){`$x=[math]::Sqrt(`$i)}}"
            $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
            foreach($i in 1..4){
                $process=Start-Process powershell.exe -ArgumentList '-NoProfile','-EncodedCommand',$encoded -WindowStyle Hidden -PassThru
                [pscustomobject]@{Id=$process.Id;StartUtcTicks=$process.StartTime.ToUniversalTime().Ticks}
            }
        } | ForEach-Object {$created+=$_}}
        finally{$workers+=@{Machine=$machine;Workers=@($created)}}
        if(@($created).Count -ne 4){throw "Expected four worker records from $machine."}
        if($LoadStarted){Write-Output "Started bounded neighbours on $machine; optional SQL measurement is separate."}
        else{Write-Output "Started bounded workers on $machine; SQL guest not loaded."}
    }
    if($LoadStarted){
        $holdDeadline=[datetime]::UtcNow.AddSeconds($Seconds)
        $loadDeadline=$holdDeadline
        foreach($row in $workers){
            $probeStarted=[datetime]::UtcNow
            $remaining=Invoke-Command -VMName $row.Machine -Credential $credentials[$row.Machine] -ArgumentList @($row.Workers,$Seconds) -ScriptBlock {
                param($RecordedWorkers,$Duration)
                $ErrorActionPreference='Stop'
                $remaining=$Duration
                foreach($worker in $RecordedWorkers){
                    $p=Get-Process -Id $worker.Id -ErrorAction Stop
                    if($p.ProcessName -ne 'powershell' -or $p.StartTime.ToUniversalTime().Ticks -ne $worker.StartUtcTicks){
                        throw 'Neighbouring CPU worker no longer matches its recorded identity.'
                    }
                    $remaining=[math]::Min($remaining,($p.StartTime.ToUniversalTime().AddSeconds($Duration)-[datetime]::UtcNow).TotalSeconds)
                }
                $remaining
            }
            # StartTime is earlier than worker code's self-expiry timer; subtract remoting time conservatively.
            $candidate=$probeStarted.AddSeconds([double]$remaining-1)
            if($candidate -lt $loadDeadline){$loadDeadline=$candidate}
        }
        if(($loadDeadline-[datetime]::UtcNow).TotalSeconds -lt 2){throw 'Insufficient verified neighbouring load time for callback.'}
        & $LoadStarted $loadDeadline
        $remainingHold=($holdDeadline-[datetime]::UtcNow).TotalSeconds
        if($remainingHold -gt 0){Start-Sleep -Seconds ([int][math]::Ceiling($remainingHold))}
    }else{
        Start-Sleep -Seconds $Seconds
    }
}finally{
    $cleanupErrors=@()
    foreach($row in $workers){
        try{Invoke-Command -VMName $row.Machine -Credential $credentials[$row.Machine] -ArgumentList (,$row.Workers) -ScriptBlock {
            param($RecordedWorkers)
            $ErrorActionPreference='Stop'
            foreach($worker in $RecordedWorkers){
                $p=Get-Process -Id $worker.Id -ErrorAction SilentlyContinue
                if($p -and $p.ProcessName -eq 'powershell' -and
                    $p.StartTime.ToUniversalTime().Ticks -eq $worker.StartUtcTicks){
                    try{Stop-Process -Id $worker.Id -Force -ErrorAction Stop}
                    catch{
                        $remaining=Get-Process -Id $worker.Id -ErrorAction SilentlyContinue
                        if($remaining -and $remaining.ProcessName -eq 'powershell' -and
                            $remaining.StartTime.ToUniversalTime().Ticks -eq $worker.StartUtcTicks){throw}
                    }
                }
            }
        }}catch{$cleanupErrors+="$($row.Machine): $($_.Exception.Message)"}
    }
    foreach($credential in $credentials.Values){$credential.Password.Dispose()}
    $credentials=$null
    if($cleanupErrors.Count){throw "CPU worker cleanup could not be verified. Workers self-expire after their bounded duration. $($cleanupErrors -join '; ')"}
    if($LoadStarted){Write-Output 'Only recorded bounded neighbour CPU worker PIDs cleaned up.'}
    else{Write-Output 'Only recorded bounded CPU worker PIDs cleaned up; the SQL guest was not loaded.'}
}
