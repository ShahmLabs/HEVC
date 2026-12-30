<#
.SYNOPSIS
Contain child processes in a Windows job.
.DESCRIPTION
Validate the host invocation before attaching the process to a kill-on-close job.
.EXAMPLE
Get-Help .\Set-HEVCProcessContainment.ps1 -Full
.NOTES
Name: Set-HEVCProcessContainment.ps1
Component: HEVC
Maintainer: HomeLab
Execution: HEVC worker import
Trigger: HEVC worker import
Parameters: None
Dependencies: PowerShell 7
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Validate the host invocation before attaching the process to a kill-on-close job.
Outputs: Contain child processes in a Windows job.
Logging: Calling process output and errors
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing.
SideEffects: Closing the job terminates its children.
Recovery: Restart through the designated worker launcher.
#>
# HEVC PROCESS CONTAINMENT MODULE
# Windows PowerShell 7+ only. Attach the current process to a Job Object configured
# with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE. Descendants inherit job membership.
# The returned lease is intentionally held for the lifetime of the PowerShell
# process. Do not dispose it while child processes may still be active.

function Invoke-HEVCBackgroundChild([string]$File,[string[]]$Arguments,[scriptblock]$OnLine) {
    $info=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$true
    $info.RedirectStandardError=$true
    foreach($arg in @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$File)+$Arguments){
        $info.ArgumentList.Add($arg)
    }
    $child=[Diagnostics.Process]::Start($info)
    try {
        $errors=$child.StandardError.ReadToEndAsync()
        while($null -ne ($line=$child.StandardOutput.ReadLine())){& $OnLine $line}
        $child.WaitForExit()
        foreach($line in ($errors.GetAwaiter().GetResult() -split '\r?\n')){if($line){& $OnLine $line}}
        return $child.ExitCode
    } finally {$child.Dispose()}
}

function Test-HEVCMemoryAvailable {
    $minimumMiB = 6144
    $snapshot = Join-Path $env:LOCALAPPDATA 'HomeLab\Coordinator\status.json'
    if (Test-Path -LiteralPath $snapshot -PathType Leaf) {
        try {
            $state = Get-Content -LiteralPath $snapshot -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $age = [datetime]::UtcNow - ([datetime]$state.at).ToUniversalTime()
            if ($age.TotalSeconds -ge 0 -and $age.TotalSeconds -lt 180) {
                if ($state.gaming -eq $true -or $state.checks.'Host/Assistant router'.Detail -eq 'busy') {
                    Write-Host 'DEFERRED: game or interactive inference active'
                    return $false
                }
                if ($state.large -eq $true) { $minimumMiB = 8192 }
            }
        } catch {
            Write-Verbose 'HLV unavailable. Using the local memory threshold.'
        }
    }
    $available=[long](Get-CimInstance Win32_OperatingSystem -Property FreePhysicalMemory -ErrorAction Stop).FreePhysicalMemory * 1KB
    if ($available -lt $minimumMiB * 1MB) {
        Write-Host "DEFERRED: only $([math]::Floor($available/1MB)) MiB available, need $minimumMiB MiB before encoding"
        return $false
    }
    return $true
}

function Initialize-HEVCProcessContainment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Coordinator','Worker','GuardedCommit','CleanupLauncher','TorrentCleanup','StagingRetention','TestParent','TestWorker')]
        [string]$Role,
        [Parameter(Mandatory)]
        [string]$ScriptPath
    )

    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'HEVC process containment requires Windows.'
    }
    if ([string]::IsNullOrWhiteSpace($ScriptPath) -or -not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
        throw 'A valid caller script path is required for HEVC process containment.'
    }
    # Do not use Win32_Process.CommandLine here. CIM may return a blank or
    # unavailable CommandLine for an otherwise valid Task Scheduler child,
    # which caused the V6 background fixture to reject its own dedicated
    # pwsh.exe -File process. The .NET runtime exposes this process's parsed
    # argument vector directly and does not depend on WMI permissions/provider.
    $commandArguments = [Environment]::GetCommandLineArgs()
    $fileArgumentIndex = -1
    for ($argumentIndex = 1; $argumentIndex -lt $commandArguments.Length; $argumentIndex++) {
        if ([string]::Equals([string]$commandArguments[$argumentIndex], '-File', [StringComparison]::OrdinalIgnoreCase)) {
            $fileArgumentIndex = $argumentIndex
            break
        }
    }

    $scriptFullPath = [IO.Path]::GetFullPath($ScriptPath)
    $invokedScriptPath = $null
    if ($fileArgumentIndex -ge 0 -and ($fileArgumentIndex + 1) -lt $commandArguments.Length) {
        $invokedScriptPath = [IO.Path]::GetFullPath([string]$commandArguments[$fileArgumentIndex + 1])
    }

    if ([string]::IsNullOrWhiteSpace($invokedScriptPath) -or
        -not [string]::Equals($invokedScriptPath, $scriptFullPath, [StringComparison]::OrdinalIgnoreCase)) {
        $argumentSummary = ($commandArguments | ForEach-Object { [string]$_ }) -join ' | '
        throw "Refusing to attach an interactive PowerShell host to a kill-on-close Job Object. The current process must be executing this exact script through pwsh.exe -File. Parsed arguments: $argumentSummary"
    }

    $existingLease = Get-Variable -Name 'HEVCProcessContainmentLease' -Scope Global -ErrorAction SilentlyContinue
    if ($null -ne $existingLease -and $null -ne $existingLease.Value) {
        $existingInfo = Get-Variable -Name 'HEVCProcessContainmentInfo' -Scope Global -ErrorAction SilentlyContinue
        if ($null -ne $existingInfo) { return $existingInfo.Value }
        return [pscustomobject]@{ Role=$Role; ProcessId=$PID; Limit='JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE'; DescendantsInherit=$true }
    }

    if ($null -eq ('HEVC.ProcessContainment.Native' -as [type])) {
        $native = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace HEVC.ProcessContainment
{
    [StructLayout(LayoutKind.Sequential)]
    internal struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    public sealed class JobLease
    {
        public IntPtr Handle { get; private set; }

        internal JobLease(IntPtr handle)
        {
            Handle = handle;
        }
    }

    public static class Native
    {
        private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000;
        private const uint JOB_OBJECT_LIMIT_JOB_MEMORY = 0x00000200;
        private const int JobObjectExtendedLimitInformation = 9;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateJobObject(IntPtr attributes, string name);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetInformationJobObject(
            IntPtr job, int infoClass, IntPtr info, uint infoLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);

        public static JobLease AttachCurrentProcess(ulong budget)
        {
            IntPtr job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateJobObject failed.");

            IntPtr buffer = IntPtr.Zero;
            try
            {
                JOBOBJECT_EXTENDED_LIMIT_INFORMATION info =
                    new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();

                info.BasicLimitInformation.LimitFlags =
                    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_JOB_MEMORY;
                info.JobMemoryLimit = new UIntPtr(budget);

                int size = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
                buffer = Marshal.AllocHGlobal(size);
                Marshal.StructureToPtr(info, buffer, false);

                if (!SetInformationJobObject(
                    job, JobObjectExtendedLimitInformation, buffer, (uint)size))
                {
                    throw new Win32Exception(
                        Marshal.GetLastWin32Error(),
                        "SetInformationJobObject(KILL_ON_JOB_CLOSE, JOB_MEMORY) failed.");
                }

                if (!AssignProcessToJobObject(job, GetCurrentProcess()))
                {
                    throw new Win32Exception(
                        Marshal.GetLastWin32Error(),
                        "AssignProcessToJobObject failed. Refusing to run without containment.");
                }

                return new JobLease(job);
            }
            catch
            {
                CloseHandle(job);
                throw;
            }
            finally
            {
                if (buffer != IntPtr.Zero)
                    Marshal.FreeHGlobal(buffer);
            }
        }
    }
}
'@
        Add-Type -TypeDefinition $native -Language CSharp -ErrorAction Stop
    }

    $lease = [HEVC.ProcessContainment.Native]::AttachCurrentProcess(4GB)
    $global:HEVCProcessContainmentLease = $lease
    $global:HEVCProcessContainmentInfo = [pscustomobject]@{
        Role = $Role
        ProcessId = $PID
        JobMemoryLimit = 4GB
        JobObjectHandle = ('0x{0:X}' -f $lease.Handle.ToInt64())
        Limit = 'JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE'
        DescendantsInherit = $true
        FailurePolicy = 'Fail closed'
    }

    Write-Host "PROCESS CONTAINMENT ACTIVE: role=$Role PID=$PID KILL_ON_JOB_CLOSE JOB_MEMORY=4GiB"
    return $global:HEVCProcessContainmentInfo
}
