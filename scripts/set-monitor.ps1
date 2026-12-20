param([Parameter(Mandatory)][ValidateSet('enable','disable')][string]$Mode)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'modules\SilentUpdate\SilentUpdate.psd1') -Force
$metadata = Read-SUInstallMetadataStrict -RuntimeRoot $root
$name = [string]$metadata.taskName
if (-not $name -or [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($name)) {
    throw 'Missing or ambiguous monitor task name.'
}
$taskErrors = @()
$task = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue -ErrorVariable taskErrors
if ($null -eq $task) {
    $notFound = @($taskErrors).Count -gt 0 -and @($taskErrors | Where-Object {
        $_.CategoryInfo.Category -ne [System.Management.Automation.ErrorCategory]::ObjectNotFound -or
        [string]$_.FullyQualifiedErrorId -notlike 'CmdletizationQuery_NotFound*'
    }).Count -eq 0
    if ($notFound -and $Mode -eq 'disable') { return }
    if ($notFound) { throw "Monitor scheduled task was not found: $name" }
    if (@($taskErrors).Count -gt 0) { throw ($taskErrors[0]) }
    throw "Monitor scheduled task could not be read: $name"
}
if (-not (Test-SUMonitorTaskOwner -Task $task -RuntimeRoot $root)) {
    throw "Refusing to change an unrelated scheduled task: $name"
}
if ($Mode -eq 'enable') {
    if (-not [bool]$task.Settings.Enabled) { Enable-ScheduledTask -InputObject $task | Out-Null }
    if ([string]$task.State -ne 'Running') { Start-ScheduledTask -InputObject $task }
}
else {
    Disable-ScheduledTask -InputObject $task | Out-Null
}
