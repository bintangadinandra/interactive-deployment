param(
    [Parameter(Mandatory=$true)][string]$MediaPath,
    [ValidateSet('EnterpriseCore','Developer')][string]$SqlEdition='EnterpriseCore'
)
. "$PSScriptRoot\guest-sql.ps1"
if (Get-Service MSSQLSERVER -ErrorAction SilentlyContinue) {
    $existing=Invoke-LabSql "SELECT SERVERPROPERTY('Edition') AS Edition,SERVERPROPERTY('ProductMajorVersion') AS Major;"
    Assert-LabSql2019Edition -Edition $existing.Edition -Major $existing.Major -SqlEdition $SqlEdition
    Write-Output 'Matching SQL already installed; no setup or restart performed.'
    return
}
if($SqlEdition -eq 'Developer'){Write-Warning 'SQL Server Developer is for non-production development/testing only. No SQL Arc PAYG enrollment is performed.'}
foreach($path in 'E:\SQLData','E:\TempDB','E:\SQLBackup','L:\SQLLog'){
    New-Item -ItemType Directory -Path $path -Force | Out-Null
}
$setup=Join-Path $MediaPath 'setup.exe'
$sig=Get-AuthenticodeSignature $setup
if($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation'){throw 'Invalid SQL installer signature.'}
$versionInfo=(Get-Item $setup).VersionInfo
$productVersion=$null
if (-not [version]::TryParse($versionInfo.ProductVersion,[ref]$productVersion) -or $productVersion.Major -lt 15) {
    throw "Setup product version '$($versionInfo.ProductVersion)' must be SQL Server 2019 or newer (major 15+); file version '$($versionInfo.FileVersion)'. No installation performed."
}
if ($productVersion.Major -gt 15) { Write-Warning "Using SQL Server setup $productVersion instead of the original SQL Server 2019 lab baseline." }
$args=@('/QUIET','/ACTION=Install','/FEATURES=SQLENGINE','/INSTANCENAME=MSSQLSERVER',
    '/INSTANCEID=MSSQLSERVER','/IACCEPTSQLSERVERLICENSETERMS','/UpdateEnabled=False',
    '/SQLSVCACCOUNT="NT Service\MSSQLSERVER"','/SQLSVCSTARTUPTYPE=Automatic',
    '/AGTSVCACCOUNT="NT Service\SQLSERVERAGENT"','/AGTSVCSTARTUPTYPE=Automatic',
    '/SQLSYSADMINACCOUNTS="SQL2019-GUEST\labadmin" "NT AUTHORITY\SYSTEM"',
    '/SQLCOLLATION=SQL_Latin1_General_CP1_CI_AS','/SQLUSERDBDIR="E:\SQLData"',
    '/SQLUSERDBLOGDIR="L:\SQLLog"','/SQLTEMPDBDIR="E:\TempDB"',
    '/SQLTEMPDBLOGDIR="L:\SQLLog"','/SQLBACKUPDIR="E:\SQLBackup"',
    '/SQLTEMPDBFILECOUNT=4','/SQLTEMPDBFILESIZE=64','/SQLTEMPDBFILEGROWTH=64',
    '/SQLTEMPDBLOGFILESIZE=64','/SQLTEMPDBLOGFILEGROWTH=64',
    '/SQLSVCINSTANTFILEINIT=True','/TCPENABLED=1','/NPENABLED=0')
$p=Start-Process $setup -ArgumentList $args -Wait -PassThru
if($p.ExitCode -notin 0,3010){throw "SQL setup failed ($($p.ExitCode)); inspect Setup Bootstrap Summary.txt."}
Set-Service MSSQLSERVER -StartupType Automatic
Set-Service SQLSERVERAGENT -StartupType Automatic
Start-Service MSSQLSERVER
Start-Service SQLSERVERAGENT
Invoke-LabSql "EXEC sp_configure 'show advanced options',1; RECONFIGURE; EXEC sp_configure 'max server memory (MB)',8192; RECONFIGURE;"
$check=Invoke-LabSql "SELECT SERVERPROPERTY('Edition') AS Edition,SERVERPROPERTY('ProductVersion') AS Version,SERVERPROPERTY('ProductMajorVersion') AS Major;"
Assert-LabSql2019Edition -Edition $check.Edition -Major $check.Major -SqlEdition $SqlEdition
$check | Add-Member -NotePropertyName RestartRequired -NotePropertyValue ($p.ExitCode -eq 3010)
$check
if($p.ExitCode -eq 3010){Write-Warning 'Setup requests a restart: restart the guest in a planned maintenance window; no automatic reboot was performed.'}
