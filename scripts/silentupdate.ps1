[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = 'help',

    [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
    [string[]]$CommandArguments = @()
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $root 'modules\SilentUpdate\SilentUpdate.psd1'

try {
    Import-Module -Name $modulePath -Force -ErrorAction Stop
    Initialize-SUEnvironment -RootPath $root
    $exitCode = Invoke-SUCommand -Name $Command -Arguments $CommandArguments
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
