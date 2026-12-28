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
function Grant-LabSqlCollectorBatchLogon {
    if ($env:COMPUTERNAME -ne 'SQL2019-GUEST') { throw 'Batch logon repair may run only on SQL2019-GUEST.' }
    $user = Get-LocalUser -Name HvSqlCollector -ErrorAction Stop
    if (-not $user.Enabled) { throw 'HvSqlCollector is disabled. No batch-logon rights changed.' }
    if (-not ('ArcMonitor.BatchLogon' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
namespace ArcMonitor {
    public static class BatchLogon {
        [StructLayout(LayoutKind.Sequential)]
        struct Attributes {
            public uint Length;
            public IntPtr RootDirectory, ObjectName;
            public uint Flags;
            public IntPtr SecurityDescriptor, SecurityQualityOfService;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct UnicodeString {
            public ushort Length, MaximumLength;
            public IntPtr Buffer;
        }
        [DllImport("advapi32.dll")]
        static extern uint LsaOpenPolicy(IntPtr system, ref Attributes attributes,
            uint access, out IntPtr policy);
        [DllImport("advapi32.dll")]
        static extern uint LsaAddAccountRights(IntPtr policy, byte[] sid,
            UnicodeString[] rights, uint count);
        [DllImport("advapi32.dll")]
        static extern uint LsaNtStatusToWinError(uint status);
        [DllImport("advapi32.dll")]
        static extern uint LsaClose(IntPtr policy);
        static void Check(uint status) {
            if (status != 0) throw new Win32Exception((int)LsaNtStatusToWinError(status));
        }
        public static void Grant(string sidText) {
            var sid = new SecurityIdentifier(sidText);
            var bytes = new byte[sid.BinaryLength];
            sid.GetBinaryForm(bytes, 0);
            var attributes = new Attributes();
            attributes.Length = (uint)Marshal.SizeOf(typeof(Attributes));
            IntPtr policy = IntPtr.Zero, buffer = IntPtr.Zero;
            try {
                Check(LsaOpenPolicy(IntPtr.Zero, ref attributes, 0x810, out policy));
                const string right = "SeBatchLogonRight";
                buffer = Marshal.StringToHGlobalUni(right);
                var name = new UnicodeString {
                    Length = (ushort)(right.Length * 2),
                    MaximumLength = (ushort)((right.Length + 1) * 2),
                    Buffer = buffer
                };
                Check(LsaAddAccountRights(policy, bytes, new[] { name }, 1));
            } finally {
                if (buffer != IntPtr.Zero) Marshal.FreeHGlobal(buffer);
                if (policy != IntPtr.Zero) Check(LsaClose(policy));
            }
        }
    }
}
'@
    }
    [ArcMonitor.BatchLogon]::Grant($user.SID.Value)
    Write-Host 'Ensured batch logon for SQL2019-GUEST\HvSqlCollector. Existing rights, deny policies and passwords are unchanged.'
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
