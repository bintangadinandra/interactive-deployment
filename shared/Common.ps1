$ErrorActionPreference = 'Stop'

function Test-DeploymentInput {
    param([string]$Name, [string]$Value)

    switch ($Name) {
        'subscriptionId' {
            $id = [guid]::Empty
            return ([guid]::TryParseExact($Value, 'D', [ref]$id) -and $id -ne [guid]::Empty)
        }
        'resourceGroup' { return ($Value -cmatch '^[A-Za-z0-9_.()-]{1,90}$' -and -not $Value.EndsWith('.')) }
        'region' { return ($Value -cmatch '^[a-z][a-z0-9]{2,30}$') }
        'resourcePrefix' { return ($Value -cmatch '^[a-z][a-z0-9]{0,7}$') }
        'hostVmSize' { return ($Value -cin 'Standard_E8s_v6', 'Standard_E8s_v7', 'Standard_D16s_v6') }
        default { throw "Unknown deployment setting: $Name" }
    }
}

function Read-DeploymentConfiguration {
    param([string]$Path)

    $saved = if (Test-Path -LiteralPath $Path) {
        try { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json }
        catch { throw "Cannot read deployment configuration '$Path': $($_.Exception.Message)" }
    }
    else { [pscustomobject]@{} }
    if ($null -eq $saved -or $saved -isnot [pscustomobject]) {
        throw 'Deployment configuration must be a JSON object.'
    }
    $configuration = [ordered]@{}
    foreach ($name in 'subscriptionId', 'resourceGroup', 'region', 'resourcePrefix', 'hostVmSize') {
        $property = $saved.PSObject.Properties[$name]
        if ($property -and $null -ne $property.Value -and $property.Value -isnot [string]) {
            throw "Deployment setting '$name' must be a string."
        }
        $configuration[$name] = if ($property) { [string]$property.Value } else { '' }
    }
    if (-not $configuration.hostVmSize) { $configuration.hostVmSize = 'Standard_E8s_v6' }
    return $configuration
}

function Read-DeploymentSetting {
    param([string]$Name, [string]$Label, [string]$DefaultValue)

    do {
        $prompt = if ($DefaultValue) { "$Label [$DefaultValue]" } else { $Label }
        $answer = Read-Host $prompt
        $value = if ([string]::IsNullOrWhiteSpace($answer)) { $DefaultValue } else { $answer.Trim() }
        if (Test-DeploymentInput -Name $Name -Value $value) { return $value }
        Write-Host "Invalid $Label. Enter a value matching the displayed format." -ForegroundColor Yellow
    } while ($true)
}

function Write-DeploymentJson {
    param([string]$Path, [object]$Value)

    $fullPath = [IO.Path]::GetFullPath($Path)
    $directory = Split-Path -Parent $fullPath
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $temporary = Join-Path $directory ([guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temporary, ($Value | ConvertTo-Json -Depth 30) + "`n", (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $temporary -Destination $fullPath -Force
    }
    finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
    }
}

function Invoke-DeploymentAz {
    param([string]$SubscriptionId, [string[]]$Arguments)

    $result = & az @Arguments --subscription $SubscriptionId --only-show-errors
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI failed (exit $LASTEXITCODE): $($Arguments[0..([Math]::Min(2, $Arguments.Count - 1))] -join ' '). Review the Azure error above."
    }
    return ($result | Out-String).Trim()
}

function Get-DeploymentVmResource {
    param([string]$SubscriptionId, [string]$ResourceId)

    $vm = Invoke-DeploymentAz -SubscriptionId $SubscriptionId -Arguments @('vm', 'show', '--ids', $ResourceId, '-o', 'json') | ConvertFrom-Json
    # Compute CLI output is flattened; retain the resource envelope used by checkpoint verification.
    return [pscustomobject]@{
        id = $vm.id
        location = $vm.location
        tags = $vm.tags
        properties = $vm
    }
}

function Get-FoundationResources {
    param([string]$Prefix)

    return [ordered]@{
        vnet = @{ name = "vnet-$Prefix"; type = 'Microsoft.Network/virtualNetworks'; apiVersion = '2024-05-01' }
        natIp = @{ name = "pip-$Prefix-nat"; type = 'Microsoft.Network/publicIPAddresses'; apiVersion = '2024-05-01' }
        nat = @{ name = "nat-$Prefix"; type = 'Microsoft.Network/natGateways'; apiVersion = '2024-05-01' }
        bastionIp = @{ name = "pip-$Prefix-bastion"; type = 'Microsoft.Network/publicIPAddresses'; apiVersion = '2024-05-01' }
        bastion = @{ name = "bas-$Prefix"; type = 'Microsoft.Network/bastionHosts'; apiVersion = '2024-05-01' }
        workspace = @{ name = "law-$Prefix"; type = 'Microsoft.OperationalInsights/workspaces'; apiVersion = '2023-09-01' }
    }

}

function Build-DeploymentTemplate {
    param([string]$SourcePath, [string]$OutputPath)

    if (Get-Command bicep -ErrorAction SilentlyContinue) {
        & bicep build $SourcePath --outfile $OutputPath
    }
    else {
        & az bicep build --file $SourcePath --outfile $OutputPath --only-show-errors
    }
    if ($LASTEXITCODE -ne 0) { throw 'Bicep compilation failed. Install Bicep (standalone or az bicep install), then retry.' }
}

function Read-HostDeploymentPassword {
    param([string]$PasswordLabel = 'New host labadmin password')

    Write-Host 'Keep the labadmin password in your password manager. It is not saved in deployment defaults/state.'
    $password = Read-Host "$PasswordLabel (16-123 characters; at least 3 of uppercase/lowercase/digit/symbol)" -AsSecureString
    $confirmation = Read-Host "Confirm $PasswordLabel" -AsSecureString
    $first = [IntPtr]::Zero
    $second = [IntPtr]::Zero
    try {
        $first = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($password)
        $second = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($confirmation)
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($first)
        if ($plain -cne [Runtime.InteropServices.Marshal]::PtrToStringBSTR($second)) { throw 'Passwords do not match.' }
        $categories = @('[A-Z]', '[a-z]', '[0-9]', '[^A-Za-z0-9]' | Where-Object { $plain -cmatch $_ }).Count
        if ($plain.Length -lt 16 -or $plain.Length -gt 123 -or $categories -lt 3 -or $plain -match 'labadmin') {
            throw 'Password must be 16-123 characters, use at least 3 character categories, and not contain labadmin.'
        }
        return $password
    }
    catch {
        if ($password) { $password.Dispose() }
        throw
    }
    finally {
        if ($first -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($first) }
        if ($second -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($second) }
        $plain = $null
        if ($confirmation) { $confirmation.Dispose() }
    }
}

function New-DeploymentPrivateDirectory {
    if ($env:OS -ne 'Windows_NT') {
        $directory = Join-Path ([IO.Path]::GetTempPath()) ('ArcMonitorDeployment-' + [guid]::NewGuid().ToString('N'))
        & mkdir -m 700 -- $directory
        if ($LASTEXITCODE -ne 0) { throw 'Cannot create the temporary credential directory with owner-only permissions.' }
        return $directory
    }
    $directory = Join-Path $env:LOCALAPPDATA ("ArcMonitorDeployment\Private\" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    try {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        & icacls.exe $directory /inheritance:r /grant:r "*${sid}:(OI)(CI)F" '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Cannot restrict the temporary credential directory ACL.' }
        return $directory
    }
    catch {
        Remove-Item -LiteralPath $directory -Force
        throw
    }
}
