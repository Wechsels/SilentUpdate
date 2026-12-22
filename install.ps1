[CmdletBinding()]
param(
    [string]$RuntimeRoot = (Join-Path $env:ProgramData 'SilentUpdate'),
    [string]$CommandDirectory,
    [string]$TaskName = 'SilentUpdate-Monitor',
    [string]$UserId = "$env:USERDOMAIN\$env:USERNAME",
    [switch]$NoTask,
    [switch]$SkipStart,
    [string]$SeedConfigPath,
    [string]$SeedDataRoot,
    [string]$PreviousRuntimeRoot
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$sourceRoot = $PSScriptRoot

try {
    Import-Module -Name (Join-Path $sourceRoot 'src\SilentUpdate\SilentUpdate.psd1') -Force -ErrorAction Stop
    Initialize-SUEnvironment -RootPath $sourceRoot
    $result = Install-SUDeployment -SourceRoot $sourceRoot -RuntimeRoot $RuntimeRoot -CommandDirectory $CommandDirectory `
        -TaskName $TaskName -UserId $UserId -NoTask:$NoTask -SkipStart:$SkipStart `
        -SeedConfigPath $SeedConfigPath -SeedDataRoot $SeedDataRoot -PreviousRuntimeRoot $PreviousRuntimeRoot
    Write-Host (Get-SUText 'install.success' @($result.RuntimeRoot))
    Write-Host (Get-SUText 'install.cli' @($result.CommandPath))
    if ($null -ne $result.TaskStatus) {
        Write-Host (Get-SUText 'install.task' @($result.TaskStatus.TaskName, $result.TaskStatus.State))
    }
    exit 0
}
catch {
    if ($env:SILENTUPDATE_DEBUG -eq '1') {
        Write-Host $_.Exception.ToString()
        Write-Host $_.ScriptStackTrace
    }
    if (Get-Command Get-SUText -ErrorAction SilentlyContinue) {
        Write-Host (Get-SUText 'install.failed' @($_.Exception.Message))
    }
    else {
        Write-Host ("Install failed: " + $_.Exception.Message)
    }
    exit 1
}
