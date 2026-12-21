function Get-SUDefaultState {
    return [pscustomobject]@{
        schemaVersion       = 1
        updatedAtUtc        = $null
        monitor             = [pscustomobject]@{
            processId       = $null
            startedAtUtc    = $null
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
    }
}

function Repair-SUStateShape {
    param([Parameter(Mandatory = $true)][object]$State)
    $defaults = Get-SUDefaultState
    $merged = Merge-SUObjectDefaults -Defaults $defaults -Actual $State
    if ($null -eq $merged.monitor -or -not ($merged.monitor -is [pscustomobject])) {
        $merged.monitor = $defaults.monitor
    }
    foreach ($name in @('queue', 'lastSkipped', 'lastPauseReasons')) {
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

function Read-SUState {
    param([switch]$Strict)
    $path = Get-SUPath 'state'
    if (-not (Test-Path -LiteralPath $path)) {
        return (Get-SUDefaultState)
    }
    try {
        return (Repair-SUStateShape -State (Read-SUJsonFile -Path $path))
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
