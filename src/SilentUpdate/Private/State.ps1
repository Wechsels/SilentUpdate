function Get-SUDefaultState {
    return [pscustomobject]@{
        schemaVersion       = 1
        updatedAtUtc        = $null
        monitor             = [pscustomobject]@{
            processId       = $null
            startedAtUtc    = $null
            processStartTimeUtc = $null
            lastHeartbeatAt = $null
            lastCycleAtUtc  = $null
            running         = $false
        }
        phase               = 'starting'
        idleSinceUtc        = $null
        lastIdleState       = $false
        lastPauseReasons    = @()
        lastEvaluation      = $null
        lastDiscoveryAtUtc  = $null
        nextDiscoveryAtUtc  = $null
        lastFullRunDate     = $null
        queue               = @()
        lastSkipped         = @()
        activePackage       = $null
        orphanProcess       = $null
        lastMaintenance     = $null
        lastCompletedAtUtc  = $null
        safetyBlockedSinceUtc  = $null
        softBlockedSinceUtc    = $null
        softBlockedReasons     = @()
        deferralThresholdHours = $null
        deferralOverrideAtUtc  = $null
        blockLogKey            = $null
        blockLogDate           = $null
    }
}

function Repair-SUStateShape {
    param([Parameter(Mandatory = $true)][object]$State)
    $defaults = Get-SUDefaultState
    $merged = Merge-SUObjectDefaults -Defaults $defaults -Actual $State
    if ($null -eq $merged.monitor -or -not ($merged.monitor -is [pscustomobject])) {
        $merged.monitor = $defaults.monitor
    }
    foreach ($name in @('queue', 'lastSkipped', 'lastPauseReasons', 'softBlockedReasons')) {
        $value = $merged.PSObject.Properties[$name].Value
        if ($null -eq $value) {
            $merged.$name = @()
        }
        elseif (-not ($value -is [array])) {
            $merged.$name = @($value)
        }
    }
    return $merged
}

function Get-SUProcessProbeResult {
    param([int]$ProcessId)
    $result = [pscustomobject]@{ Found = $false; StartTimeUtc = $null }
    if ($ProcessId -le 0) { return $result }
    try {
        $process = Get-Process -Id $ProcessId -ErrorAction Stop
        if ($null -ne $process) {
            $result.Found = $true
            try { $result.StartTimeUtc = $process.StartTime.ToUniversalTime() } catch { $result.StartTimeUtc = $null }
        }
    }
    catch { }
    return $result
}

function Get-SUOrphanProcessEvaluation {
    param(
        [object]$Orphan,
        [bool]$ProcessFound,
        [object]$ProcessStartTimeUtc,
        [DateTime]$NowUtc,
        [double]$MaxAgeHours = 24,
        [object]$FallbackReferenceUtc = $null
    )

    $evaluation = [pscustomobject]@{
        Keep             = $false
        Disposition      = 'none'
        ProcessStartTimeUtc = $null
        AgeHours         = $null
    }
    if ($null -eq $Orphan -or $null -eq $Orphan.processId) { return $evaluation }
    $orphanPid = 0
    try { $orphanPid = [int]$Orphan.processId } catch { return $evaluation }
    if ($orphanPid -le 0) { return $evaluation }
    if (-not $ProcessFound) {
        $evaluation.Disposition = 'exited'
        return $evaluation
    }

    $startUtc = $null
    if ($null -ne $ProcessStartTimeUtc) {
        try { $startUtc = ([DateTime]$ProcessStartTimeUtc).ToUniversalTime() } catch { $startUtc = $null }
    }
    $evaluation.ProcessStartTimeUtc = $startUtc

    $expectedUtc = $null
    $expectedProperty = $Orphan.PSObject.Properties['processStartTimeUtc']
    if ($null -ne $expectedProperty -and $null -ne $expectedProperty.Value -and -not [string]::IsNullOrWhiteSpace([string]$expectedProperty.Value)) {
        $expectedUtc = ConvertTo-SUUtcDate -Value $expectedProperty.Value
    }
    if ($null -ne $expectedUtc) {
        if ($null -ne $startUtc) {
            if ([math]::Abs(($startUtc - $expectedUtc).TotalSeconds) -le 2.0) {
                $evaluation.Keep = $true
                $evaluation.Disposition = 'alive_start_time'
                return $evaluation
            }
            $evaluation.Keep = $false
            $evaluation.Disposition = 'pid_reused'
            return $evaluation
        }
    }

    $referenceUtc = $null
    $detectedProperty = $Orphan.PSObject.Properties['detectedAtUtc']
    if ($null -ne $detectedProperty -and $null -ne $detectedProperty.Value -and -not [string]::IsNullOrWhiteSpace([string]$detectedProperty.Value)) {
        $referenceUtc = ConvertTo-SUUtcDate -Value $detectedProperty.Value
    }
    if ($null -eq $referenceUtc -and $null -ne $FallbackReferenceUtc -and -not [string]::IsNullOrWhiteSpace([string]$FallbackReferenceUtc)) {
        $referenceUtc = ConvertTo-SUUtcDate -Value $FallbackReferenceUtc
    }
    if ($null -ne $referenceUtc) { $evaluation.AgeHours = ($NowUtc - $referenceUtc).TotalHours }

    if ($null -ne $expectedUtc -and $null -eq $startUtc) {
        if ($null -ne $evaluation.AgeHours -and [double]$evaluation.AgeHours -ge $MaxAgeHours) {
            $evaluation.Disposition = 'expired_unverified'
            return $evaluation
        }
        $evaluation.Keep = $true
        $evaluation.Disposition = 'unverified'
        return $evaluation
    }

    if ($null -ne $startUtc -and $null -ne $referenceUtc) {
        if ($startUtc -gt $referenceUtc.AddSeconds(30)) {
            $evaluation.Disposition = 'pid_reused'
            return $evaluation
        }
        $evaluation.Keep = $true
        $evaluation.Disposition = 'alive'
        return $evaluation
    }

    if ($null -ne $startUtc) {
        $evaluation.Keep = $true
        $evaluation.Disposition = 'alive_legacy'
        return $evaluation
    }

    if ($null -ne $evaluation.AgeHours -and [double]$evaluation.AgeHours -ge $MaxAgeHours) {
        $evaluation.Disposition = 'expired_unverified'
        return $evaluation
    }
    $evaluation.Keep = $true
    $evaluation.Disposition = 'unknown'
    return $evaluation
}

function Resolve-SUStateProcessIdentities {
    param([Parameter(Mandatory = $true)][object]$State)

    $now = [DateTime]::UtcNow
    $monitor = $State.monitor
    if ($null -ne $monitor -and $null -ne $monitor.processId) {
        $monitorPid = 0
        try { $monitorPid = [int]$monitor.processId } catch { $monitorPid = 0 }
        if ($monitorPid -le 0) {
            $monitor.running = $false
        }
        else {
            $probe = Get-SUProcessProbeResult -ProcessId $monitorPid
            if (-not $probe.Found) {
                $monitor.running = $false
            }
            elseif ($null -ne $probe.StartTimeUtc) {
                $expectedUtc = $null
                $expectedProperty = $monitor.PSObject.Properties['processStartTimeUtc']
                if ($null -ne $expectedProperty -and $null -ne $expectedProperty.Value -and -not [string]::IsNullOrWhiteSpace([string]$expectedProperty.Value)) {
                    $expectedUtc = ConvertTo-SUUtcDate -Value $expectedProperty.Value
                }
                $valid = $true
                if ($null -ne $expectedUtc) {
                    $valid = ([math]::Abs(($probe.StartTimeUtc - $expectedUtc).TotalSeconds) -le 2.0)
                }
                else {
                    $startedUtc = $null
                    $startedProperty = $monitor.PSObject.Properties['startedAtUtc']
                    if ($null -ne $startedProperty -and $null -ne $startedProperty.Value -and -not [string]::IsNullOrWhiteSpace([string]$startedProperty.Value)) {
                        $startedUtc = ConvertTo-SUUtcDate -Value $startedProperty.Value
                    }
                    if ($null -ne $startedUtc -and $probe.StartTimeUtc -gt $startedUtc.AddSeconds(60)) {
                        $valid = $false
                    }
                }
                if (-not $valid) { $monitor.running = $false }
            }
        }
    }

    if ($null -ne $State.orphanProcess -and $null -ne $State.orphanProcess.processId) {
        $orphanPid = 0
        try { $orphanPid = [int]$State.orphanProcess.processId } catch { $orphanPid = 0 }
        if ($orphanPid -le 0) {
            $State.orphanProcess = $null
        }
        else {
            $probe = Get-SUProcessProbeResult -ProcessId $orphanPid
            $evaluation = Get-SUOrphanProcessEvaluation -Orphan $State.orphanProcess -ProcessFound $probe.Found `
                -ProcessStartTimeUtc $probe.StartTimeUtc -NowUtc $now -FallbackReferenceUtc $State.updatedAtUtc
            if (-not $evaluation.Keep) {
                $State.orphanProcess = $null
            }
            elseif ($null -ne $evaluation.ProcessStartTimeUtc) {
                $startProperty = $State.orphanProcess.PSObject.Properties['processStartTimeUtc']
                if ($null -eq $startProperty -or $null -eq $startProperty.Value) {
                    $State.orphanProcess | Add-Member -NotePropertyName 'processStartTimeUtc' -NotePropertyValue $evaluation.ProcessStartTimeUtc.ToString('o') -Force
                }
            }
        }
    }

    return $State
}

function Repair-SUStaleProcessState {
    param([object]$Config)

    $result = [pscustomobject]@{
        OrphanCleared  = $false
        MonitorCleared = $false
        Disposition    = $null
        OrphanProcessId = $null
        OrphanPackageId = $null
    }
    $path = Get-SUPath 'state'
    if (-not (Test-Path -LiteralPath $path)) { return $result }
    $raw = $null
    try { $raw = Repair-SUStateShape -State (Read-SUJsonFile -Path $path) } catch { return $result }
    if ($null -eq $raw) { return $result }

    $now = [DateTime]::UtcNow
    $mutate = $false
    $orphanCleared = $false
    $orphanDisposition = $null
    $orphanPid = $null
    $orphanPackage = $null
    $orphanStartText = $null
    $monitorCleared = $false
    $monitorPid = $null

    if ($null -ne $raw.orphanProcess -and $null -ne $raw.orphanProcess.processId) {
        $opid = 0
        try { $opid = [int]$raw.orphanProcess.processId } catch { $opid = 0 }
        if ($opid -le 0) {
            $orphanCleared = $true
            $orphanDisposition = 'invalid_pid'
            $mutate = $true
        }
        else {
            $probe = Get-SUProcessProbeResult -ProcessId $opid
            $evaluation = Get-SUOrphanProcessEvaluation -Orphan $raw.orphanProcess -ProcessFound $probe.Found `
                -ProcessStartTimeUtc $probe.StartTimeUtc -NowUtc $now -FallbackReferenceUtc $raw.updatedAtUtc
            if (-not $evaluation.Keep) {
                $orphanCleared = $true
                $orphanDisposition = $evaluation.Disposition
                $orphanPid = $opid
                $packageProperty = $raw.orphanProcess.PSObject.Properties['packageId']
                if ($null -ne $packageProperty -and $null -ne $packageProperty.Value) { $orphanPackage = [string]$packageProperty.Value }
                $mutate = $true
            }
            elseif ($null -ne $evaluation.ProcessStartTimeUtc) {
                $startProperty = $raw.orphanProcess.PSObject.Properties['processStartTimeUtc']
                if ($null -eq $startProperty -or $null -eq $startProperty.Value) {
                    $orphanStartText = $evaluation.ProcessStartTimeUtc.ToString('o')
                    $mutate = $true
                }
            }
        }
    }

    if ($null -ne $raw.monitor -and [bool]$raw.monitor.running -and $null -ne $raw.monitor.processId) {
        $mpid = 0
        try { $mpid = [int]$raw.monitor.processId } catch { $mpid = 0 }
        $stale = $false
        if ($mpid -le 0) { $stale = $true }
        else {
            $probe = Get-SUProcessProbeResult -ProcessId $mpid
            if (-not $probe.Found) { $stale = $true }
            elseif ($null -ne $probe.StartTimeUtc) {
                $expectedUtc = $null
                $expectedProperty = $raw.monitor.PSObject.Properties['processStartTimeUtc']
                if ($null -ne $expectedProperty -and $null -ne $expectedProperty.Value -and -not [string]::IsNullOrWhiteSpace([string]$expectedProperty.Value)) {
                    $expectedUtc = ConvertTo-SUUtcDate -Value $expectedProperty.Value
                }
                if ($null -ne $expectedUtc) {
                    if ([math]::Abs(($probe.StartTimeUtc - $expectedUtc).TotalSeconds) -gt 2.0) { $stale = $true }
                }
                else {
                    $startedUtc = $null
                    $startedProperty = $raw.monitor.PSObject.Properties['startedAtUtc']
                    if ($null -ne $startedProperty -and $null -ne $startedProperty.Value -and -not [string]::IsNullOrWhiteSpace([string]$startedProperty.Value)) {
                        $startedUtc = ConvertTo-SUUtcDate -Value $startedProperty.Value
                    }
                    if ($null -ne $startedUtc -and $probe.StartTimeUtc -gt $startedUtc.AddSeconds(60)) { $stale = $true }
                }
            }
        }
        if ($stale) {
            $monitorCleared = $true
            $monitorPid = $mpid
            $mutate = $true
        }
    }

    if ($mutate) {
        try {
            [void](Update-SUState -Mutate {
                param($s)
                if ($orphanCleared) { $s.orphanProcess = $null }
                elseif ($null -ne $orphanStartText -and $null -ne $s.orphanProcess) {
                    $s.orphanProcess | Add-Member -NotePropertyName 'processStartTimeUtc' -NotePropertyValue $orphanStartText -Force
                }
                if ($monitorCleared) { $s.monitor.running = $false; $s.activePackage = $null }
            })
        }
        catch { }
    }

    if ($orphanCleared) {
        try {
            $orphanPidText = if ($null -eq $orphanPid) { '' } else { [string]$orphanPid }
            Write-SULog -Event 'orphan_process_cleared' -Level 'WARN' -Config $Config `
                -Message (Get-SUText 'log.orphan_process_cleared' -Arguments @($orphanPidText, $orphanPackage, $orphanDisposition)) `
                -Data @{ process_id = $orphanPidText; package_id = [string]$orphanPackage; disposition = [string]$orphanDisposition }
        }
        catch { }
    }
    if ($monitorCleared) {
        try {
            $monitorPidText = if ($null -eq $monitorPid) { '' } else { [string]$monitorPid }
            Write-SULog -Event 'monitor_identity_cleared' -Level 'WARN' -Config $Config `
                -Message (Get-SUText 'log.monitor_identity_cleared' -Arguments @($monitorPidText)) `
                -Data @{ process_id = $monitorPidText }
        }
        catch { }
    }

    $result.OrphanCleared = $orphanCleared
    $result.MonitorCleared = $monitorCleared
    $result.Disposition = $orphanDisposition
    $result.OrphanProcessId = $orphanPid
    $result.OrphanPackageId = $orphanPackage
    return $result
}

function Read-SUState {
    param([switch]$Strict)
    $path = Get-SUPath 'state'
    if (-not (Test-Path -LiteralPath $path)) {
        return (Get-SUDefaultState)
    }
    try {
        $state = Repair-SUStateShape -State (Read-SUJsonFile -Path $path)
        return (Resolve-SUStateProcessIdentities -State $state)
    }
    catch {
        if ($Strict) { throw }
        return (Get-SUDefaultState)
    }
}

function Write-SUState {
    param([Parameter(Mandatory = $true)][object]$State)
    $State = Repair-SUStateShape -State $State
    $State.updatedAtUtc = Get-SUNowUtcString
    Write-SUJsonAtomic -Path (Get-SUPath 'state') -Object $State -Depth 14
}

function Initialize-SUStateFileIfMissing {
    $path = Get-SUPath 'state'
    if (Test-Path -LiteralPath $path) { return }
    $lock = Enter-SUResourceLock -Kind 'State' -TimeoutMilliseconds 5000
    if ($null -eq $lock) { return }
    try {
        if (-not (Test-Path -LiteralPath $path)) {
            Write-SUState -State (Get-SUDefaultState)
        }
    }
    finally {
        Exit-SUResourceLock -Lock $lock
    }
}

function Enter-SUResourceLock {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Monitor', 'Maintenance', 'State', 'Log', 'History', 'Control')][string]$Kind,
        [string]$RootPath,
        [int]$TimeoutMilliseconds = 5000
    )

    $name = Get-SUScopedResourceName -Kind $Kind -RootPath $RootPath
    $mutex = New-Object System.Threading.Mutex($false, $name)
    $acquired = $false
    $abandoned = $false
    try {
        try {
            $acquired = $mutex.WaitOne($TimeoutMilliseconds)
        }
        catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
            $abandoned = $true
        }
        if (-not $acquired) {
            $mutex.Dispose()
            return $null
        }
        return [pscustomobject]@{ Mutex = $mutex; Name = $name; Abandoned = $abandoned }
    }
    catch {
        $mutex.Dispose()
        throw
    }
}

function Exit-SUResourceLock {
    param([object]$Lock)
    if ($null -eq $Lock) { return }
    try { $Lock.Mutex.ReleaseMutex() } catch { }
    try { $Lock.Mutex.Dispose() } catch { }
}

function Test-SUResourceLockAvailable {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Monitor', 'Maintenance', 'State', 'Log', 'History', 'Control')][string]$Kind,
        [string]$RootPath
    )
    $lock = Enter-SUResourceLock -Kind $Kind -RootPath $RootPath -TimeoutMilliseconds 0
    if ($null -eq $lock) { return $false }
    Exit-SUResourceLock -Lock $lock
    return $true
}

function Update-SUState {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Mutate,
        [string]$RootPath,
        [int]$TimeoutMilliseconds = 5000
    )

    $lock = Enter-SUResourceLock -Kind 'State' -RootPath $RootPath -TimeoutMilliseconds $TimeoutMilliseconds
    if ($null -eq $lock) {
        throw 'Unable to acquire the SilentUpdate state lock.'
    }
    try {
        $state = Read-SUState -Strict
        $updated = & $Mutate $state
        if ($null -ne $updated -and $updated -is [pscustomobject]) {
            $state = $updated
        }
        $state = Repair-SUStateShape -State $state
        Write-SUState -State $state
        return $state
    }
    finally {
        Exit-SUResourceLock -Lock $lock
    }
}

function Get-SUDefaultControl {
    return [pscustomobject]@{
        schemaVersion  = 1
        manualPaused   = $false
        pausedAtUtc    = $null
        pauseUntilUtc  = $null
        pauseReason    = $null
        stopRequested  = $false
        stopRequestedAtUtc = $null
        updatedAtUtc   = $null
    }
}

function Repair-SUControlShape {
    param([Parameter(Mandatory = $true)][object]$Control)
    $repaired = Merge-SUObjectDefaults -Defaults (Get-SUDefaultControl) -Actual $Control
    if ($null -ne $repaired.pauseUntilUtc -and [string]::IsNullOrWhiteSpace([string]$repaired.pauseUntilUtc)) {
        $repaired.pauseUntilUtc = $null
    }
    return $repaired
}

function Test-SUControlPauseExpired {
    param(
        [Parameter(Mandatory = $true)][object]$Control,
        [DateTime]$NowUtc = ([DateTime]::UtcNow)
    )
    if (-not [bool]$Control.manualPaused) { return $false }
    if ([string]::IsNullOrWhiteSpace([string]$Control.pauseUntilUtc)) { return $false }
    $until = ConvertTo-SUUtcDate -Value $Control.pauseUntilUtc
    if ($null -eq $until) { return $false }
    return ($until -le $NowUtc)
}

function Clear-SUControlPause {
    param([Parameter(Mandatory = $true)][object]$Control)
    $Control.manualPaused = $false
    $Control.pausedAtUtc = $null
    $Control.pauseUntilUtc = $null
    $Control.pauseReason = $null
    return $Control
}

function Read-SUControl {
    param([switch]$Strict)
    $path = Get-SUPath 'control'
    if (-not (Test-Path -LiteralPath $path)) {
        return (Get-SUDefaultControl)
    }
    try {
        $control = Repair-SUControlShape -Control (Read-SUJsonFile -Path $path)
    }
    catch {
        if ($Strict) { throw }
        return (Get-SUDefaultControl)
    }
    if (-not (Test-SUControlPauseExpired -Control $control)) {
        return $control
    }

    $lock = Enter-SUResourceLock -Kind 'Control' -TimeoutMilliseconds 5000
    if ($null -eq $lock) {
        return (Clear-SUControlPause -Control $control)
    }
    try {
        try {
            $fresh = Repair-SUControlShape -Control (Read-SUJsonFile -Path $path)
        }
        catch {
            if ($Strict) { throw }
            return $control
        }
        if (Test-SUControlPauseExpired -Control $fresh) {
            [void](Clear-SUControlPause -Control $fresh)
            Write-SUControl -Control $fresh
        }
        return $fresh
    }
    finally {
        Exit-SUResourceLock -Lock $lock
    }
}

function Write-SUControl {
    param([Parameter(Mandatory = $true)][object]$Control)
    $Control = Repair-SUControlShape -Control $Control
    $Control.updatedAtUtc = Get-SUNowUtcString
    Write-SUJsonAtomic -Path (Get-SUPath 'control') -Object $Control -Depth 8
}

function Update-SUControl {
    param([Parameter(Mandatory = $true)][scriptblock]$Mutate)

    $lock = Enter-SUResourceLock -Kind 'Control' -TimeoutMilliseconds 5000
    if ($null -eq $lock) {
        throw 'Unable to acquire the SilentUpdate control lock.'
    }
    try {
        $control = Read-SUControl -Strict
        $updated = & $Mutate $control
        if ($null -ne $updated -and $updated -is [pscustomobject]) {
            $control = $updated
        }
        $control = Repair-SUControlShape -Control $control
        Write-SUControl -Control $control
        return $control
    }
    finally {
        Exit-SUResourceLock -Lock $lock
    }
}

function Initialize-SUControlIfMissing {
    $path = Get-SUPath 'control'
    if (Test-Path -LiteralPath $path) { return }
    $lock = Enter-SUResourceLock -Kind 'Control' -TimeoutMilliseconds 5000
    if ($null -eq $lock) { return }
    try {
        if (-not (Test-Path -LiteralPath $path)) {
            Write-SUControl -Control (Get-SUDefaultControl)
        }
    }
    finally {
        Exit-SUResourceLock -Lock $lock
    }
}
