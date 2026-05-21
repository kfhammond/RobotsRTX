param(
    [string]$ProcessName = 'Robots',
    [string]$ExePath = 'install-rtx/Robots.exe',
    [string]$BridgeConfigPath = 'install-rtx/.trex/bridge.conf',
    [string]$ResultsDir = 'install-rtx/diagnostics',
    [int]$RunSeconds = 120,
    [int]$StaticThresholdSeconds = 30,
    [int]$PollIntervalMs = 500,
    [bool]$TemporarilyDisableCompatLayer = $true
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($RunSeconds -lt 1) {
    throw "RunSeconds must be >= 1"
}

if ($StaticThresholdSeconds -lt 1) {
    throw "StaticThresholdSeconds must be >= 1"
}

if ($PollIntervalMs -lt 50) {
    throw "PollIntervalMs must be >= 50"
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

$detectorScriptPath = Join-Path $PSScriptRoot 'capture-on-static-frame.ps1'
if (-not (Test-Path $detectorScriptPath)) {
    throw "Detector script not found: $detectorScriptPath"
}

New-Item -ItemType Directory -Path $resultsAbsoluteDir -Force | Out-Null

$bridgeConfigOriginal = Get-Content -Path $bridgeConfigAbsolutePath -Raw
$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$resultsPath = Join-Path $resultsAbsoluteDir ("menu-stability-sweep-{0}.csv" -f $timestamp)

$compatLayersRegPath = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
$compatLayerOriginalValue = $null

$scenarios = @(
    [pscustomobject]@{
        Name = 'current'
        Overrides = @{}
    },
    [pscustomobject]@{
        Name = 'presentSemaphoreOn'
        Overrides = @{
            'presentSemaphoreEnabled' = 'True'
        }
    },
    [pscustomobject]@{
        Name = 'hookMessagePumpOn'
        Overrides = @{
            'client.hookMessagePump' = 'True'
            'client.overrideCustomWinHooks' = 'True'
        }
    },
    [pscustomobject]@{
        Name = 'directInputForwardActive'
        Overrides = @{
            'client.DirectInput.forward.mousePolicy' = '2'
            'client.DirectInput.forward.keyboardPolicy' = '2'
        }
    },
    [pscustomobject]@{
        Name = 'directInputDisableExclusive'
        Overrides = @{
            'client.DirectInput.disableExclusiveInput' = 'True'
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
        $content += "`r`n`r`n# Sweep scenario override: $ScenarioName`r`n"
        foreach ($key in $Overrides.Keys) {
            $content += ("{0} = {1}`r`n" -f $key, $Overrides[$key])
        }
    }

    Set-Content -Path $ConfigPath -Value $content -Encoding ASCII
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
        Write-Host ("Running scenario: {0}" -f $scenario.Name)

        Set-BridgeConfigScenario -BaseContent $bridgeConfigOriginal -Overrides $scenario.Overrides -ScenarioName $scenario.Name -ConfigPath $bridgeConfigAbsolutePath

        Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

        $launchTime = Get-Date
        $proc = Start-Process -FilePath $exeAbsolutePath -WorkingDirectory (Split-Path -Parent $exeAbsolutePath) -PassThru

        $outcome = 'Unknown'
        $details = ''

        try {
            $detectorResult = & $detectorScriptPath `
                -ProcessName $ProcessName `
                -MaxWaitSeconds $RunSeconds `
                -PollIntervalMs $PollIntervalMs `
                -StaticThresholdSeconds $StaticThresholdSeconds `
                -CaptureDumpOnDetect $false

            $status = if ($detectorResult -is [System.Array]) { $detectorResult[-1].Status } else { $detectorResult.Status }
            if ([string]::IsNullOrWhiteSpace($status)) {
                $status = 'StaticDetected'
            }

            $outcome = $status
        }
        catch {
            $details = $_.Exception.Message

            if ($details -like 'Timed out*') {
                $outcome = 'NoStaticDetected'
            }
            elseif ($details -like 'Process exited*') {
                $outcome = 'ProcessExited'
            }
            else {
                $outcome = 'DetectorError'
            }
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
            RunSeconds = [int](($endTime - $launchTime).TotalSeconds)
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

Write-Host ("Sweep results written to: {0}" -f $resultsPath)
$results | Format-Table -AutoSize