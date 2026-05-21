param(
    [string]$ProcessName = 'Robots',
    [string]$ExePath = 'install-rtx/Robots.exe',
    [string]$BridgeConfigPath = 'install-rtx/.trex/bridge.conf',
    [string]$ResultsDir = 'install-rtx/diagnostics',
    [int]$RunSeconds = 120,
    [int]$EscDelaySeconds = 12,
    [bool]$TemporarilyDisableCompatLayer = $true
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($RunSeconds -lt 10) {
    throw "RunSeconds must be >= 10"
}

if ($EscDelaySeconds -lt 1 -or $EscDelaySeconds -ge $RunSeconds) {
    throw "EscDelaySeconds must be >= 1 and < RunSeconds"
}

$repoRoot = Split-Path -Parent $PSScriptRoot
Set-Location $repoRoot

$exeAbsolutePath = if ([System.IO.Path]::IsPathRooted($ExePath)) { $ExePath } else { Join-Path $repoRoot $ExePath }
$bridgeConfigAbsolutePath = if ([System.IO.Path]::IsPathRooted($BridgeConfigPath)) { $BridgeConfigPath } else { Join-Path $repoRoot $BridgeConfigPath }
$resultsAbsoluteDir = if ([System.IO.Path]::IsPathRooted($ResultsDir)) { $ResultsDir } else { Join-Path $repoRoot $ResultsDir }

if (-not (Test-Path $exeAbsolutePath)) {
    throw "Game executable not found: $exeAbsolutePath"
}

if (-not (Test-Path $bridgeConfigAbsolutePath)) {
    throw "Bridge config not found: $bridgeConfigAbsolutePath"
}

New-Item -ItemType Directory -Path $resultsAbsoluteDir -Force | Out-Null

$bridgeConfigOriginal = Get-Content -Path $bridgeConfigAbsolutePath -Raw
$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$resultsPath = Join-Path $resultsAbsoluteDir ("esc-skip-sweep-{0}.csv" -f $timestamp)

$compatLayersRegPath = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
$compatLayerOriginalValue = $null

$scenarios = @(
    [pscustomobject]@{
        Name = 'current'
        Overrides = @{}
    },
    [pscustomobject]@{
        Name = 'messagePumpAndHooks'
        Overrides = @{
            'client.hookMessagePump' = 'True'
            'client.overrideCustomWinHooks' = 'True'
        }
    },
    [pscustomobject]@{
        Name = 'keyboardForwardAlways'
        Overrides = @{
            'client.DirectInput.forward.keyboardPolicy' = '3'
            'client.DirectInput.forward.mousePolicy' = '1'
        }
    },
    [pscustomobject]@{
        Name = 'messagePumpPlusKeyboardForward'
        Overrides = @{
            'client.hookMessagePump' = 'True'
            'client.overrideCustomWinHooks' = 'True'
            'client.DirectInput.forward.keyboardPolicy' = '3'
            'client.DirectInput.forward.mousePolicy' = '1'
        }
    }
)

function Set-BridgeConfigScenario {
    param(
        [Parameter(Mandatory = $true)]
        [string]$BaseContent,

        [Parameter(Mandatory = $true)]
        [hashtable]$Overrides,

        [Parameter(Mandatory = $true)]
        [string]$ScenarioName,

        [Parameter(Mandatory = $true)]
        [string]$ConfigPath
    )

    $content = $BaseContent.TrimEnd("`r", "`n")

    if ($Overrides.Count -gt 0) {
        $content += "`r`n`r`n# ESC sweep scenario override: $ScenarioName`r`n"
        foreach ($key in $Overrides.Keys) {
            $content += ("{0} = {1}`r`n" -f $key, $Overrides[$key])
        }
    }

    Set-Content -Path $ConfigPath -Value $content -Encoding ASCII
}

function Send-EscapeKey {
    param(
        [Parameter(Mandatory = $true)]
        [int]$ProcessId
    )

    Add-Type -AssemblyName Microsoft.VisualBasic
    Add-Type -AssemblyName System.Windows.Forms

    try {
        [Microsoft.VisualBasic.Interaction]::AppActivate($ProcessId) | Out-Null
    }
    catch {
        # Best effort focus.
    }

    [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
    Start-Sleep -Milliseconds 250
    [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
}

$results = @()

try {
    if ($TemporarilyDisableCompatLayer -and (Test-Path $compatLayersRegPath)) {
        try {
            $compatLayerOriginalValue = Get-ItemPropertyValue -Path $compatLayersRegPath -Name $exeAbsolutePath -ErrorAction Stop
            Remove-ItemProperty -Path $compatLayersRegPath -Name $exeAbsolutePath -ErrorAction SilentlyContinue
            Write-Host "Temporarily disabled AppCompat layer for $exeAbsolutePath"
            Write-Host "Original layer value: $compatLayerOriginalValue"
        }
        catch {
            $compatLayerOriginalValue = $null
        }
    }

    foreach ($scenario in $scenarios) {
        Write-Host ("Running ESC skip scenario: {0}" -f $scenario.Name)

        Set-BridgeConfigScenario -BaseContent $bridgeConfigOriginal -Overrides $scenario.Overrides -ScenarioName $scenario.Name -ConfigPath $bridgeConfigAbsolutePath

        Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

        $launchTime = Get-Date
        $proc = Start-Process -FilePath $exeAbsolutePath -WorkingDirectory (Split-Path -Parent $exeAbsolutePath) -PassThru

        $outcome = 'Unknown'
        $details = ''

        try {
            Start-Sleep -Seconds $EscDelaySeconds
            if (-not (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue)) {
                throw "Process exited before ESC dispatch"
            }

            Send-EscapeKey -ProcessId $proc.Id

            $deadline = (Get-Date).AddSeconds($RunSeconds - $EscDelaySeconds)
            $alive = $true

            while ((Get-Date) -lt $deadline) {
                if (-not (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue)) {
                    $alive = $false
                    break
                }

                Start-Sleep -Milliseconds 500
            }

            if ($alive) {
                $outcome = 'SurvivedAfterEsc'
            }
            else {
                $outcome = 'ExitedAfterEsc'
            }
        }
        catch {
            $outcome = 'ScenarioError'
            $details = $_.Exception.Message
        }

        $endTime = Get-Date
        $procState = Get-Process -Id $proc.Id -ErrorAction SilentlyContinue
        $stillRunning = $null -ne $procState
        $responding = if ($stillRunning) { $procState.Responding } else { $false }
        $cpuSeconds = if ($stillRunning) { [Math]::Round($procState.CPU, 3) } else { $null }

        $results += [pscustomobject]@{
            Scenario = $scenario.Name
            Outcome = $outcome
            Details = $details
            ElapsedSeconds = [int](($endTime - $launchTime).TotalSeconds)
            StillRunningAtEnd = $stillRunning
            RespondingAtEnd = $responding
            CpuSecondsAtEnd = $cpuSeconds
        }

        Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
}
finally {
    Set-Content -Path $bridgeConfigAbsolutePath -Value $bridgeConfigOriginal -Encoding ASCII
    if ($TemporarilyDisableCompatLayer -and $null -ne $compatLayerOriginalValue) {
        New-ItemProperty -Path $compatLayersRegPath -Name $exeAbsolutePath -Value $compatLayerOriginalValue -PropertyType String -Force | Out-Null
        Write-Host "Restored AppCompat layer for $exeAbsolutePath"
    }
    Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

$results | Export-Csv -NoTypeInformation -Encoding ASCII -Path $resultsPath

Write-Host ("ESC skip sweep results written to: {0}" -f $resultsPath)
$results | Format-Table -AutoSize