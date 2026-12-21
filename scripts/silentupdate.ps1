[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = 'help',

    [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
    [string[]]$CommandArguments = @()
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($env:SILENTUPDATE_UTF8 -eq '1') {
    try {
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    }
    catch { }
}

if ([string]::IsNullOrWhiteSpace($Command) -or $Command -ieq 'help') {
    $forwarded = @($CommandArguments)
    if ($forwarded.Count -gt 0) {
        $firstArgument = [string]$forwarded[0]
        if (@('--help', '-h', '-help', '--version') -contains $firstArgument.ToLowerInvariant()) {
            $Command = $firstArgument
            $CommandArguments = @($forwarded | Select-Object -Skip 1)
        }
    }
}

$root = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $root 'modules\SilentUpdate\SilentUpdate.psd1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    $sourceModulePath = Join-Path $root 'src\SilentUpdate\SilentUpdate.psd1'
    if (Test-Path -LiteralPath $sourceModulePath) {
        $modulePath = $sourceModulePath
    }
}

try {
    Import-Module -Name $modulePath -Force -ErrorAction Stop
    Initialize-SUEnvironment -RootPath $root
    $elevationExitCode = $null
    $commandText = ([string]$Command).Trim()
    if (-not ($commandText -ieq 'update' -and (Test-SUMonitorSuspended))) {
        $elevationExitCode = Invoke-SUCommandElevation -Command $Command -Arguments @($CommandArguments) -ScriptPath $PSCommandPath
    }
    if ($null -ne $elevationExitCode) { exit ([int]$elevationExitCode) }
    $exitCode = Invoke-SUCommand -Name $Command -Arguments @($CommandArguments)
    exit ([int]$exitCode)
}
catch {
    try {
        $message = Get-SUText 'cli.error' @($_.Exception.Message)
        Write-Host $message
    }
    catch {
        Write-Host ("SilentUpdate error: " + $_.Exception.Message)
    }
    exit 1
}
