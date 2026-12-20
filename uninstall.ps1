[CmdletBinding()]
param(
    [string]$RuntimeRoot = (Join-Path $env:ProgramData 'SilentUpdate'),
    [string]$TaskName,
    [int]$WaitTimeoutSeconds = 0
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$sourceRoot = $PSScriptRoot

try {
    Import-Module -Name (Join-Path $sourceRoot 'src\SilentUpdate\SilentUpdate.psd1') -Force -ErrorAction Stop
    Initialize-SUEnvironment -RootPath $sourceRoot
    $result = Remove-SUDeployment -RuntimeRoot $RuntimeRoot -TaskName $TaskName -WaitTimeoutSeconds $WaitTimeoutSeconds
    if ($result.AlreadyAbsent) {
        Write-Host (Get-SUText 'uninstall.already_absent')
    }
    else {
        Write-Host (Get-SUText 'uninstall.success' @($result.RuntimeRoot))
    }
    exit 0
}
catch {
    if ($env:SILENTUPDATE_DEBUG -eq '1') {
        Write-Host $_.Exception.ToString()
        Write-Host $_.ScriptStackTrace
    }
    if (Get-Command Get-SUText -ErrorAction SilentlyContinue) {
        Write-Host (Get-SUText 'uninstall.failed' @($_.Exception.Message))
    }
    else {
        Write-Host ("Uninstall failed: " + $_.Exception.Message)
    }
    exit 1
}
