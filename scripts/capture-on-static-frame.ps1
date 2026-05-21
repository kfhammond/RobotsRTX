param(
    [string]$ProcessName = 'Robots',
    [string]$OutputDir = 'install-rtx/diagnostics/hang-dumps',
    [int]$MaxWaitSeconds = 900,
    [int]$PollIntervalMs = 500,
    [int]$StaticThresholdSeconds = 8,
    [bool]$CaptureDumpOnDetect = $true
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($MaxWaitSeconds -lt 1) {
    throw "MaxWaitSeconds must be >= 1"
}

if ($PollIntervalMs -lt 50) {
    throw "PollIntervalMs must be >= 50"
}

if ($StaticThresholdSeconds -lt 1) {
    throw "StaticThresholdSeconds must be >= 1"
}

$repoRoot = Split-Path -Parent $PSScriptRoot
Set-Location $repoRoot

$proc = Get-Process -Name $ProcessName -ErrorAction Stop | Select-Object -First 1

$captureScriptPath = Join-Path $PSScriptRoot 'capture-hang-dump.ps1'
if (-not (Test-Path $captureScriptPath)) {
    throw "Required script not found: $captureScriptPath"
}

if (-not ('WindowCaptureNative' -as [type])) {
    Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @"
using System;
using System.Drawing;
using System.Runtime.InteropServices;

public static class WindowCaptureNative {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    public static bool TryGetWindowRect(IntPtr hWnd, out Rectangle rect) {
        rect = Rectangle.Empty;

        if (hWnd == IntPtr.Zero || IsIconic(hWnd)) {
            return false;
        }

        RECT nativeRect;
        if (!GetWindowRect(hWnd, out nativeRect)) {
            return false;
        }

        int width = nativeRect.Right - nativeRect.Left;
        int height = nativeRect.Bottom - nativeRect.Top;

        if (width < 16 || height < 16) {
            return false;
        }

        rect = new Rectangle(nativeRect.Left, nativeRect.Top, width, height);
        return true;
    }
}
"@
}

if (-not ('ImageHashUtil' -as [type])) {
    Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @"
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Security.Cryptography;

public static class ImageHashUtil {
    public static string ComputeHash(Bitmap bmp) {
        using (var ms = new MemoryStream()) {
            bmp.Save(ms, ImageFormat.Png);
            ms.Position = 0;

            using (var md5 = MD5.Create()) {
                byte[] hash = md5.ComputeHash(ms.ToArray());
                return BitConverter.ToString(hash).Replace("-", "");
            }
        }
    }
}
"@
}

function Get-WindowFrameHash {
    param(
        [Parameter(Mandatory = $true)]
        [System.Diagnostics.Process]$TargetProcess
    )

    $TargetProcess.Refresh()
    $windowHandle = $TargetProcess.MainWindowHandle
    if ($windowHandle -eq [IntPtr]::Zero) {
        return $null
    }

    $rect = [System.Drawing.Rectangle]::Empty
    if (-not [WindowCaptureNative]::TryGetWindowRect($windowHandle, [ref]$rect)) {
        return $null
    }

    $bitmap = New-Object System.Drawing.Bitmap $rect.Width, $rect.Height
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        try {
            $graphics.CopyFromScreen($rect.Location, [System.Drawing.Point]::Empty, $rect.Size)
        }
        finally {
            $graphics.Dispose()
        }

        return [ImageHashUtil]::ComputeHash($bitmap)
    }
    finally {
        $bitmap.Dispose()
    }
}

$deadline = (Get-Date).AddSeconds($MaxWaitSeconds)
$lastHash = $null
$staticStartedAt = $null

Write-Host ("Monitoring {0} (PID {1}) for static frames. Threshold={2}s, Poll={3}ms, Timeout={4}s" -f $proc.ProcessName, $proc.Id, $StaticThresholdSeconds, $PollIntervalMs, $MaxWaitSeconds)

while ($true) {
    $proc.Refresh()

    if ($proc.HasExited) {
        throw ("Process exited before static-frame threshold: {0} (PID {1})" -f $proc.ProcessName, $proc.Id)
    }

    if ((Get-Date) -ge $deadline) {
        throw ("Timed out after {0}s waiting for static-frame threshold" -f $MaxWaitSeconds)
    }

    $hash = Get-WindowFrameHash -TargetProcess $proc
    if ($null -eq $hash) {
        Start-Sleep -Milliseconds $PollIntervalMs
        continue
    }

    if ($hash -eq $lastHash) {
        if ($null -eq $staticStartedAt) {
            $staticStartedAt = Get-Date
        }

        $staticDuration = (Get-Date) - $staticStartedAt
        if ($staticDuration.TotalSeconds -ge $StaticThresholdSeconds) {
            if ($CaptureDumpOnDetect) {
                Write-Host ("Detected static frames for {0:N1}s; capturing dump..." -f $staticDuration.TotalSeconds)
                & $captureScriptPath -ProcessName $ProcessName -OutputDir $OutputDir -WaitForNotResponding $false
            }
            else {
                Write-Host ("Detected static frames for {0:N1}s; not capturing dump (CaptureDumpOnDetect=False)." -f $staticDuration.TotalSeconds)
            }

            return [pscustomobject]@{
                Status = 'StaticDetected'
                ProcessName = $proc.ProcessName
                ProcessId = $proc.Id
                StaticDurationSec = [Math]::Round($staticDuration.TotalSeconds, 1)
                DumpCaptured = $CaptureDumpOnDetect
            }
        }
    }
    else {
        $lastHash = $hash
        $staticStartedAt = Get-Date
    }

    Start-Sleep -Milliseconds $PollIntervalMs
}