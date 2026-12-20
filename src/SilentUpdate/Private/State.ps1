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
    if ($null -eq $merged.queue) { $merged.queue = @() }
    if ($null -eq $merged.lastSkipped) { $merged.lastSkipped = @() }
    if ($null -eq $merged.lastPauseReasons) { $merged.lastPauseReasons = @() }
    return $merged
}

function Read-SUState {
    $path = Get-SUPath 'state'
    if (-not (Test-Path -LiteralPath $path)) {
        return (Get-SUDefaultState)
    }
    try {
        return (Repair-SUStateShape -State (Read-SUJsonFile -Path $path))
    }
    catch {
        return (Get-SUDefaultState)
    }
}

function Write-SUState {
    param([Parameter(Mandatory = $true)][object]$State)
    $State.updatedAtUtc = Get-SUNowUtcString
    Write-SUJsonAtomic -Path (Get-SUPath 'state') -Object $State -Depth 14
}

function Initialize-SUStateFileIfMissing {
    if (-not (Test-Path -LiteralPath (Get-SUPath 'state'))) {
        Write-SUState -State (Get-SUDefaultState)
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
        $state = Read-SUState
        $updated = & $Mutate $state
        if ($null -ne $updated -and $updated -is [pscustomobject]) {
            $state = Repair-SUStateShape -State $updated
        }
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
        pauseReason    = $null
        stopRequested  = $false
        stopRequestedAtUtc = $null
        updatedAtUtc   = $null
    }
}

function Repair-SUControlShape {
    param([Parameter(Mandatory = $true)][object]$Control)
    return (Merge-SUObjectDefaults -Defaults (Get-SUDefaultControl) -Actual $Control)
}

function Read-SUControl {
    $path = Get-SUPath 'control'
    if (-not (Test-Path -LiteralPath $path)) {
        return (Get-SUDefaultControl)
    }
    try {
        return (Repair-SUControlShape -Control (Read-SUJsonFile -Path $path))
    }
    catch {
        return (Get-SUDefaultControl)
    }
}

function Write-SUControl {
    param([Parameter(Mandatory = $true)][object]$Control)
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
        $control = Read-SUControl
        $updated = & $Mutate $control
        if ($null -ne $updated -and $updated -is [pscustomobject]) {
            $control = Repair-SUControlShape -Control $updated
        }
        Write-SUControl -Control $control
        return $control
    }
    finally {
        Exit-SUResourceLock -Lock $lock
    }
}

function Initialize-SUControlIfMissing {
    if (-not (Test-Path -LiteralPath (Get-SUPath 'control'))) {
        Write-SUControl -Control (Get-SUDefaultControl)
    }
}
