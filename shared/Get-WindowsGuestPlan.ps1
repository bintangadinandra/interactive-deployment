[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('WIN2019-GUEST', 'WIN2022-GUEST', 'WIN2025-GUEST-01', 'SQL2019-GUEST')]
    [string]$GuestName
)

$plans = @{
    'WIN2019-GUEST' = @{
        suffix = 'win19'; year = '2019'; build = '17763'; ip = '192.168.100.11'; memoryGB = 8
        mediaUrl = 'https://go.microsoft.com/fwlink/p/?LinkID=2195167&clcid=0x409&culture=en-us&country=US'
    }
    'WIN2022-GUEST' = @{
        suffix = 'win22'; year = '2022'; build = '20348'; ip = '192.168.100.12'; memoryGB = 8
        mediaUrl = 'https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US'
    }
    'WIN2025-GUEST-01' = @{
        suffix = 'win25'; year = '2025'; build = '26100'; ip = '192.168.100.13'; memoryGB = 8
        mediaUrl = 'https://go.microsoft.com/fwlink/?linkid=2345730&clcid=0x409&culture=en-us&country=us'
    }
    'SQL2019-GUEST' = @{
        suffix = 'sql19'; year = '2022'; build = '20348'; ip = '192.168.100.15'; memoryGB = 12
        mediaUrl = 'https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US'
    }
}
$plan = $plans[$GuestName]
$plan.name = $GuestName.ToUpperInvariant()
$plan.isoFile = "WindowsServer$($plan.year).iso"
$plan.unattendName = if ($GuestName -eq 'WIN2025-GUEST-01') { 'WIN2025-GUEST-0' } else { $plan.name }
$plan.dnsHostName = if ($GuestName -eq 'WIN2025-GUEST-01') { $plan.name } else { '' }
return $plan
