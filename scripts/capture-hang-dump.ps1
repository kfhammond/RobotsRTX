param(
    [string]$ProcessName = 'Robots',
    [string]$OutputDir = 'install-rtx/diagnostics/hang-dumps',
    [bool]$WaitForNotResponding = $true,
    [int]$MaxWaitSeconds = 300,
    [int]$PollIntervalSeconds = 1
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
Set-Location $repoRoot

$proc = Get-Process -Name $ProcessName -ErrorAction Stop | Select-Object -First 1

if ($MaxWaitSeconds -lt 1) {
    throw "MaxWaitSeconds must be >= 1"
}

if ($PollIntervalSeconds -lt 1) {
    throw "PollIntervalSeconds must be >= 1"
}

$absoluteOutputDir = if ([System.IO.Path]::IsPathRooted($OutputDir)) {
    $OutputDir
} else {
    Join-Path $repoRoot $OutputDir
}

New-Item -ItemType Directory -Path $absoluteOutputDir -Force | Out-Null

$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$dumpPath = Join-Path $absoluteOutputDir ("{0}-hang-{1}-{2}.dmp" -f $ProcessName, $proc.Id, $timestamp)

if ($WaitForNotResponding) {
    $deadline = (Get-Date).AddSeconds($MaxWaitSeconds)
    Write-Host ("Waiting for {0} (PID {1}) to become non-responsive (timeout: {2}s)..." -f $proc.ProcessName, $proc.Id, $MaxWaitSeconds)

    while ($true) {
        $proc.Refresh()

        if ($proc.HasExited) {
            throw ("Process exited before becoming non-responsive: {0} (PID {1})" -f $proc.ProcessName, $proc.Id)
        }

        if (-not $proc.Responding) {
            # Confirm state over multiple polls to avoid transient false negatives.
            $stableChecks = 0

            while ($stableChecks -lt 3) {
                Start-Sleep -Seconds $PollIntervalSeconds
                $proc.Refresh()

                if ($proc.HasExited) {
                    throw ("Process exited while confirming non-responsive state: {0} (PID {1})" -f $proc.ProcessName, $proc.Id)
                }

                if (-not $proc.Responding) {
                    $stableChecks++
                }
                else {
                    $stableChecks = 0
                    break
                }
            }

            if ($stableChecks -ge 3) {
                Write-Host ("Non-responsive state confirmed for {0} (PID {1})." -f $proc.ProcessName, $proc.Id)
                break
            }
        }

        if ((Get-Date) -ge $deadline) {
            throw ("Timed out after {0}s waiting for non-responsive state. Use -WaitForNotResponding `$false for an immediate dump." -f $MaxWaitSeconds)
        }

        Start-Sleep -Seconds $PollIntervalSeconds
    }
}

if (-not ("MiniDumpNative" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class MiniDumpNative {
    [Flags]
    public enum MINIDUMP_TYPE : uint {
        MiniDumpNormal = 0x00000000,
        MiniDumpWithDataSegs = 0x00000001,
        MiniDumpWithFullMemory = 0x00000002,
        MiniDumpWithHandleData = 0x00000004,
        MiniDumpWithThreadInfo = 0x00001000
    }

    [DllImport("Dbghelp.dll", SetLastError = true)]
    private static extern bool MiniDumpWriteDump(
        IntPtr hProcess,
        uint processId,
        SafeHandle hFile,
        MINIDUMP_TYPE dumpType,
        IntPtr exceptionParam,
        IntPtr userStreamParam,
        IntPtr callbackParam);

    public static void WriteFullDump(int processId, string outputPath) {
        using (var process = Process.GetProcessById(processId))
        using (var fs = new FileStream(outputPath, FileMode.Create, FileAccess.ReadWrite, FileShare.None)) {
            var dumpType = MINIDUMP_TYPE.MiniDumpWithFullMemory |
                           MINIDUMP_TYPE.MiniDumpWithDataSegs |
                           MINIDUMP_TYPE.MiniDumpWithHandleData |
                           MINIDUMP_TYPE.MiniDumpWithThreadInfo;

            if (!MiniDumpWriteDump(process.Handle, (uint)processId, fs.SafeFileHandle, dumpType, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "MiniDumpWriteDump failed");
            }
        }
    }
}
"@
}

Write-Host ("Capturing full dump for {0} (PID {1})..." -f $proc.ProcessName, $proc.Id)
[MiniDumpNative]::WriteFullDump($proc.Id, $dumpPath)

if (-not (Test-Path $dumpPath)) {
    throw "Dump capture command returned, but no dump file was created at: $dumpPath"
}

$dumpInfo = Get-Item $dumpPath
Write-Host ("Dump captured: {0} ({1:N0} bytes)" -f $dumpInfo.FullName, $dumpInfo.Length)
