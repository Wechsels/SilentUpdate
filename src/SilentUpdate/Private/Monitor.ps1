$script:SUSuspendDefaultMaxHours = 168.0
$script:SUSuspendExpiryLoggedKey = $null

function ConvertTo-SUSuspendUtcDate {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $parsed = [DateTime]::MinValue
    try {
        if ([DateTime]::TryParse($Text, [Globalization.CultureInfo]::InvariantCulture,
                ([Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal),
                [ref]$parsed)) {
            return [DateTime]::SpecifyKind($parsed, [DateTimeKind]::Utc)
        }
    }
    catch { }
    return $null
}

function Get-SUSuspendMaxHours {
    param([string]$RootPath)
    $default = [double]$script:SUSuspendDefaultMaxHours
    try {
        if ([string]::IsNullOrWhiteSpace($RootPath)) { $RootPath = Get-SURootPath }
        $configPath = Join-Path $RootPath 'config.json'
        if (-not [IO.File]::Exists($configPath)) { return $default }
        $raw = $null
        if (Get-Command Read-SUJsonFile -ErrorAction SilentlyContinue) {
            $raw = Read-SUJsonFile -Path $configPath
        }
        else {
            $raw = ([IO.File]::ReadAllText($configPath, [Text.Encoding]::UTF8) | ConvertFrom-Json)
        }
        if ($null -eq $raw) { return $default }
        $monitor = $null
        if ($null -ne $raw.PSObject.Properties['monitor']) { $monitor = $raw.monitor }
        if ($null -eq $monitor) { return $default }
        $prop = $monitor.PSObject.Properties['suspendMaxHours']
        if ($null -eq $prop -or $null -eq $prop.Value) { return $default }
        $value = 0.0
        if ([double]::TryParse([string]$prop.Value, [Globalization.NumberStyles]::Float,
                [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
            if (-not [double]::IsNaN($value) -and -not [double]::IsInfinity($value) -and $value -ge 0) {
                return $value
            }
        }
    }
    catch { }
    return $default
}

function Get-SUMonitorSuspendMarkerInfo {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$RootPath
    )

    $info = [pscustomobject]@{
        Exists         = $false
        Suspended      = $false
        Expired        = $false
        NeverExpires   = $false
        FormatVersion  = 0
        SuspendedAtUtc = $null
        ExpiresAtUtc   = $null
        MaxHours       = [double]$script:SUSuspendDefaultMaxHours
        Content        = ''
    }
    if (-not [IO.File]::Exists($Path)) { return $info }
    $info.Exists = $true

    $lastWriteUtc = $null
    try { $lastWriteUtc = [IO.File]::GetLastWriteTimeUtc($Path) } catch { $lastWriteUtc = [DateTime]::UtcNow }
    $text = ''
    try { $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) } catch { }
    $info.Content = $text

    $values = @{}
    foreach ($line in ($text -split "[\r\n]+")) {
        $trimmed = ([string]$line).Trim()
        if ($trimmed.Length -eq 0) { continue }
        $idx = $trimmed.IndexOf('=')
        if ($idx -le 0) { continue }
        $key = $trimmed.Substring(0, $idx).Trim().ToLowerInvariant()
        $val = $trimmed.Substring($idx + 1).Trim()
        $values[$key] = $val
    }

    $formatValue = ''
    if ($values.ContainsKey('format')) { $formatValue = [string]$values['format'] }
    $isNewFormat = ($formatValue -eq '1' -or $values.ContainsKey('maxhours') -or
        $values.ContainsKey('expiresatutc') -or $values.ContainsKey('suspendedatutc'))

    if (-not $isNewFormat) {
        # Legacy marker: zero-byte file or a raw timestamp written by the 2.2.x legacy stop path.
        # Its mtime is the best available suspend time.
        $max = Get-SUSuspendMaxHours -RootPath $RootPath
        $info.FormatVersion = 0
        $info.MaxHours = $max
        $info.SuspendedAtUtc = $lastWriteUtc
        if ($max -le 0) {
            $info.ExpiresAtUtc = $null
            $info.NeverExpires = $true
            $info.Suspended = $true
            return $info
        }
        $expires = $lastWriteUtc.AddHours($max)
        $info.ExpiresAtUtc = $expires
        if ([DateTime]::UtcNow -ge $expires) { $info.Expired = $true } else { $info.Suspended = $true }
        return $info
    }

    $info.FormatVersion = 1
    $maxHours = Get-SUSuspendMaxHours -RootPath $RootPath
    if ($values.ContainsKey('maxhours')) {
        $parsedMax = 0.0
        if ([double]::TryParse([string]$values['maxhours'], [Globalization.NumberStyles]::Float,
                [Globalization.CultureInfo]::InvariantCulture, [ref]$parsedMax)) {
            if (-not [double]::IsNaN($parsedMax) -and -not [double]::IsInfinity($parsedMax) -and $parsedMax -ge 0) {
                $maxHours = $parsedMax
            }
        }
    }
    $info.MaxHours = $maxHours

    $suspendedAt = $null
    if ($values.ContainsKey('suspendedatutc')) {
        $suspendedAt = ConvertTo-SUSuspendUtcDate -Text ([string]$values['suspendedatutc'])
    }
    if ($null -eq $suspendedAt) { $suspendedAt = $lastWriteUtc }
    $info.SuspendedAtUtc = $suspendedAt

    $never = ($maxHours -le 0)
    $expires = $null
    if ($values.ContainsKey('expiresatutc')) {
        $expiresText = ([string]$values['expiresatutc']).Trim()
        if ($expiresText -ieq 'never') {
            $never = $true
        }
        else {
            $expires = ConvertTo-SUSuspendUtcDate -Text $expiresText
        }
    }
    if (-not $never -and $null -eq $expires) { $expires = $suspendedAt.AddHours($maxHours) }
    if ($never) {
        $info.ExpiresAtUtc = $null
        $info.NeverExpires = $true
        $info.Suspended = $true
        return $info
    }
    $info.ExpiresAtUtc = $expires
    if ([DateTime]::UtcNow -ge $expires) { $info.Expired = $true } else { $info.Suspended = $true }
    return $info
}

function Set-SUMonitorSuspendMarker {
    param([Parameter(Mandatory = $true)][string]$RootPath)

    $maxHours = Get-SUSuspendMaxHours -RootPath $RootPath
    $now = [DateTime]::UtcNow
    $expiresText = 'never'
    if ($maxHours -gt 0) { $expiresText = $now.AddHours($maxHours).ToString('o') }
    $maxText = $maxHours.ToString('0.###', [Globalization.CultureInfo]::InvariantCulture)
    $content = "format=1`r`nsuspendedAtUtc=$($now.ToString('o'))`r`nexpiresAtUtc=$expiresText`r`nmaxHours=$maxText`r`n"
    $path = Join-Path $RootPath 'monitor.suspended'
    [IO.File]::WriteAllText($path, $content, (New-Object Text.UTF8Encoding($false)))
    try { [IO.File]::SetLastWriteTimeUtc($path, $now) } catch { }
    $script:SUSuspendExpiryLoggedKey = $null
    return $path
}

function Test-SUMonitorSuspended {
    $root = Get-SURootPath
    $path = Join-Path $root 'monitor.suspended'
    if (-not [IO.File]::Exists($path)) {
        $script:SUSuspendExpiryLoggedKey = $null
        return $false
    }
    $info = Get-SUMonitorSuspendMarkerInfo -Path $path -RootPath $root
    if (-not $info.Exists) { return $false }
    if ($info.Suspended) { return $true }
    if ($info.Expired) {
        $key = [string]$info.SuspendedAtUtc.Ticks + '|' + [string]$info.MaxHours
        try { [IO.File]::Delete($path) } catch { }
        if ($script:SUSuspendExpiryLoggedKey -ne $key) {
            $script:SUSuspendExpiryLoggedKey = $key
            try {
                $expiredAt = ''
                if ($null -ne $info.ExpiresAtUtc) { $expiredAt = $info.ExpiresAtUtc.ToString('o') }
                Write-SULog -Event 'monitor_suspend_expired' -Level 'INFO' -Data @{
                    expired_at_utc = $expiredAt
                    suspended_at_utc = $info.SuspendedAtUtc.ToString('o')
                    max_hours = $info.MaxHours
                }
            }
            catch { }
        }
        return $false
    }
    return $false
}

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
    try { [void](Repair-SUStaleProcessState -Config $Config) } catch { }
    $control = Read-SUControl
    if ($control.stopRequested -or (Test-SUMonitorSuspended)) {
        [void](Update-SUState -Mutate {
            param($s)
            $s.phase = 'stopping'
            $s.monitor.lastCycleAtUtc = $now
            $s.monitor.lastHeartbeatAt = $now
        })
        try { [void](Update-SUSafetyBlockTracking -Config $Config -Reasons @() -Reset) } catch { }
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
        try { [void](Update-SUSafetyBlockTracking -Config $Config -Reasons @() -Reset) } catch { }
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
        try { [void](Update-SUSafetyBlockTracking -Config $Config -Reasons @() -Reset) } catch { }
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
        $idleReason = if ($null -eq $idle) { 'idle_probe_failed' } else { 'user_active' }
        [void](Update-SUState -Mutate {
            param($s)
            $s.lastIdleState = $false
            $s.idleSinceUtc = $null
            $s.phase = 'waiting_for_idle'
            $s.lastPauseReasons = @($idleReason)
            $s.lastEvaluation = [pscustomobject]@{
                CapturedAtUtc = $now
                IdleSeconds = $idle
                IdleThresholdSeconds = $idleThresholdSeconds
            }
            $s.monitor.lastCycleAtUtc = $now
            $s.monitor.lastHeartbeatAt = $now
        })
        try { [void](Update-SUSafetyBlockTracking -Config $Config -Reasons @($idleReason) -AllowDeferral) } catch { }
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
        try { [void](Update-SUSafetyBlockTracking -Config $Config -Reasons @() -Reset) } catch { }
        return [pscustomobject]@{ Action = 'no_work'; Decision = $decision; IdleSeconds = $idle }
    }

    $result = Invoke-SUMaintenance -Trigger 'automatic' -Config $Config
    [void](Update-SUState -Mutate {
        param($s)
        $s.monitor.lastCycleAtUtc = Get-SUNowUtcString
        $s.monitor.lastHeartbeatAt = Get-SUNowUtcString
    })
    try {
        $terminalState = if ($null -ne $result -and $null -ne $result.PSObject.Properties['TerminalOutcome']) { [string]$result.TerminalOutcome } else { if ($null -ne $result) { [string]$result.Outcome } else { '' } }
        if ($terminalState -eq 'blocked') {
            [void](Update-SUSafetyBlockTracking -Config $Config -Reasons @($result.Reasons) -AllowDeferral)
        }
        else {
            [void](Update-SUSafetyBlockTracking -Config $Config -Reasons @() -Reset)
        }
    }
    catch { }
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

        $processStartTimeUtc = $null
        try {
            $monitorProcess = Get-Process -Id $PID -ErrorAction Stop
            if ($null -ne $monitorProcess) { $processStartTimeUtc = $monitorProcess.StartTime.ToUniversalTime().ToString('o') }
        }
        catch { $processStartTimeUtc = $null }

        Write-SULog -Event 'monitor_started' -Config $config -Data @{
            process_id = $PID; boot_time_utc = $bootTime; process_start_time_utc = $processStartTimeUtc
        }
        [void](Update-SUState -Mutate {
            param($s)
            $s.monitor.processId = $PID
            $s.monitor.startedAtUtc = Get-SUNowUtcString
            $s.monitor.processStartTimeUtc = $processStartTimeUtc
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
