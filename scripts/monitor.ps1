[CmdletBinding()]
param(
    [switch]$Once
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $root 'modules\SilentUpdate\SilentUpdate.psd1'
if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
    $sourceModulePath = Join-Path $root 'src\SilentUpdate\SilentUpdate.psd1'
    if (Test-Path -LiteralPath $sourceModulePath -PathType Leaf) {
        $modulePath = $sourceModulePath
    }
}

try {
    Import-Module -Name $modulePath -Force -ErrorAction Stop
    Initialize-SUEnvironment -RootPath $root
    $exitCode = Start-SUMonitor -Once:$Once
    exit ([int]$exitCode)
}
catch {
    try {
        Initialize-SUEnvironment -RootPath $root
        Write-SULog -Event 'monitor_error' -Level 'ERROR' -Data @{ error = $_.Exception.Message; type = $_.Exception.GetType().FullName }
    }
    catch { }
    exit 1
}
