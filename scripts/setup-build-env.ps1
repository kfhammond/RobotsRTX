[CmdletBinding()]
param(
  [switch]$InstallMissingPythonTools = $true
)

$ErrorActionPreference = "Stop"

function Add-PathIfExists {
  param(
    [Parameter(Mandatory = $true)]
    [string]$PathToAdd
  )

  if ((Test-Path $PathToAdd) -and -not (($env:PATH -split ';') -contains $PathToAdd)) {
    $env:PATH = "$PathToAdd;$env:PATH"
  }
}

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = (Resolve-Path (Join-Path $scriptRoot "..")).Path
$installRtxDir = Join-Path $repoRoot "install-rtx"

if (-not (Test-Path $installRtxDir)) {
  throw "Missing install target directory: $installRtxDir"
}

if (-not (Get-Command py -ErrorAction SilentlyContinue)) {
  throw "Python launcher 'py' was not found. Install Python 3.9+ first."
}

$pythonUserScripts = (& py -c "import sysconfig; print(sysconfig.get_path('scripts', 'nt_user'))").Trim()
if (-not [string]::IsNullOrWhiteSpace($pythonUserScripts)) {
  Add-PathIfExists -PathToAdd $pythonUserScripts
}

if ($InstallMissingPythonTools) {
  if (-not (Get-Command meson -ErrorAction SilentlyContinue)) {
    Write-Host "Installing meson into user Python environment..."
    & py -m pip install --user meson
    if ($LASTEXITCODE -ne 0) {
      throw "Failed to install meson."
    }
  }

  if (-not (Get-Command ninja -ErrorAction SilentlyContinue)) {
    Write-Host "Installing ninja into user Python environment..."
    & py -m pip install --user ninja
    if ($LASTEXITCODE -ne 0) {
      throw "Failed to install ninja."
    }
  }

  $pythonUserScripts = (& py -c "import sysconfig; print(sysconfig.get_path('scripts', 'nt_user'))").Trim()
  if (-not [string]::IsNullOrWhiteSpace($pythonUserScripts)) {
    Add-PathIfExists -PathToAdd $pythonUserScripts
  }
}

$mesonCmd = Get-Command meson -ErrorAction SilentlyContinue
$ninjaCmd = Get-Command ninja -ErrorAction SilentlyContinue
if (-not $mesonCmd -or -not $ninjaCmd) {
  throw "Meson or Ninja are still unavailable on PATH."
}

$vsWhere = Get-Command vswhere.exe -ErrorAction SilentlyContinue
if ($vsWhere) {
  $vsWherePath = $vsWhere.Source
} else {
  $vsWherePath = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
}

if (-not (Test-Path $vsWherePath)) {
  throw "vswhere.exe not found. Install Visual Studio 2019/2022 or Build Tools."
}

$vsInstallPath = (& $vsWherePath -latest -products * -requires Microsoft.Component.MSBuild -property installationPath).Trim()
if ([string]::IsNullOrWhiteSpace($vsInstallPath)) {
  throw "Could not find a Visual Studio installation with MSBuild."
}

$msbuildPath = Join-Path $vsInstallPath "MSBuild\Current\Bin\MSBuild.exe"
if (-not (Test-Path $msbuildPath)) {
  throw "MSBuild not found at expected path: $msbuildPath"
}

Add-PathIfExists -PathToAdd (Split-Path -Parent $msbuildPath)

if (-not $env:VULKAN_SDK) {
  $vulkanSdkRoot = "C:\VulkanSDK"
  if (Test-Path $vulkanSdkRoot) {
    $latestSdk = Get-ChildItem -Path $vulkanSdkRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1
    if ($latestSdk) {
      $env:VULKAN_SDK = $latestSdk.FullName
      Add-PathIfExists -PathToAdd (Join-Path $env:VULKAN_SDK "Bin")
    }
  }
}

$env:ROBOTSRTX_REPO_ROOT = $repoRoot
$env:ROBOTSRTX_INSTALL_RTX = $installRtxDir
$env:ROBOTSRTX_MSBUILD = $msbuildPath

Write-Host "Environment configured."
Write-Host "Repo root: $repoRoot"
Write-Host "Install root: $installRtxDir"
Write-Host "Meson: $($mesonCmd.Source)"
Write-Host "Ninja: $($ninjaCmd.Source)"
Write-Host "MSBuild: $msbuildPath"

if ($env:VULKAN_SDK) {
  Write-Host "VULKAN_SDK: $($env:VULKAN_SDK)"
} else {
  Write-Warning "VULKAN_SDK is not set. If dxvk-remix fails to configure, install Vulkan SDK and reopen PowerShell."
}