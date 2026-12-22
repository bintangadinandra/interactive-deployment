param(
    [ValidateSet('Verify', 'Prepare', 'Arc')][string]$Action,
    [string]$ExpectedName,
    [string]$ExpectedIp,
    [string]$SubscriptionId,
    [string]$TenantId,
    [string]$ResourceGroup,
    [string]$Location,
    [string]$ResourcePrefix,
    [Management.Automation.PSCredential]$ServicePrincipalCredential
)
$ErrorActionPreference = 'Stop'
if ([Net.Dns]::GetHostName() -ne $ExpectedName) { throw "Unexpected Windows identity. Expected $ExpectedName." }
if ($ExpectedIp -and $ExpectedIp -notin @(Get-NetIPAddress -AddressFamily IPv4 | ForEach-Object IPAddress)) {
    throw "Expected IPv4 $ExpectedIp is not configured."
}
if (-not (Test-NetConnection management.azure.com -Port 443 -InformationLevel Quiet -WarningAction SilentlyContinue)) {
    throw 'Azure HTTPS endpoint is unreachable.'
}
if ($Action -eq 'Verify') {
    if ($ExpectedIp -and @(Get-ChildItem 'C:\Windows\Panther' -Filter '*unattend*.xml' -Recurse -File).Count) {
        throw 'Unattended-installation credentials have not been removed.'
    }
    if ($ExpectedIp) {
        $gateway = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Where-Object NextHop -eq '192.168.100.1')
        if (-not $gateway.Count) { throw 'Expected guest default gateway is missing.' }
    }
    return
}
if ($Action -eq 'Prepare') {
    if (-not $ExpectedIp) {
        [Environment]::SetEnvironmentVariable('MSFT_ARC_TEST', 'true', 'Machine')
        $env:MSFT_ARC_TEST = 'true'
    }
    $rule = Get-NetFirewallRule -Name BlockAzureIMDS -ErrorAction SilentlyContinue
    if ($rule) {
        $addresses = @($rule | Get-NetFirewallAddressFilter | ForEach-Object RemoteAddress)
        if ($rule.Enabled -ne 'True' -or $rule.Direction -ne 'Outbound' -or $rule.Action -ne 'Block' -or
            $rule.Profile -ne 'Any' -or $addresses.Count -ne 1 -or $addresses[0] -ne '169.254.169.254') {
            throw 'An existing BlockAzureIMDS rule differs from the intended rule. Review it manually.'
        }
    }
    else {
        New-NetFirewallRule -Name BlockAzureIMDS -DisplayName 'Block access to Azure IMDS' -Enabled True `
            -Profile Any -Direction Outbound -Action Block -RemoteAddress 169.254.169.254 | Out-Null
    }
    if (Test-NetConnection 169.254.169.254 -Port 80 -InformationLevel Quiet -WarningAction SilentlyContinue) {
        throw 'IMDS remains reachable.'
    }
    if (-not (Test-NetConnection management.azure.com -Port 443 -InformationLevel Quiet -WarningAction SilentlyContinue)) {
        throw 'Azure HTTPS failed after metadata protection.'
    }
    return
}
$agent = "$env:ProgramFiles\AzureConnectedMachineAgent\azcmagent.exe"
if (-not (Test-Path -LiteralPath $agent)) {
    $installer = Join-Path $env:TEMP ('AzureConnectedMachineAgent-' + [guid]::NewGuid().ToString('N') + '.msi')
    try {
        Invoke-WebRequest 'https://aka.ms/AzureConnectedMachineAgent' -OutFile $installer -UseBasicParsing
        $signature = Get-AuthenticodeSignature $installer
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
            throw 'Arc installer signature is not valid Microsoft-signed media.'
        }
        $process = Start-Process msiexec.exe -ArgumentList "/i `"$installer`" /qn /norestart" -Wait -PassThru
        if ($process.ExitCode -ne 0) { throw "Arc MSI returned $($process.ExitCode). Resolve installation/reboot before retrying." }
    }
    finally { if (Test-Path -LiteralPath $installer) { Remove-Item -LiteralPath $installer -Force } }
}
$info = (& $agent show --json | Out-String) | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect Arc agent.' }
if ($info.subscriptionId) {
    if ($info.subscriptionId -ne $SubscriptionId -or $info.tenantId -ne $TenantId -or
        $info.resourceGroup -ne $ResourceGroup -or $info.resourceName -ne $ExpectedName -or $info.location -ne $Location) {
        throw 'Existing Arc registration belongs to another identity or scope. No reconnect is permitted.'
    }
}
else {
    & $agent check --location $Location
    if ($LASTEXITCODE -ne 0) { throw 'Arc endpoint check failed.' }
    $connectArguments = @('connect', '--subscription-id', $SubscriptionId, '--tenant-id', $TenantId,
        '--resource-group', $ResourceGroup, '--resource-name', $ExpectedName, '--location', $Location,
        '--tags', "Workload=ArcMonitor,Environment=Lab,managedBy=interactive-deployment,labPrefix=$ResourcePrefix")
    if ($ServicePrincipalCredential) {
        $authenticationPath = Join-Path $env:TEMP ('ArcOnboarding-' + [guid]::NewGuid().ToString('N') + '.json')
        $created = $false
        try {
            New-Item -Path $authenticationPath -ItemType File -ErrorAction Stop | Out-Null
            $created = $true
            $acl = New-Object Security.AccessControl.FileSecurity
            $acl.SetAccessRuleProtection($true, $false)
            $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
            $acl.SetOwner($user)
            foreach ($sid in @($user, (New-Object Security.Principal.SecurityIdentifier('S-1-5-18')))) {
                $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'Allow')))
            }
            Set-Acl -LiteralPath $authenticationPath -AclObject $acl -ErrorAction Stop
            $authentication = @{
                'service-principal-id' = $ServicePrincipalCredential.UserName
                'service-principal-secret' = $ServicePrincipalCredential.GetNetworkCredential().Password
            }
            [IO.File]::WriteAllText($authenticationPath, ($authentication | ConvertTo-Json -Compress),
                (New-Object Text.UTF8Encoding($false)))
            $authentication = $null
            Write-Host "[$ExpectedName] Connecting Arc using the approved service principal; authentication output is not streamed."
            $previousErrorAction = $ErrorActionPreference
            try {
                # Windows PowerShell otherwise treats redirected native stderr as a terminating error.
                $ErrorActionPreference = 'Continue'
                & $agent @connectArguments --config $authenticationPath *> $null
                $connectExitCode = $LASTEXITCODE
            }
            catch {
                throw 'Arc service-principal authentication could not complete. Check local agent logs and approved credential/RBAC configuration. No device-code fallback was attempted.'
            }
            finally { $ErrorActionPreference = $previousErrorAction }
            if ($connectExitCode -ne 0) {
                throw "Arc service-principal connection failed (exit $connectExitCode). Check the client secret, tenant and onboarding RBAC permissions. No device-code fallback was attempted."
            }
        }
        finally {
            $authentication = $null
            if ($created -and (Test-Path -LiteralPath $authenticationPath)) {
                Remove-Item -LiteralPath $authenticationPath -Force -ErrorAction Stop
            }
        }
    }
    else {
        & $agent @connectArguments --use-device-code | ForEach-Object { Write-Host $_ }
        if ($LASTEXITCODE -ne 0) { throw 'Arc connection failed. Check device-code sign-in and onboarding permissions.' }
    }
}
$info = (& $agent show --json | Out-String) | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $info.status -ne 'Connected' -or $info.resourceName -ne $ExpectedName -or
    $info.subscriptionId -ne $SubscriptionId -or $info.tenantId -ne $TenantId -or
    $info.resourceGroup -ne $ResourceGroup -or $info.location -ne $Location) { throw 'Arc identity/connection verification failed.' }
