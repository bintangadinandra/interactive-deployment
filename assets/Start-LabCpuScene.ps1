param([ValidateRange(30,900)][int]$Seconds=240, [string]$ExpectedHostName='HV-HOST-01')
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
        $created=Invoke-Command -VMName $machine -Credential $credentials[$machine] -ArgumentList $Seconds -ScriptBlock {
            param($Duration)
            $ErrorActionPreference='Stop'
            $code="`$end=[datetime]::UtcNow.AddSeconds($Duration);while([datetime]::UtcNow -lt `$end){for(`$i=0;`$i -lt 100000;`$i++){`$x=[math]::Sqrt(`$i)}}"
            $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
            foreach($i in 1..4){
                $process=Start-Process powershell.exe -ArgumentList '-NoProfile','-EncodedCommand',$encoded -WindowStyle Hidden -PassThru
                [pscustomobject]@{Id=$process.Id;StartUtcTicks=$process.StartTime.ToUniversalTime().Ticks}
            }
        }
        $workers+=@{Machine=$machine;Workers=@($created)}
        if(@($created).Count -ne 4){throw "Expected four worker records from $machine."}
        Write-Output "Started bounded workers on $machine; SQL guest not loaded."
    }
    Start-Sleep -Seconds $Seconds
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
    Write-Output 'Only recorded bounded CPU worker PIDs cleaned up; the SQL guest was not loaded.'
}
