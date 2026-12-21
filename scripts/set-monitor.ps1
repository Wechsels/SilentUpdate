param([Parameter(Mandatory)][ValidateSet('enable','disable','suspend','resume')][string]$Mode)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $root 'modules\SilentUpdate\SilentUpdate.psd1'
if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
    $sourceModulePath = Join-Path $root 'src\SilentUpdate\SilentUpdate.psd1'
    if (Test-Path -LiteralPath $sourceModulePath -PathType Leaf) {
        $modulePath = $sourceModulePath
    }
}
Import-Module $modulePath -Force
if ($Mode -in @('suspend', 'resume')) {
    # Suspend/resume must not depend on install metadata so tray exit still works during a partial upgrade.
    $marker = Join-Path $root 'monitor.suspended'
    if ($Mode -eq 'resume') {
        [IO.File]::Delete($marker)
    }
    else {
        # Signal the active monitor and prevent scheduled launches, including Highest tasks.
        [IO.File]::Open($marker, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write).Dispose()
        if (-not (Wait-SUServiceQuiescent -RuntimeRoot $root -TimeoutSeconds 15)) { exit 3 }
    }
    return
}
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
    if (-not [bool]$task.Settings.Enabled) {
        Enable-ScheduledTask -InputObject $task | Out-Null
        # Refresh after enabling so the state check below does not use a stale object.
        $task = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction Stop
    }
    if ([string]$task.State -notin @('Running', 'Queued')) { Start-ScheduledTask -InputObject $task }
}
else {
    Disable-ScheduledTask -InputObject $task | Out-Null
}
