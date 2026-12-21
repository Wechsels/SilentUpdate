function Wait-SUControlAware {
    param(
        [Parameter(Mandatory = $true)][double]$Seconds,
        [string]$RootPath
    )
    if ($Seconds -le 0) { return 'elapsed' }
    if (Test-SUMonitorSuspended) { return 'stop' }
    $initial = Read-SUControl
    $initialStamp = [string]$initial.updatedAtUtc
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $Seconds) {
        $remainingMs = [int](($Seconds - $watch.Elapsed.TotalSeconds) * 1000)
        Start-Sleep -Milliseconds ([math]::Max(50, [math]::Min(500, $remainingMs)))
        $current = Read-SUControl
        if ($current.stopRequested -or (Test-SUMonitorSuspended)) { return 'stop' }
        if ([string]$current.updatedAtUtc -ne $initialStamp) { return 'changed' }
    }
    return 'elapsed'
}

function Invoke-SUMonitorCycle {
    param(
        [Parameter(Mandatory = $true)][object]$Config
    )

    $now = Get-SUNowUtcString
    $control = Read-SUControl
    if ($control.stopRequested -or (Test-SUMonitorSuspended)) {
        [void](Update-SUState -Mutate {
            param($s)
            $s.phase = 'stopping'
            $s.monitor.lastCycleAtUtc = $now
            $s.monitor.lastHeartbeatAt = $now
        })
        return [pscustomobject]@{ Action = 'stop' }
    }
    if ($control.manualPaused) {
        [void](Update-SUState -Mutate {
            param($s)
            $s.phase = 'paused'
            $s.lastPauseReasons = @('manual_paused')
            $s.monitor.lastCycleAtUtc = $now
            $s.monitor.lastHeartbeatAt = $now
        })
        return [pscustomobject]@{ Action = 'paused'; Reason = 'manual_paused' }
    }
    if (-not (Test-SUScheduleWindow -Config $Config)) {
        [void](Update-SUState -Mutate {
            param($s)
            $s.phase = 'paused'
            $s.lastPauseReasons = @('outside_window')
            $s.monitor.lastCycleAtUtc = $now
            $s.monitor.lastHeartbeatAt = $now
        })
        return [pscustomobject]@{ Action = 'paused'; Reason = 'outside_window' }
    }

    $state = Read-SUState
    $wasIdle = [bool]$state.lastIdleState
    $idle = Get-SUIdleSeconds
    $idleThresholdSeconds = [double]$Config.monitor.idleThresholdMinutes * 60.0
    $isIdle = ($null -ne $idle -and [double]$idle -ge $idleThresholdSeconds)

    if ([bool]$Config.safety.requireIdle -and -not $isIdle) {
        if ($wasIdle) {
            Write-SULog -Event 'user_active_detected' -Config $Config -Data @{ idle_seconds = $idle; was_idle = $wasIdle }
        }
        [void](Update-SUState -Mutate {
            param($s)
            $s.lastIdleState = $false
            $s.idleSinceUtc = $null
            $s.phase = 'waiting_for_idle'
            $s.lastPauseReasons = @(if ($null -eq $idle) { 'idle_probe_failed' } else { 'user_active' })
            $s.lastEvaluation = [pscustomobject]@{
                CapturedAtUtc = $now
                IdleSeconds = $idle
                IdleThresholdSeconds = $idleThresholdSeconds
            }
            $s.monitor.lastCycleAtUtc = $now
            $s.monitor.lastHeartbeatAt = $now
        })
        return [pscustomobject]@{ Action = 'waiting_for_idle'; IdleSeconds = $idle }
    }

    if ($isIdle -and -not $wasIdle) {
        $idleSince = [DateTime]::UtcNow.AddSeconds(-[double]$idle).ToString('o')
        Write-SULog -Event 'idle_entered' -Config $Config -Data @{ idle_seconds = $idle; idle_since = $idleSince }
        [void](Update-SUState -Mutate {
            param($s)
            $s.lastIdleState = $true
            $s.idleSinceUtc = $idleSince
            $s.phase = 'idle'
            $s.lastPauseReasons = @()
            $s.lastEvaluation = [pscustomobject]@{
                CapturedAtUtc = $now
                IdleSeconds = $idle
                IdleThresholdSeconds = $idleThresholdSeconds
            }
            $s.monitor.lastCycleAtUtc = $now
            $s.monitor.lastHeartbeatAt = $now
        })
    }
    else {
        [void](Update-SUState -Mutate {
            param($s)
            if (-not $isIdle) {
                $s.lastIdleState = $false
                $s.idleSinceUtc = $null
            }
            $s.monitor.lastCycleAtUtc = $now
            $s.monitor.lastHeartbeatAt = $now
        })
    }

    $state = Read-SUState
    $decision = Get-SUQueueDecision -State $state -Config $Config
    if ($decision.Type -eq 'none') {
        $phase = if ($decision.Reason -eq 'daily_limit') { 'idle' } else { 'cooldown' }
        [void](Update-SUState -Mutate {
            param($s)
            $s.phase = $phase
            $s.lastPauseReasons = @()
        })
        return [pscustomobject]@{ Action = 'no_work'; Decision = $decision; IdleSeconds = $idle }
    }

    $result = Invoke-SUMaintenance -Trigger 'automatic' -Config $Config
    [void](Update-SUState -Mutate {
        param($s)
        $s.monitor.lastCycleAtUtc = Get-SUNowUtcString
        $s.monitor.lastHeartbeatAt = Get-SUNowUtcString
    })
    return [pscustomobject]@{ Action = 'maintenance'; Result = $result; Decision = $decision; IdleSeconds = $idle }
}

function Start-SUMonitor {
    param([switch]$Once)

    $lock = Enter-SUResourceLock -Kind 'Monitor' -TimeoutMilliseconds 0
    if ($null -eq $lock) {
        Write-SULog -Event 'monitor_already_running' -Level 'WARN'
        return 0
    }
    if (Test-SUMonitorSuspended) {
        Exit-SUResourceLock -Lock $lock
        return 0
    }

    $exitCode = 0
    $config = $null
    $startupPending = (-not [bool]$Once)
    $configErrorLogged = $false
    try {
        $bootTime = $null
        try {
            $bootTime = (Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop).LastBootUpTime.ToUniversalTime().ToString('o')
        }
        catch {
            # Windows PowerShell 5.1 does not expose Environment.TickCount64.
            $bootTime = $null
        }

        Write-SULog -Event 'monitor_started' -Config $config -Data @{
            process_id = $PID; boot_time_utc = $bootTime
        }
        [void](Update-SUState -Mutate {
            param($s)
            $s.monitor.processId = $PID
            $s.monitor.startedAtUtc = Get-SUNowUtcString
            $s.monitor.lastHeartbeatAt = Get-SUNowUtcString
            $s.monitor.running = $true
            $s.phase = 'starting'
            $s.activePackage = $null
        })

        while ($true) {
            try {
                $config = Read-SUConfig
                $configErrorLogged = $false
            }
            catch {
                if (-not $configErrorLogged) {
                    try { Write-SULog -Event 'monitor_config_error' -Level 'ERROR' -Data @{ error = $_.Exception.Message } } catch { }
                    $configErrorLogged = $true
                }
                try {
                    [void](Update-SUState -Mutate {
                        param($s)
                        $s.phase = 'config_error'
                        $s.lastPauseReasons = @('config_invalid')
                        $s.monitor.lastCycleAtUtc = Get-SUNowUtcString
                        $s.monitor.lastHeartbeatAt = Get-SUNowUtcString
                    })
                }
                catch { }
                if ($Once) {
                    $exitCode = 1
                    break
                }
                if ((Wait-SUControlAware -Seconds 5) -eq 'stop') { break }
                continue
            }

            if ($startupPending) {
                $startupPending = $false
                if ([double]$config.monitor.startupDelaySeconds -gt 0) {
                    if ((Wait-SUControlAware -Seconds ([double]$config.monitor.startupDelaySeconds)) -eq 'stop') { break }
                }
            }

            $cycle = $null
            try {
                $cycle = Invoke-SUMonitorCycle -Config $config
            }
            catch {
                try {
                    Write-SULog -Event 'monitor_cycle_error' -Level 'ERROR' -Config $config `
                        -Message 'Monitor cycle failed; retrying next cycle.' `
                        -Data @{ error = $_.Exception.Message; type = $_.Exception.GetType().FullName }
                }
                catch { }
                try {
                    [void](Update-SUState -Mutate {
                        param($s)
                        $s.monitor.lastCycleAtUtc = Get-SUNowUtcString
                        $s.monitor.lastHeartbeatAt = Get-SUNowUtcString
                    })
                }
                catch { }
                $cycle = [pscustomobject]@{ Action = 'error'; Reason = $_.Exception.Message }
                if ($Once) {
                    $exitCode = 1
                    break
                }
            }

            if ($null -ne $cycle -and $cycle.Action -eq 'stop') { break }
            if ($Once) { break }
            $wait = Wait-SUControlAware -Seconds ([math]::Max(1, [double]$config.monitor.intervalSeconds))
            if ($wait -eq 'stop') { break }
        }

        Write-SULog -Event 'monitor_stopping' -Config $config -Data @{ process_id = $PID }
    }
    catch {
        $exitCode = 1
        try {
            Write-SULog -Event 'monitor_error' -Level 'ERROR' -Data @{ error = $_.Exception.Message; type = $_.Exception.GetType().FullName }
        }
        catch { }
    }
    finally {
        try {
            [void](Update-SUState -Mutate {
                param($s)
                $s.monitor.running = $false
                $s.monitor.lastHeartbeatAt = Get-SUNowUtcString
                $s.phase = 'stopped'
                $s.activePackage = $null
            })
        }
        catch { }
        try { Write-SULog -Event 'monitor_exit' -Data @{ process_id = $PID; exit_code = $exitCode } } catch { }
        Exit-SUResourceLock -Lock $lock
    }
    return $exitCode
}
