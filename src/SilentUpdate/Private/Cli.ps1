function Get-SUOptionInteger {
    param(
        [string[]]$Arguments,
        [string[]]$Names,
        [int]$Default
    )
    for ($i = 0; $i -lt @($Arguments).Count; $i++) {
        if ($Names -contains [string]$Arguments[$i] -and ($i + 1) -lt @($Arguments).Count) {
            $parsed = 0
            if ([int]::TryParse([string]$Arguments[$i + 1], [ref]$parsed) -and $parsed -gt 0) {
                return $parsed
            }
        }
    }
    return $Default
}

function Get-SUInstalledMetadata {
    $path = Join-Path (Get-SURootPath) 'install.json'
    if (Test-Path -LiteralPath $path) {
        try { return (Read-SUJsonFile -Path $path) } catch { }
    }
    return [pscustomobject]@{
        taskName = 'SilentUpdate-Monitor'
        taskPath = '\'
        commandPath = $null
        runtimeRoot = Get-SURootPath
    }
}

function Show-SUHelp {
    Write-Host (Get-SUText 'help.text')
}

function Get-SUPhaseText {
    param([string]$Phase)
    $key = "phase.$Phase"
    $text = Get-SUText $key
    if ($text -eq $key) { return $Phase }
    return $text
}

function Get-SUOutcomeText {
    param([string]$Outcome)
    $key = "outcome.$Outcome"
    $text = Get-SUText $key
    if ($text -eq $key) { return $Outcome }
    return $text
}

function Show-SUStatus {
    $state = Read-SUState
    $control = Read-SUControl
    $config = $null
    $configError = $null
    try { $config = Read-SUConfig } catch { $configError = $_.Exception.Message }
    $metadata = Get-SUInstalledMetadata
    $task = Get-SUTaskStatus -TaskName ([string]$metadata.taskName)
    $idle = Get-SUIdleSeconds
    $power = Get-SUPowerStatus

    $monitorPid = $state.monitor.processId
    $monitorAlive = $false
    if ($null -ne $monitorPid) {
        $monitorAlive = ($null -ne (Get-Process -Id ([int]$monitorPid) -ErrorAction SilentlyContinue))
    }
    $monitorRunning = ([bool]$state.monitor.running -and $monitorAlive) -or ($task.Exists -and $task.State -eq 'Running')

    Write-Host (Get-SUText 'status.title')
    Write-Host (Get-SUText 'status.separator')
    Write-Host ((Get-SUText 'status.auto_mode') -f $(if ($control.manualPaused) { Get-SUText 'status.paused' } else { Get-SUText 'status.enabled' }))
    Write-Host ((Get-SUText 'status.task') -f $(if ($task.Exists) {
        Get-SUText 'status.task_value' @($task.TaskName, $task.State, $task.RunLevel, $task.MultipleInstances)
    } else { Get-SUText 'status.task_absent' }))
    Write-Host ((Get-SUText 'status.monitor') -f $(if ($monitorRunning) {
        Get-SUText 'status.monitor_running' @($monitorPid)
    } else { Get-SUText 'status.monitor_stopped' }))
    Write-Host ((Get-SUText 'status.heartbeat') -f (Format-SUDateText -Value $state.monitor.lastHeartbeatAt))
    Write-Host ((Get-SUText 'status.phase') -f (Get-SUPhaseText -Phase ([string]$state.phase)))
    if ($null -eq $config) {
        Write-Host ((Get-SUText 'status.config_error') -f $configError)
    }
    else {
        $threshold = [double]$config.monitor.idleThresholdMinutes * 60.0
        $idleText = if ($null -eq $idle) { Get-SUText 'common.unknown' } else { Format-SUDurationText -Seconds ([int]$idle) }
        Write-Host ((Get-SUText 'status.idle') -f $idleText, (Format-SUDurationText -Seconds ([int]$threshold)), $config.monitor.intervalSeconds)
    }
    $powerText = if (-not $power.Ok) { Get-SUText 'common.unknown' } elseif ($power.OnAcPower) { Get-SUText 'status.ac' } else { Get-SUText 'status.battery' }
    Write-Host ((Get-SUText 'status.power') -f $powerText)
    $reasons = @($state.lastPauseReasons)
    Write-Host ((Get-SUText 'status.pause_reason') -f $(if ($reasons.Count -gt 0) { Get-SUReasonText -Reasons $reasons } else { Get-SUText 'status.no_pause_reason' }))
    $queue = @($state.queue | Where-Object { $null -ne $_ })
    $failedCount = @($queue | Where-Object { $_.Status -eq 'failed' }).Count
    Write-Host ((Get-SUText 'status.queue') -f $queue.Count, $failedCount)
    if ($null -ne $state.activePackage) {
        Write-Host ((Get-SUText 'status.active_package') -f $state.activePackage.Name, $state.activePackage.Id, (Format-SUDateText -Value $state.activePackage.StartedAtUtc))
    }
    else {
        Write-Host (Get-SUText 'status.no_active_package')
    }
    if ($null -ne $state.orphanProcess -and $null -ne $state.orphanProcess.processId) {
        Write-Host ((Get-SUText 'status.orphan') -f $state.orphanProcess.packageId, $state.orphanProcess.processId)
    }
    Write-Host ((Get-SUText 'status.last_full_run') -f $(if ($state.lastFullRunDate) { $state.lastFullRunDate } else { Get-SUText 'common.none' }))
    if ($null -ne $state.lastMaintenance) {
        $maintenance = $state.lastMaintenance
        Write-Host ((Get-SUText 'status.last_maintenance') -f (Get-SUOutcomeText -Outcome ([string]$maintenance.Outcome)),
            $maintenance.Processed, $maintenance.Succeeded, $maintenance.Failed, (Format-SUDateText -Value $maintenance.EndedAtUtc))
    }
    else {
        Write-Host ((Get-SUText 'status.last_maintenance_none'))
    }
    Write-Host ((Get-SUText 'status.config_path') -f (Get-SUPath 'config'))
    Write-Host ((Get-SUText 'status.log_path') -f (Get-SUPath 'logfile'))
}

function Show-SUHistory {
    param([int]$Count = 20)
    $entries = @(Get-SUHistoryTail -Count $Count)
    if ($entries.Count -eq 0) {
        Write-Host (Get-SUText 'history.empty')
        return
    }
    Write-Host ((Get-SUText 'history.title') -f $entries.Count)
    foreach ($entry in $entries) {
        $statusKey = "history.status.$($entry.Status)"
        $statusText = Get-SUText $statusKey
        if ($statusText -eq $statusKey) { $statusText = [string]$entry.Status }
        $versionText = if ($entry.Status -eq 'success') {
            "$($entry.FromVersion) -> $($entry.AfterVersion)"
        }
        else {
            "$($entry.FromVersion) -> $($entry.ToVersion)"
        }
        $detail = ''
        if ($entry.Status -eq 'failed') {
            $detail = Get-SUText 'history.failure_detail' @($entry.ExitCodeHex, $entry.ReasonCode, $entry.Reason)
        }
        elseif ($entry.Status -eq 'skipped') {
            $detail = Get-SUText 'history.skip_detail' @($entry.Reason)
        }
        Write-Host ((Get-SUText 'history.line') -f (Format-SUDateText -Value $entry.TimestampUtc), $statusText, $entry.Name, $entry.PackageId, $versionText, $detail)
    }
}

function Show-SULogs {
    param([int]$Count = 80)
    $lines = @(Get-SULogTail -Lines $Count)
    if ($lines.Count -eq 0) {
        Write-Host (Get-SUText 'logs.empty')
        return
    }
    Write-Host ((Get-SUText 'logs.title') -f $lines.Count, (Get-SUPath 'logfile'))
    foreach ($line in $lines) { Write-Host $line }
}

function Show-SUCheck {
    $config = Read-SUConfig
    Write-Host (Get-SUText 'check.running')
    $plan = Get-SUUpgradePlan -Config $config
    if (-not $plan.DiscoverySucceeded) {
        Write-Host ((Get-SUText 'check.discovery_failed') -f $plan.DiscoveryErrorCode, $plan.DiscoveryErrorText)
        return 1
    }
    Write-Host ((Get-SUText 'check.summary') -f @($plan.All).Count, @($plan.Eligible).Count, @($plan.Skipped).Count)
    if (@($plan.All).Count -eq 0) {
        Write-Host (Get-SUText 'check.none')
        return 0
    }
    foreach ($package in @($plan.All)) {
        if ($package.Eligible) {
            $types = @($package.InstallerTypes) -join ','
            Write-Host ((Get-SUText 'check.eligible_line') -f $package.Name, $package.Id, $package.Version, $package.Available, $types)
        }
        else {
            Write-Host ((Get-SUText 'check.skipped_line') -f $package.Name, $package.Id, $package.Version, $package.Available, $package.Reason)
        }
    }
    return 0
}

function Format-SUMaintenanceResult {
    param([Parameter(Mandatory = $true)][object]$Result)
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add((Get-SUText 'update.outcome_line' -Arguments @((Get-SUOutcomeText -Outcome ([string]$Result.Outcome)))))
    if ($Result.PSObject.Properties['Processed']) {
        $lines.Add((Get-SUText 'update.counts_line' -Arguments @($Result.Processed, $Result.Succeeded, $Result.Failed, $Result.Pending)))
    }
    if ($null -ne $Result.Reasons -and @($Result.Reasons).Count -gt 0) {
        $lines.Add((Get-SUText 'update.reasons_line' -Arguments @((Get-SUReasonText -Reasons @($Result.Reasons)))))
    }
    return ($lines -join "`r`n")
}

function Invoke-SUUpdateCommand {
    param([switch]$Manual)
    $control = Read-SUControl
    if ($control.stopRequested) {
        Write-Host (Get-SUText 'update.stop_requested')
        return 2
    }
    Write-Host (Get-SUText 'update.starting')
    $result = Invoke-SUMaintenance -Trigger $(if ($Manual) { 'manual' } else { 'automatic' })
    Write-Host (Format-SUMaintenanceResult -Result $result)
    switch ([string]$result.Outcome) {
        'completed' { return 0 }
        'no_updates' { return 0 }
        'no_work' { return 0 }
        'partial_success' { return 1 }
        'failed' { return 1 }
        'discovery_failed' { return 1 }
        default { return 2 }
    }
}

function Show-SUConfig {
    $path = Get-SUPath 'config'
    $config = Read-SUConfig
    Write-Host ((Get-SUText 'config.title') -f $path)
    Write-Host ($config | ConvertTo-Json -Depth 12)
}

function Invoke-SUCommand {
    param(
        [Parameter(Position = 0)][string]$Name = 'help',
        [string[]]$Arguments = @()
    )

    $command = $Name.ToLowerInvariant()
    switch ($command) {
        'help' { Show-SUHelp; return 0 }
        '--help' { Show-SUHelp; return 0 }
        '-h' { Show-SUHelp; return 0 }
        '/?' { Show-SUHelp; return 0 }
        'version' { Write-Host (Get-SUText 'version.text' @('1.1.0')); return 0 }
        '--version' { Write-Host (Get-SUText 'version.text' @('1.1.0')); return 0 }
        'status' { Show-SUStatus; return 0 }
        'history' {
            $count = Get-SUOptionInteger -Arguments $Arguments -Names @('-n', '--count', '--lines') -Default 20
            Show-SUHistory -Count $count
            return 0
        }
        'logs' {
            $count = Get-SUOptionInteger -Arguments $Arguments -Names @('-n', '--count', '--lines') -Default 80
            Show-SULogs -Count $count
            return 0
        }
        'check' { return (Show-SUCheck) }
        'update' { return (Invoke-SUUpdateCommand -Manual) }
        'pause' {
            $control = Update-SUControl -Mutate {
                param($c)
                $c.manualPaused = $true
                $c.pausedAtUtc = Get-SUNowUtcString
                $c.pauseReason = 'manual'
            }
            Write-SULog -Event 'pause_requested' -Data @{ user = $env:USERNAME }
            Write-Host (Get-SUText 'pause.done')
            return 0
        }
        'resume' {
            $control = Update-SUControl -Mutate {
                param($c)
                $c.manualPaused = $false
                $c.pausedAtUtc = $null
                $c.pauseReason = $null
                $c.stopRequested = $false
                $c.stopRequestedAtUtc = $null
            }
            Write-SULog -Event 'resume_requested' -Data @{ user = $env:USERNAME }
            Write-Host (Get-SUText 'resume.done')
            return 0
        }
        'config' { Show-SUConfig; return 0 }
        'uninstall' {
            Write-Host (Get-SUText 'uninstall.starting')
            $result = Remove-SUDeployment -RuntimeRoot (Get-SURootPath)
            if ($result.AlreadyAbsent) {
                Write-Host (Get-SUText 'uninstall.already_absent')
            }
            else {
                Write-Host ((Get-SUText 'uninstall.done') -f $result.RuntimeRoot)
            }
            return 0
        }
        default {
            Write-Host ((Get-SUText 'cli.unknown_command') -f $Name)
            Write-Host (Get-SUText 'cli.help_hint')
            return 2
        }
    }
}
