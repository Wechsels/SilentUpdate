param([Parameter(Mandatory)][ValidateSet('enable','disable','suspend','resume')][string]$Mode)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

if ($Mode -in @('suspend', 'resume')) {
    # Suspend/resume must not depend on install metadata so tray exit still works during a partial upgrade.
    # This path stays module-free to keep reopen/exit fast.
    $marker = Join-Path $root 'monitor.suspended'
    if ($Mode -eq 'resume') {
        [IO.File]::Delete($marker)
        return
    }

    # The marker is a time-limited pause (monitor.suspendMaxHours, default 168h, 0 = never expires);
    # start-hidden.vbs, Monitor.ps1 and the tray health check share this format.
    $maxHours = 168.0
    try {
        $configPath = Join-Path $root 'config.json'
        if ([IO.File]::Exists($configPath)) {
            $config = [IO.File]::ReadAllText($configPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($null -ne $config -and $null -ne $config.PSObject.Properties['monitor'] -and $null -ne $config.monitor) {
                $prop = $config.monitor.PSObject.Properties['suspendMaxHours']
                if ($null -ne $prop -and $null -ne $prop.Value) {
                    $parsed = 0.0
                    if ([double]::TryParse([string]$prop.Value, [Globalization.NumberStyles]::Float,
                            [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
                        if (-not [double]::IsNaN($parsed) -and -not [double]::IsInfinity($parsed) -and $parsed -ge 0) {
                            $maxHours = $parsed
                        }
                    }
                }
            }
        }
    }
    catch { $maxHours = 168.0 }
    $now = [DateTime]::UtcNow
    $expiresText = 'never'
    if ($maxHours -gt 0) { $expiresText = $now.AddHours($maxHours).ToString('o') }
    $maxText = $maxHours.ToString('0.###', [Globalization.CultureInfo]::InvariantCulture)
    $content = "format=1`r`nsuspendedAtUtc=$($now.ToString('o'))`r`nexpiresAtUtc=$expiresText`r`nmaxHours=$maxText`r`n"
    [IO.File]::WriteAllText($marker, $content, (New-Object Text.UTF8Encoding($false)))
    try { [IO.File]::SetLastWriteTimeUtc($marker, $now) } catch { }

    # Wait for active monitor/maintenance locks to drain, matching Wait-SUServiceQuiescent in the module.
    $fullRoot = [IO.Path]::GetFullPath($root).TrimEnd('\')
    $defaultRoot = [IO.Path]::GetFullPath((Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'SilentUpdate')).TrimEnd('\')
    $suffix = ''
    if (-not $fullRoot.Equals($defaultRoot, [StringComparison]::OrdinalIgnoreCase)) {
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($fullRoot.ToLowerInvariant()))
            $suffix = '.' + (-join ($hash[0..5] | ForEach-Object { $_.ToString('x2') }))
        }
        finally { $sha.Dispose() }
    }
    $lockNames = @("Local\SilentUpdate.Monitor$suffix", "Local\SilentUpdate.Maintenance$suffix")
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $quiescent = $false
    while ($watch.Elapsed.TotalSeconds -lt 15) {
        $allFree = $true
        foreach ($lockName in $lockNames) {
            $mutex = New-Object System.Threading.Mutex($false, $lockName)
            $acquired = $false
            try {
                try { $acquired = $mutex.WaitOne(0) }
                catch [System.Threading.AbandonedMutexException] { $acquired = $true }
            }
            finally {
                if ($acquired) { try { $mutex.ReleaseMutex() } catch { } }
                $mutex.Dispose()
            }
            if (-not $acquired) { $allFree = $false; break }
        }
        if ($allFree) { $quiescent = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $quiescent) { exit 3 }
    return
}

$modulePath = Join-Path $root 'modules\SilentUpdate\SilentUpdate.psd1'
if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
    $sourceModulePath = Join-Path $root 'src\SilentUpdate\SilentUpdate.psd1'
    if (Test-Path -LiteralPath $sourceModulePath -PathType Leaf) {
        $modulePath = $sourceModulePath
    }
}
Import-Module $modulePath -Force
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
