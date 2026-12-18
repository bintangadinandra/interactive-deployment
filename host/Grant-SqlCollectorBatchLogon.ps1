[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$ExpectedHostName)
$ErrorActionPreference = 'Stop'
if ($env:COMPUTERNAME -ne $ExpectedHostName) { throw "Run on Hyper-V host $ExpectedHostName." }
$credential = Get-Credential -UserName 'SQL2019-GUEST\labadmin' -Message 'SQL guest administrator password'
if (-not $credential) { throw 'Credential prompt cancelled.' }
try {
    Invoke-Command -VMName SQL2019-GUEST -Credential $credential -ScriptBlock {
        $ErrorActionPreference = 'Stop'
        if ($env:COMPUTERNAME -ne 'SQL2019-GUEST') { throw 'Unexpected guest identity.' }
        $user = Get-LocalUser -Name HvSqlCollector
        if (-not $user.Enabled) { throw 'HvSqlCollector is disabled. Investigate before granting rights.' }
        $task = Get-ScheduledTask -TaskName HV-SQL-Memory-Collector
        $principal = New-Object Security.Principal.NTAccount($task.Principal.UserId)
        if ($principal.Translate([Security.Principal.SecurityIdentifier]).Value -ne $user.SID.Value) {
            throw 'Collector task is configured for a different account. No permissions changed.'
        }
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
        Write-Host 'Granted batch logon to SQL2019-GUEST\HvSqlCollector only. Existing allow/deny rules and passwords are unchanged.'
        Start-ScheduledTask -TaskName HV-SQL-Memory-Collector
        for ($i = 0; $i -lt 6; $i++) {
            Start-Sleep -Seconds 5
            $task = Get-ScheduledTask -TaskName HV-SQL-Memory-Collector
            if ($task.State -eq 'Running') {
                Write-Host 'Collector task is Running. Rerun checkpoint 8 to verify fresh telemetry and save completion.'
                return
            }
        }
        $info = Get-ScheduledTaskInfo -TaskName HV-SQL-Memory-Collector
        throw ("Batch logon was granted, but collector state is {0}; LastTaskResult=0x{1:X8}. Inspect task History. Deny batch-logon rules or organization policy may override the grant; no deny rules were removed." -f $task.State, [long]$info.LastTaskResult)
    }
}
finally { $credential.Password.Dispose() }
