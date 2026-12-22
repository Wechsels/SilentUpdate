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
    $loadError = ''
    try { $loadError = [string]$_.Exception.Message } catch { $loadError = 'unknown module load error' }
    try {
        $logDirectory = Join-Path $root 'logs'
        if (-not (Test-Path -LiteralPath $logDirectory)) { [void](New-Item -ItemType Directory -Path $logDirectory -Force) }
        $fallbackLine = '{0} [ERROR] [monitor_module_load_failed] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz'), ($loadError -replace '[\r\n]+', ' ')
        [IO.File]::AppendAllText((Join-Path $logDirectory 'silentupdate.log'), $fallbackLine + "`r`n", (New-Object Text.UTF8Encoding($false)))
    }
    catch { }
    try { [Console]::Error.WriteLine('SilentUpdate monitor module load failed: ' + $loadError) } catch { }
    exit 1
}
