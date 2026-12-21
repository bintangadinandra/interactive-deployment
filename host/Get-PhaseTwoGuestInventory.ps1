param([Parameter(Mandatory = $true)][string]$ExpectedComputerName)
$ErrorActionPreference = 'Stop'
try {
    if ($env:COMPUTERNAME -ne $ExpectedComputerName) { throw 'Guest discovery is running on the wrong host.' }
    if (-not (Get-WindowsFeature Hyper-V).Installed) { throw 'Hyper-V is not installed.' }
    $vms = @(Get-VM)
    $guests = @(foreach ($name in 'WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'RHEL94-GUEST', 'SQL2019-GUEST') {
        $match = @($vms | Where-Object Name -ceq $name)
        if ($match.Count -gt 1) { throw "Ambiguous Hyper-V identity: $name." }
        [pscustomobject]@{
            name = $name; exists = ($match.Count -eq 1)
            state = $(if ($match.Count) { [string]$match[0].State } else { 'Absent' })
            heartbeat = $(if ($match.Count) { [string]$match[0].Heartbeat } else { 'Unavailable' })
        }
    })
    $result = @{ ok = $true; hostName = $env:COMPUTERNAME; guests = $guests }
}
catch {
    $result = @{ ok = $false; hostName = $env:COMPUTERNAME; error = $_.Exception.Message }
}
Write-Output ('ARCMONITOR_INVENTORY=' + ($result | ConvertTo-Json -Depth 5 -Compress))
if (-not $result.ok) { exit 1 }
