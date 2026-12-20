param([Parameter(Mandatory)][ValidateSet('enable','disable')][string]$Mode)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'modules\SilentUpdate\SilentUpdate.psd1') -Force
$metadata = Read-SUInstallMetadataStrict -RuntimeRoot $root
$name = [string]$metadata.taskName
if (-not $name -or [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($name)) {
    throw 'Missing or ambiguous monitor task name.'
}
$task = Get-ScheduledTask -TaskName $name -TaskPath '\'
if (-not (Test-SUMonitorTaskOwner -Task $task -RuntimeRoot $root)) {
    throw "Refusing to change an unrelated scheduled task: $name"
}
if ($Mode -eq 'enable') {
    if ($task.State -eq 'Disabled') { Enable-ScheduledTask -InputObject $task | Out-Null }
    if ($task.State -ne 'Running') { Start-ScheduledTask -InputObject $task }
}
else {
    Disable-ScheduledTask -InputObject $task | Out-Null
}
