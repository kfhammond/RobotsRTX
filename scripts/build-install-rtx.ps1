[CmdletBinding()]
param(
  [ValidateSet("release", "debugoptimized", "debug")]
  [string]$DxvkBuildFlavor = "release",

  [switch]$SkipDxvkBuild,

  [switch]$SkipBridgeBuild,

  [switch]$NoResetInstallRtx,

  [switch]$SkipDxwrapperBuild
)

$ErrorActionPreference = "Stop"

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = (Resolve-Path (Join-Path $scriptRoot "..")).Path

& (Join-Path $scriptRoot "setup-build-env.ps1")

$installBaseDir = Join-Path $repoRoot "install"
$installRtxDir = Join-Path $repoRoot "install-rtx"
$dxvkRoot = Join-Path $repoRoot "dxvk-remix"
$bridgeRoot = Join-Path $dxvkRoot "bridge"
$dxwrapperRoot = Join-Path $repoRoot "dxwrapper"

if (-not (Test-Path $installBaseDir)) {
  throw "Missing base install directory: $installBaseDir"
}
if (-not (Test-Path $installRtxDir)) {
  throw "Missing install target directory: $installRtxDir"
}
if (-not (Test-Path $dxvkRoot)) {
  throw "Missing dxvk-remix folder: $dxvkRoot"
}
if (-not (Test-Path $bridgeRoot)) {
  throw "Missing dxvk-remix bridge folder: $bridgeRoot"
}
if (-not (Test-Path $dxwrapperRoot)) {
  throw "Missing dxwrapper folder: $dxwrapperRoot"
}

Write-Host "Syncing recursive submodules..."
& git -C $dxvkRoot submodule update --init --recursive
if ($LASTEXITCODE -ne 0) {
  throw "Failed to initialize dxvk-remix recursive submodules."
}

& git -C $dxwrapperRoot submodule update --init --recursive
if ($LASTEXITCODE -ne 0) {
  throw "Failed to initialize dxwrapper recursive submodules."
}

$dxvkBuildSubDir = switch ($DxvkBuildFlavor) {
  "debug" { "_Comp64Debug" }
  "debugoptimized" { "_Comp64DebugOptimized" }
  default { "_Comp64Release" }
}

$bridgeBuildSubDirX64 = switch ($DxvkBuildFlavor) {
  "debug" { "_compDebug_x64" }
  "debugoptimized" { "_compDebugOptimized_x64" }
  default { "_compRelease_x64" }
}

$bridgeBuildSubDirX86 = switch ($DxvkBuildFlavor) {
  "debug" { "_compDebug_x86" }
  "debugoptimized" { "_compDebugOptimized_x86" }
  default { "_compRelease_x86" }
}

if (-not $SkipDxvkBuild) {
  Write-Host "Building dxvk-remix ($DxvkBuildFlavor)..."
  Push-Location $dxvkRoot
  try {
    & (Join-Path $dxvkRoot "build_dxvk.ps1") -BuildFlavour $DxvkBuildFlavor -BuildSubDir $dxvkBuildSubDir -Backend ninja -EnableTracy false
    if ($LASTEXITCODE -ne 0) {
      throw "dxvk-remix build failed with exit code $LASTEXITCODE."
    }
  }
  finally {
    Pop-Location
  }
}

if (-not $SkipBridgeBuild) {
  Write-Host "Building RTX Remix bridge ($DxvkBuildFlavor, x64 + x86)..."
  Push-Location $bridgeRoot
  try {
    . .\build_bridge.ps1

    Build -Platform x64 -BuildFlavour $DxvkBuildFlavor -BuildSubDir $bridgeBuildSubDirX64
    if ($LASTEXITCODE -ne 0) {
      throw "bridge x64 build failed with exit code $LASTEXITCODE."
    }

    Build -Platform x86 -BuildFlavour $DxvkBuildFlavor -BuildSubDir $bridgeBuildSubDirX86
    if ($LASTEXITCODE -ne 0) {
      throw "bridge x86 build failed with exit code $LASTEXITCODE."
    }
  }
  finally {
    Pop-Location
  }
}

$dxvkOutputDir = Join-Path $dxvkRoot "_output"
if (-not (Test-Path $dxvkOutputDir)) {
  throw "dxvk-remix output folder was not produced: $dxvkOutputDir"
}

$bridgeOutputDir = Join-Path $bridgeRoot "_output"
if (-not (Test-Path $bridgeOutputDir)) {
  throw "bridge output folder was not produced: $bridgeOutputDir"
}

$stagingDir = Join-Path $repoRoot ".rtx-x86-stage"
if (Test-Path $stagingDir) {
  Remove-Item -Path $stagingDir -Recurse -Force
}
New-Item -Path $stagingDir -ItemType Directory | Out-Null

$stagingTrexDir = Join-Path $stagingDir ".trex"
New-Item -Path $stagingTrexDir -ItemType Directory | Out-Null

Write-Host "Staging x86 Remix package layout..."
Copy-Item -Path (Join-Path $dxvkRoot "artifacts_readme.txt") -Destination (Join-Path $stagingDir "artifacts_readme.txt") -Force

Get-ChildItem -Path $dxvkOutputDir -File |
  Where-Object { $_.Extension -in ".dll", ".pdb" } |
  Copy-Item -Destination $stagingTrexDir -Force

$dxvkUsdDir = Join-Path $dxvkOutputDir "usd"
if (Test-Path $dxvkUsdDir) {
  Copy-Item -Path $dxvkUsdDir -Destination (Join-Path $stagingTrexDir "usd") -Recurse -Force
}

$bridgeRootFiles = Get-ChildItem -Path $bridgeOutputDir -File |
  Where-Object { $_.Extension -in ".dll", ".exe", ".pdb", ".txt" }
foreach ($bridgeFile in $bridgeRootFiles) {
  Copy-Item -Path $bridgeFile.FullName -Destination (Join-Path $stagingDir $bridgeFile.Name) -Force
}
$bridgeTrexDir = Join-Path $bridgeOutputDir ".trex"
if (Test-Path $bridgeTrexDir) {
  Copy-Item -Path $bridgeTrexDir -Destination $stagingDir -Recurse -Force
}

if (-not $NoResetInstallRtx) {
  Write-Host "Resetting install-rtx from install baseline..."
  Get-ChildItem -Path $installRtxDir -Force | Remove-Item -Recurse -Force
  Copy-Item -Path (Join-Path $installBaseDir "*") -Destination $installRtxDir -Recurse -Force
}

Write-Host "Deploying staged Remix package to $installRtxDir ..."
Copy-Item -Path (Join-Path $stagingDir "*") -Destination $installRtxDir -Recurse -Force
$stagedTrexDir = Join-Path $stagingDir ".trex"
if (Test-Path $stagedTrexDir) {
  Copy-Item -Path $stagedTrexDir -Destination $installRtxDir -Recurse -Force
}

if (Test-Path $stagingDir) {
  Remove-Item -Path $stagingDir -Recurse -Force
}

if (-not $SkipDxwrapperBuild) {
  Write-Host "Building dxwrapper (Release|Win32)..."
  $msbuildPath = $env:ROBOTSRTX_MSBUILD
  if (-not $msbuildPath -or -not (Test-Path $msbuildPath)) {
    throw "MSBuild path is not set. Run scripts/setup-build-env.ps1 first."
  }

  Push-Location $dxwrapperRoot
  $previousCl = $null
  try {
    # Force intrin.h so DDrawCompat SIMD helpers compile cleanly on newer MSVC setups.
    $previousCl = $env:CL
    if ([string]::IsNullOrWhiteSpace($previousCl)) {
      $env:CL = "/FIintrin.h"
    }
    else {
      $env:CL = "/FIintrin.h $previousCl"
    }

    & $msbuildPath ".\dxwrapper.vcxproj" "/m" "/p:Configuration=Release" "/p:Platform=Win32"
    if ($LASTEXITCODE -ne 0) {
      throw "dxwrapper Release build failed with exit code $LASTEXITCODE."
    }

    if ($null -ne $previousCl) {
      $env:CL = $previousCl
    }
    else {
      Remove-Item Env:CL -ErrorAction SilentlyContinue
    }

    & $msbuildPath ".\Stub\stub.vcxproj" "/m" "/p:Configuration=Release" "/p:Platform=Win32" "/p:SolutionDir=$dxwrapperRoot\\"
    if ($LASTEXITCODE -ne 0) {
      throw "dxwrapper stub Release build failed with exit code $LASTEXITCODE."
    }
  }
  finally {
    if ($null -ne $previousCl) {
      $env:CL = $previousCl
    }
    else {
      Remove-Item Env:CL -ErrorAction SilentlyContinue
    }
    Pop-Location
  }

  $dxwrapperReleaseDir = Join-Path $dxwrapperRoot "bin\Release"
  $dxwrapperBuildDir = Join-Path $dxwrapperReleaseDir "Build"

  if (-not (Test-Path $dxwrapperBuildDir)) {
    throw "dxwrapper build output was not produced: $dxwrapperBuildDir"
  }

  Write-Host "Deploying dxwrapper package to $installRtxDir ..."
  Copy-Item -Path (Join-Path $dxwrapperBuildDir "dxwrapper.dll") -Destination (Join-Path $installRtxDir "dxwrapper.dll") -Force
  Copy-Item -Path (Join-Path $dxwrapperBuildDir "dxwrapper.ini") -Destination (Join-Path $installRtxDir "dxwrapper.ini") -Force
  Copy-Item -Path (Join-Path $dxwrapperBuildDir "AllSettings.ini") -Destination (Join-Path $installRtxDir "AllSettings.ini") -Force
  Copy-Item -Path (Join-Path $dxwrapperBuildDir "Stub") -Destination (Join-Path $installRtxDir "Stub") -Recurse -Force
}

Write-Host "Build and deploy complete."
Write-Host "install-rtx folder: $installRtxDir"
