function Copy-SUQueueItem {
    param([Parameter(Mandatory = $true)][object]$Item)
    $copy = (($Item | ConvertTo-Json -Depth 8 -Compress) | ConvertFrom-Json)
    return (Repair-SUQueueItemShape -Item $copy)
}

function Repair-SUQueueItemShape {
    param([Parameter(Mandatory = $true)][object]$Item)
    $defaults = [ordered]@{
        Id = ''; Name = ''; Source = 'winget'; FromVersion = ''; ToVersion = ''; Scope = 'User'
        InstallerTypes = @(); Status = 'pending'; AttemptsToday = 0; AttemptDate = $null; TotalAttempts = 0
        NextEligibleAtUtc = $null; LastAttemptAtUtc = $null; LastExitCode = $null; LastExitCodeHex = $null
        LastErrorCode = $null; LastErrorText = $null; LastDurationSeconds = $null
    }
    foreach ($key in $defaults.Keys) {
        if ($null -eq $Item.PSObject.Properties[$key]) {
            $Item | Add-Member -NotePropertyName $key -NotePropertyValue $defaults[$key]
        }
    }
    return $Item
}

function New-SUQueueItemFromPackage {
    param(
        [Parameter(Mandatory = $true)][object]$Package,
        [Parameter(Mandatory = $true)][string]$NowUtc
    )
    return [pscustomobject]@{
        Id                  = [string]$Package.Id
        Name                = [string]$Package.Name
        Source              = [string]$Package.Source
        FromVersion         = [string]$Package.Version
        ToVersion           = [string]$Package.Available
        Scope               = [string]$Package.Scope
        InstallerTypes      = @($Package.InstallerTypes)
        Status              = 'pending'
        AttemptsToday       = 0
        AttemptDate         = $null
        TotalAttempts       = 0
        NextEligibleAtUtc   = $NowUtc
        LastAttemptAtUtc    = $null
        LastExitCode        = $null
        LastExitCodeHex     = $null
        LastErrorCode       = $null
        LastErrorText       = $null
        LastDurationSeconds = $null
    }
}

function Update-SUQueueItemAfterFailure {
    param(
        [Parameter(Mandatory = $true)][object]$Item,
        [Parameter(Mandatory = $true)][object]$Result,
        [Parameter(Mandatory = $true)][object]$Config,
        [DateTime]$NowUtc = [DateTime]::UtcNow
    )
    $retry = $Config.schedule.retry
    $maxAttempts = [int]$retry.maxAttemptsPerDay
    $attemptsToday = [int]$Item.AttemptsToday
    $nextEligible = $null
    $exhausted = $false
    if ($attemptsToday -ge $maxAttempts) {
        $tomorrow = $NowUtc.ToLocalTime().Date.AddDays(1).AddMinutes(5)
        $nextEligible = $tomorrow.ToUniversalTime().ToString('o')
        $exhausted = $true
    }
    else {
        $base = [double]$retry.baseDelayMinutes
        $max = [double]$retry.maxDelayMinutes
        $exponent = [math]::Max(0, [int]$Item.TotalAttempts - 1)
        $minutes = [math]::Min($max, $base * [math]::Pow(2, $exponent))
        $nextEligible = $NowUtc.AddMinutes($minutes).ToString('o')
    }

    $Item.Status = 'failed'
    $Item.NextEligibleAtUtc = $nextEligible
    $Item.LastExitCode = $Result.ExitCode
    $Item.LastExitCodeHex = $Result.ExitCodeHex
    $Item.LastErrorCode = $Result.ErrorCode
    $Item.LastErrorText = [string]$Result.ErrorText
    $Item.LastDurationSeconds = $Result.DurationSeconds
    $Item | Add-Member -NotePropertyName ExhaustedToday -NotePropertyValue $exhausted -Force
    return $Item
}

function Get-SUQueueDecision {
    param(
        [Parameter(Mandatory = $true)][object]$State,
        [Parameter(Mandatory = $true)][object]$Config,
        [switch]$Manual
    )

    $now = [DateTime]::UtcNow
    $today = Get-SULocalDateText
    $nextDiscovery = ConvertTo-SUUtcDate -Value $State.nextDiscoveryAtUtc
    $fullRunDue = ([string]$State.lastFullRunDate -ne $today -and ($null -eq $nextDiscovery -or $nextDiscovery -le $now))
    if ($fullRunDue) {
        return [pscustomobject]@{ Type = 'full'; Queue = @(); NotDue = @($State.queue | Where-Object { $null -ne $_ }); Reason = 'daily_discovery_due' }
    }

    $queue = @($State.queue | Where-Object { $null -ne $_ })
    $due = New-Object 'System.Collections.Generic.List[object]'
    $notDue = New-Object 'System.Collections.Generic.List[object]'
    $maxAttemptsPerDay = [int]$Config.schedule.retry.maxAttemptsPerDay
    foreach ($item in $queue) {
        $attemptDateProp = $item.PSObject.Properties['AttemptDate']
        $attemptsTodayProp = $item.PSObject.Properties['AttemptsToday']
        $attemptDate = if ($null -ne $attemptDateProp) { [string]$attemptDateProp.Value } else { '' }
        $attemptsToday = if ($null -ne $attemptsTodayProp -and $null -ne $attemptsTodayProp.Value) { [int]$attemptsTodayProp.Value } else { 0 }
        $dailyCapReached = ($maxAttemptsPerDay -gt 0 -and $attemptDate -eq $today -and $attemptsToday -ge $maxAttemptsPerDay)
        $eligibleAt = ConvertTo-SUUtcDate -Value $item.NextEligibleAtUtc
        $isPending = ([string]$item.Status -eq 'pending')
        if ($dailyCapReached) {
            $notDue.Add($item)
            continue
        }
        if ($Manual -or $isPending -or $null -eq $eligibleAt -or $eligibleAt -le $now) {
            $due.Add($item)
        }
        else {
            $notDue.Add($item)
        }
    }
    if ($due.Count -gt 0) {
        return [pscustomobject]@{ Type = 'queue'; Queue = @($due.ToArray()); NotDue = @($notDue.ToArray()); Reason = 'queue_due' }
    }

    $reason = if ($queue.Count -gt 0) { 'retry_cooldown' } elseif ($null -ne $nextDiscovery -and $nextDiscovery -gt $now) { 'discovery_cooldown' } else { 'daily_limit' }
    return [pscustomobject]@{ Type = 'none'; Queue = @(); NotDue = @($queue); Reason = $reason }
}

function Set-SUMaintenanceActivePackageState {
    param(
        [Parameter(Mandatory = $true)][object]$Item,
        [string]$RunId
    )
    [void](Update-SUState -Mutate {
        param($s)
        $s.phase = 'maintaining'
        $s.activePackage = [pscustomobject]@{
            Id = $Item.Id; Name = $Item.Name; FromVersion = $Item.FromVersion
            ToVersion = $Item.ToVersion; RunId = $RunId; StartedAtUtc = Get-SUNowUtcString
        }
    })
}

function Set-SUMaintenancePackageEndedState {
    param(
        [string]$ItemId,
        [object]$RemainingItem
    )
    [void](Update-SUState -Mutate {
        param($s)
        $s.activePackage = $null
        $preserved = @($s.queue | Where-Object { $null -ne $_ -and [string]$_.Id -ne $ItemId })
        if ($null -ne $RemainingItem) {
            $s.queue = @($preserved + @($RemainingItem))
        }
        else {
            $s.queue = @($preserved)
        }
    })
}

function Invoke-SUQueue {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [Parameter(Mandatory = $true)][object[]]$Queue,
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][string]$Trigger,
        [switch]$Manual,
        [hashtable]$Hooks = @{}
    )

    $pending = New-Object 'System.Collections.ArrayList'
    foreach ($item in @($Queue)) {
        if ($null -ne $item) { [void]$pending.Add((Copy-SUQueueItem -Item $item)) }
    }
    $deferred = New-Object 'System.Collections.ArrayList'
    $results = New-Object 'System.Collections.ArrayList'
    $succeeded = 0
    $failed = 0
    $processed = 0
    $root = Get-SURootPath
    $idleThresholdSeconds = [double]$Config.monitor.idleThresholdMinutes * 60.0

    $getControlHook = if ($Hooks.ContainsKey('GetControl')) { $Hooks.GetControl } else {
        { param($hookRoot) Read-SUControl }
    }
    $getIdleHook = if ($Hooks.ContainsKey('GetIdleSeconds')) { $Hooks.GetIdleSeconds } else {
        { Get-SUIdleSeconds }
    }
    $testSafetyHook = if ($Hooks.ContainsKey('TestSafety')) { $Hooks.TestSafety } else {
        { param($hookConfig, $hookRequireIdle) Test-SUSafety -Config $hookConfig -RootPath $root -RequireIdle:$hookRequireIdle }
    }
    $invokePackageHook = if ($Hooks.ContainsKey('InvokePackage')) { $Hooks.InvokePackage } else {
        { param($package, $hookConfig, $hookRoot, $hookManual) Invoke-SUPackageUpdate -Package $package -Config $hookConfig -Manual:$hookManual }
    }
    $onStartHook = if ($Hooks.ContainsKey('OnPackageStart')) { $Hooks.OnPackageStart } else { $null }
    $onEndHook = if ($Hooks.ContainsKey('OnPackageEnd')) { $Hooks.OnPackageEnd } else { $null }
    $getNowHook = if ($Hooks.ContainsKey('GetNow')) { $Hooks.GetNow } else {
        { Get-Date }
    }

    $maxPackagesPerRun = 0
    if ($null -ne $Config -and $null -ne $Config.schedule -and $null -ne $Config.schedule.PSObject.Properties['maxPackagesPerRun'] -and $null -ne $Config.schedule.maxPackagesPerRun) {
        $maxPackagesPerRun = [int]$Config.schedule.maxPackagesPerRun
    }
    $maxAttemptsPerDay = [int]$Config.schedule.retry.maxAttemptsPerDay
    $skippedExhausted = $false

    while ($pending.Count -gt 0) {
        $control = & $getControlHook $root
        if ($null -ne $control -and $control.stopRequested) {
            return [pscustomobject]@{
                Outcome = 'interrupted'; Reason = 'stop_requested'; Reasons = @('stop_requested'); Queue = @($deferred.ToArray()) + @($pending.ToArray())
                Results = @($results.ToArray()); Processed = $processed; Succeeded = $succeeded; Failed = $failed
            }
        }
        if (-not $Manual -and $null -ne $control -and $control.manualPaused) {
            return [pscustomobject]@{
                Outcome = 'interrupted'; Reason = 'pause_requested'; Reasons = @('pause_requested'); Queue = @($deferred.ToArray()) + @($pending.ToArray())
                Results = @($results.ToArray()); Processed = $processed; Succeeded = $succeeded; Failed = $failed
            }
        }
        if (-not $Manual) {
            $nowLocal = & $getNowHook
            if (-not (Test-SUScheduleWindow -Config $Config -Time $nowLocal)) {
                return [pscustomobject]@{
                    Outcome = 'interrupted'; Reason = 'outside_window'; Reasons = @('outside_window'); Queue = @($deferred.ToArray()) + @($pending.ToArray())
                    Results = @($results.ToArray()); Processed = $processed; Succeeded = $succeeded; Failed = $failed
                }
            }
        }

        $candidate = $pending[0]
        $filterReason = $null
        if ($Hooks.ContainsKey('TestPackageFilter')) {
            $filterReason = & $Hooks.TestPackageFilter $Config ([string]$candidate.Id) ([string]$candidate.Name) ([string]$candidate.Source)
        }
        else {
            $filterReason = Test-SUPackageFilter -Config $Config -Id $candidate.Id -Name $candidate.Name -Source $candidate.Source
        }
        if ($null -ne $filterReason -and -not [string]::IsNullOrWhiteSpace([string]$filterReason)) {
            $pending.RemoveAt(0)
            $filterCode = [string]$filterReason
            $filterText = Get-SUText "reason.$filterCode"
            if ([string]::IsNullOrEmpty($filterText)) { $filterText = $filterCode }
            Write-SULog -Event 'candidate_skipped' -Config $Config -Data @{
                run_id = $RunId; package_id = $candidate.Id; reason_code = $filterCode
            }
            Add-SUSkippedHistoryEntries -Skipped @([pscustomobject]@{
                Id = $candidate.Id; Name = $candidate.Name; Source = $candidate.Source
                Version = $candidate.FromVersion; Available = $candidate.ToVersion
                ReasonCode = $filterCode; Reason = $filterText
            }) -RunId $RunId -Trigger $Trigger -Config $Config
            continue
        }

        $candidateDateProp = $candidate.PSObject.Properties['AttemptDate']
        $candidateAttemptsProp = $candidate.PSObject.Properties['AttemptsToday']
        $candidateDate = if ($null -ne $candidateDateProp) { [string]$candidateDateProp.Value } else { '' }
        $candidateAttempts = if ($null -ne $candidateAttemptsProp -and $null -ne $candidateAttemptsProp.Value) { [int]$candidateAttemptsProp.Value } else { 0 }
        if ($maxAttemptsPerDay -gt 0 -and $candidateDate -eq (Get-SULocalDateText) -and $candidateAttempts -ge $maxAttemptsPerDay) {
            $pending.RemoveAt(0)
            [void]$deferred.Add($candidate)
            $skippedExhausted = $true
            continue
        }

        if ($maxPackagesPerRun -gt 0 -and $processed -ge $maxPackagesPerRun) {
            return [pscustomobject]@{
                Outcome = 'interrupted'; Reason = 'batch_limit'; Reasons = @('batch_limit'); Queue = @($deferred.ToArray()) + @($pending.ToArray())
                Results = @($results.ToArray()); Processed = $processed; Succeeded = $succeeded; Failed = $failed
            }
        }

        $idleBefore = & $getIdleHook
        if (-not $Manual -and ([bool]$Config.safety.requireIdle) -and ($null -eq $idleBefore -or [double]$idleBefore -lt $idleThresholdSeconds)) {
            return [pscustomobject]@{
                Outcome = 'interrupted'; Reason = 'user_active'; Reasons = @('user_active'); Queue = @($deferred.ToArray()) + @($pending.ToArray())
                Results = @($results.ToArray()); Processed = $processed; Succeeded = $succeeded; Failed = $failed
            }
        }

        $safety = & $testSafetyHook $Config (-not $Manual)
        if ($null -eq $safety -or -not [bool]$safety.Ok) {
            $reasons = if ($null -ne $safety) { @($safety.Reasons) } else { @('safety_probe_failed') }
            return [pscustomobject]@{
                Outcome = 'blocked'; Reason = @($reasons)[0]; Reasons = @($reasons); Queue = @($deferred.ToArray()) + @($pending.ToArray())
                Results = @($results.ToArray()); Processed = $processed; Succeeded = $succeeded; Failed = $failed
            }
        }

        $controlBeforeStart = & $getControlHook $root
        if ($null -ne $controlBeforeStart -and $controlBeforeStart.stopRequested) {
            return [pscustomobject]@{
                Outcome = 'interrupted'; Reason = 'stop_requested'; Reasons = @('stop_requested'); Queue = @($deferred.ToArray()) + @($pending.ToArray())
                Results = @($results.ToArray()); Processed = $processed; Succeeded = $succeeded; Failed = $failed
            }
        }
        if (-not $Manual -and $null -ne $controlBeforeStart -and $controlBeforeStart.manualPaused) {
            return [pscustomobject]@{
                Outcome = 'interrupted'; Reason = 'pause_requested'; Reasons = @('pause_requested'); Queue = @($deferred.ToArray()) + @($pending.ToArray())
                Results = @($results.ToArray()); Processed = $processed; Succeeded = $succeeded; Failed = $failed
            }
        }
        if (-not $Manual) {
            $nowBeforeStart = & $getNowHook
            if (-not (Test-SUScheduleWindow -Config $Config -Time $nowBeforeStart)) {
                return [pscustomobject]@{
                    Outcome = 'interrupted'; Reason = 'outside_window'; Reasons = @('outside_window'); Queue = @($deferred.ToArray()) + @($pending.ToArray())
                    Results = @($results.ToArray()); Processed = $processed; Succeeded = $succeeded; Failed = $failed
                }
            }
        }

        $item = $pending[0]
        $pending.RemoveAt(0)
        $nowUtc = [DateTime]::UtcNow
        $today = Get-SULocalDateText -Time $nowUtc.ToLocalTime()
        if ([string]$item.AttemptDate -ne $today) {
            $item.AttemptDate = $today
            $item.AttemptsToday = 0
        }
        $item.AttemptsToday = [int]$item.AttemptsToday + 1
        $item.TotalAttempts = [int]$item.TotalAttempts + 1
        $item.LastAttemptAtUtc = $nowUtc.ToString('o')

        Write-SULog -Event 'package_start' -Config $Config -Data @{
            run_id = $RunId; package_id = $item.Id; from = $item.FromVersion; to = $item.ToVersion; attempt = $item.TotalAttempts
        }
        if ($null -ne $onStartHook) { & $onStartHook $item $RunId }

        $startedAt = Get-SUNowUtcString
        $packageResult = $null
        try {
            $packageResult = & $invokePackageHook $item $Config $root ([bool]$Manual)
            if ($null -eq $packageResult) {
                throw 'Package hook returned no result.'
            }
        }
        catch {
            $endedAt = Get-SUNowUtcString
            $packageResult = [pscustomobject]@{
                Status = 'failed'; ExitCode = -1; ExitCodeHex = Get-SUExitCodeHex -ExitCode -1
                ErrorCode = 'internal_exception'; ErrorText = $_.Exception.Message
                FromVersion = $item.FromVersion; AfterVersion = $null
                StartedAtUtc = $startedAt; EndedAtUtc = $endedAt; DurationSeconds = 0
                TimedOut = $false; LeavingProcess = $false; ProcessId = $null
                UserInterrupted = $false; InterruptReason = $null; SafeCancelRequested = $false
            }
        }
        finally {
            if ($null -ne $onEndHook) { & $onEndHook $item $packageResult }
        }

        $processed++
        $status = [string]$packageResult.Status
        if ($status -eq 'success') {
            $succeeded++
            $reasonText = Get-SUText 'history.success'
            Write-SULog -Event 'package_success' -Config $Config -Data @{
                run_id = $RunId; package_id = $item.Id; from = $item.FromVersion; after = $packageResult.AfterVersion
            }
        }
        else {
            $failed++
            $updatedItem = Update-SUQueueItemAfterFailure -Item $item -Result $packageResult -Config $Config
            [void]$deferred.Add($updatedItem)
            $reasonText = Get-SUText "reason.$($packageResult.ErrorCode)"
            if ($reasonText -eq "reason.$($packageResult.ErrorCode)") {
                $reasonText = Get-SUText 'reason.winget_failed'
            }
            if ($packageResult.TimedOut) {
                Write-SULog -Event 'package_timeout' -Level 'WARN' -Config $Config -Data @{
                    run_id = $RunId; package_id = $item.Id; process_id = $packageResult.ProcessId
                }
            }
            else {
                Write-SULog -Event 'package_failed' -Level 'WARN' -Config $Config -Data @{
                    run_id = $RunId; package_id = $item.Id; exit_code = $packageResult.ExitCode
                    error_code = $packageResult.ErrorCode; error = $packageResult.ErrorText
                }
            }
        }

        $entry = [pscustomobject]@{
            TimestampUtc        = $packageResult.EndedAtUtc
            RunId               = $RunId
            Trigger             = $Trigger
            PackageId           = $item.Id
            Name                = $item.Name
            Source              = $item.Source
            FromVersion         = $item.FromVersion
            ToVersion           = $item.ToVersion
            AfterVersion        = $packageResult.AfterVersion
            Status              = $status
            ExitCode            = $packageResult.ExitCode
            ExitCodeHex         = $packageResult.ExitCodeHex
            ReasonCode          = $packageResult.ErrorCode
            Reason              = $reasonText
            ErrorText           = $packageResult.ErrorText
            StartedAtUtc        = $packageResult.StartedAtUtc
            EndedAtUtc          = $packageResult.EndedAtUtc
            DurationSeconds     = $packageResult.DurationSeconds
            Attempt             = $item.TotalAttempts
            AttemptsToday       = $item.AttemptsToday
            UserInterrupted     = [bool]$packageResult.UserInterrupted
            SafeCancelRequested = [bool]$packageResult.SafeCancelRequested
        }
        Add-SUHistoryEntry -Entry $entry -Config $Config
        [void]$results.Add($entry)

        if ([bool]$packageResult.TimedOut -or [bool]$packageResult.LeavingProcess) {
            return [pscustomobject]@{
                Outcome = 'interrupted'; Reason = 'package_timeout'; Reasons = @('package_timeout')
                Queue = @($deferred.ToArray()) + @($pending.ToArray()); Results = @($results.ToArray())
                Processed = $processed; Succeeded = $succeeded; Failed = $failed
                OrphanProcessId = $packageResult.ProcessId; OrphanPackageId = $item.Id
            }
        }

        $interruptReason = $null
        if (-not $Manual) {
            $controlAfter = & $getControlHook $root
            if ($null -ne $controlAfter -and $controlAfter.stopRequested) { $interruptReason = 'stop_requested' }
            elseif ($null -ne $controlAfter -and $controlAfter.manualPaused) { $interruptReason = 'pause_requested' }
            elseif ([bool]$Config.safety.requireIdle) {
                $idleAfter = & $getIdleHook
                if ($null -eq $idleAfter -or [double]$idleAfter -lt $idleThresholdSeconds) { $interruptReason = 'user_active' }
            }
        }
        if ($interruptReason) {
            Write-SULog -Event 'maintenance_interrupted' -Config $Config -Data @{ run_id = $RunId; reason = $interruptReason; remaining = ($deferred.Count + $pending.Count) }
            return [pscustomobject]@{
                Outcome = 'interrupted'; Reason = $interruptReason; Reasons = @($interruptReason)
                Queue = @($deferred.ToArray()) + @($pending.ToArray()); Results = @($results.ToArray())
                Processed = $processed; Succeeded = $succeeded; Failed = $failed
            }
        }
    }

    if ($processed -eq 0 -and $skippedExhausted -and $results.Count -eq 0) {
        return [pscustomobject]@{
            Outcome = 'interrupted'; Reason = 'daily_limit'; Reasons = @('daily_limit')
            Queue = @($deferred.ToArray()); Results = @($results.ToArray())
            Processed = $processed; Succeeded = $succeeded; Failed = $failed
        }
    }

    $outcome = if ($failed -eq 0) { 'completed' } else { 'partial_success' }
    return [pscustomobject]@{
        Outcome = $outcome; Reason = $null; Reasons = @()
        Queue = @($deferred.ToArray()); Results = @($results.ToArray())
        Processed = $processed; Succeeded = $succeeded; Failed = $failed
    }
}

function Add-SUSkippedHistoryEntries {
    param(
        [object[]]$Skipped,
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][string]$Trigger,
        [Parameter(Mandatory = $true)][object]$Config
    )
    foreach ($item in @($Skipped)) {
        Add-SUHistoryEntry -Config $Config -Entry ([pscustomobject]@{
            TimestampUtc        = Get-SUNowUtcString
            RunId               = $RunId
            Trigger             = $Trigger
            PackageId           = $item.Id
            Name                = $item.Name
            Source              = $item.Source
            FromVersion         = $item.Version
            ToVersion           = $item.Available
            AfterVersion        = $null
            Status              = 'skipped'
            ExitCode            = $null
            ExitCodeHex         = $null
            ReasonCode          = $item.ReasonCode
            Reason              = $item.Reason
            ErrorText           = ''
            StartedAtUtc        = $null
            EndedAtUtc          = $null
            DurationSeconds     = 0
            Attempt             = 0
            AttemptsToday       = 0
            UserInterrupted     = $false
            SafeCancelRequested = $false
        })
    }
}

function Update-SUMaintenancePauseState {
    param(
        [string[]]$Reasons,
        [object]$Snapshot,
        [object]$Config,
        [string]$Phase = 'blocked'
    )
    $before = Read-SUState
    $previousReasons = @($before.lastPauseReasons | Where-Object { $null -ne $_ })
    $state = Update-SUState -Mutate {
        param($s)
        $s.phase = $Phase
        $s.lastPauseReasons = @($Reasons)
        if ($null -ne $Snapshot) {
            $s.lastEvaluation = [pscustomobject]@{
                CapturedAtUtc      = $Snapshot.CapturedAtUtc
                IdleSeconds        = $Snapshot.IdleSeconds
                AcPowerOk          = $Snapshot.AcPowerOk
                CpuAveragePercent  = $Snapshot.CpuAveragePercent
                MemoryAvailableMB  = $Snapshot.MemoryAvailableMB
                DiskAveragePercent = $Snapshot.DiskAveragePercent
                NetworkOk          = $Snapshot.NetworkOk
                ComputeProcesses   = @($Snapshot.ComputeProcesses)
                TransferProcesses  = @($Snapshot.TransferProcesses)
                ConflictProcesses  = @($Snapshot.ConflictProcesses)
                Errors             = @($Snapshot.Errors)
            }
        }
    }
    $previousKey = ($previousReasons | Sort-Object) -join '|'
    $currentKey = (@($Reasons) | Sort-Object) -join '|'
    if ($previousKey -ne $currentKey) {
        Write-SULog -Event 'maintenance_paused' -Config $Config -Data @{
            reasons = (@($Reasons) -join ','); message = (Get-SUReasonText -Reasons @($Reasons))
        }
    }
    return $state
}

function Invoke-SUMaintenance {
    param(
        [ValidateSet('automatic', 'manual')][string]$Trigger = 'automatic',
        [object]$Config,
        [string]$RootPath
    )

    if ($null -eq $Config) { $Config = Read-SUConfig }
    $manual = ($Trigger -eq 'manual')
    $lockTimeout = [int]$Config.monitor.maintenanceLockWaitSeconds * 1000
    $lock = Enter-SUResourceLock -Kind 'Maintenance' -RootPath $RootPath -TimeoutMilliseconds $lockTimeout
    if ($null -eq $lock) {
        return [pscustomobject]@{
            RunId = $null; Outcome = 'busy'; Reason = 'maintenance_busy'; Reasons = @('maintenance_busy')
            Processed = 0; Succeeded = 0; Failed = 0; Pending = 0
        }
    }

    $runId = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $runStarted = Get-SUNowUtcString
    try {
        $control = Read-SUControl
        if ($control.stopRequested) {
            [void](Update-SUState -Mutate { param($s) $s.phase = 'stopping'; $s.lastPauseReasons = @('stop_requested') })
            $pendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
            return [pscustomobject]@{ RunId = $runId; Outcome = 'paused'; Reason = 'stop_requested'; Reasons = @('stop_requested'); Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingCount }
        }
        if ((Test-SUAdminModeEnabled -Config $Config) -and -not (Test-SUElevated)) {
            [void](Update-SUMaintenancePauseState -Reasons @('elevation_required') -Snapshot $null -Config $Config -Phase 'blocked')
            $pendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
            return [pscustomobject]@{
                RunId = $runId; Outcome = 'blocked'; Reason = 'elevation_required'; Reasons = @('elevation_required')
                Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingCount
            }
        }
        if ($control.manualPaused -and -not $manual) {
            [void](Update-SUMaintenancePauseState -Reasons @('manual_paused') -Snapshot $null -Config $Config -Phase 'paused')
            $pendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
            return [pscustomobject]@{ RunId = $runId; Outcome = 'paused'; Reason = 'manual_paused'; Reasons = @('manual_paused'); Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingCount }
        }
        if (-not $manual -and -not (Test-SUScheduleWindow -Config $Config)) {
            [void](Update-SUMaintenancePauseState -Reasons @('outside_window') -Snapshot $null -Config $Config -Phase 'paused')
            $pendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
            return [pscustomobject]@{ RunId = $runId; Outcome = 'paused'; Reason = 'outside_window'; Reasons = @('outside_window'); Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingCount }
        }

        $state = Read-SUState
        if ($null -ne $state.orphanProcess -and $null -ne $state.orphanProcess.processId) {
            $stillAlive = Get-Process -Id ([int]$state.orphanProcess.processId) -ErrorAction SilentlyContinue
            if ($null -eq $stillAlive) {
                $state = Update-SUState -Mutate { param($s) $s.orphanProcess = $null }
            }
            else {
                # A timeout never gives another installer permission to start, even in manual mode.
                return [pscustomobject]@{
                    RunId = $runId; Outcome = 'blocked'; Reason = 'package_timeout'; Reasons = @('package_timeout')
                    Processed = 0; Succeeded = 0; Failed = 0; Pending = @($state.queue).Count
                }
            }
        }
        $decision = Get-SUQueueDecision -State $state -Config $Config -Manual:$manual
        if ($decision.Type -eq 'none') {
            $state = Update-SUState -Mutate {
                param($s)
                $s.phase = if ($decision.Reason -eq 'daily_limit') { 'idle' } else { 'cooldown' }
                $s.lastPauseReasons = @()
            }
            return [pscustomobject]@{
                RunId = $runId; Outcome = 'no_work'; Reason = $decision.Reason; Reasons = @()
                Processed = 0; Succeeded = 0; Failed = 0; Pending = @($state.queue).Count
            }
        }

        Write-SULog -Event 'maintenance_start' -Config $Config -Data @{ run_id = $runId; trigger = $Trigger; work = $decision.Type }
        $safety = Test-SUSafety -Config $Config -RootPath $RootPath -RequireIdle:(-not $manual)
        if (-not $safety.Ok) {
            [void](Update-SUMaintenancePauseState -Reasons @($safety.Reasons) -Snapshot $safety.Snapshot -Config $Config)
            return [pscustomobject]@{
                RunId = $runId; Outcome = 'blocked'; Reason = @($safety.Reasons)[0]; Reasons = @($safety.Reasons)
                Processed = 0; Succeeded = 0; Failed = 0; Pending = @((Read-SUState).queue).Count
            }
        }

        $queueToRun = @()
        $notDue = @()
        if ($decision.Type -eq 'full') {
            if (-not $manual -and -not (Test-SUScheduleWindow -Config $Config)) {
                [void](Update-SUMaintenancePauseState -Reasons @('outside_window') -Snapshot $null -Config $Config -Phase 'paused')
                $pendingCount = @((Read-SUState).queue | Where-Object { $null -ne $_ }).Count
                return [pscustomobject]@{
                    RunId = $runId; Outcome = 'paused'; Reason = 'outside_window'; Reasons = @('outside_window')
                    Processed = 0; Succeeded = 0; Failed = 0; Pending = $pendingCount
                }
            }
            Write-SULog -Event 'discovery_started' -Config $Config -Data @{ run_id = $runId }
            $plan = Get-SUUpgradePlan -Config $Config -RootPath $RootPath
            if (-not $plan.DiscoverySucceeded) {
                $next = [DateTime]::UtcNow.AddMinutes([double]$Config.schedule.retry.discoveryFailureDelayMinutes).ToString('o')
                [void](Update-SUState -Mutate {
                    param($s)
                    $s.phase = 'cooldown'
                    $s.nextDiscoveryAtUtc = $next
                    $s.lastPauseReasons = @([string]$plan.DiscoveryErrorCode)
                })
                Write-SULog -Event 'discovery_failed' -Level 'WARN' -Config $Config -Data @{
                    run_id = $runId; error_code = $plan.DiscoveryErrorCode; error = $plan.DiscoveryErrorText
                }
                return [pscustomobject]@{
                    RunId = $runId; Outcome = 'discovery_failed'; Reason = [string]$plan.DiscoveryErrorCode
                    Reasons = @([string]$plan.DiscoveryErrorCode); Processed = 0; Succeeded = 0; Failed = 0; Pending = 0
                }
            }

            Add-SUSkippedHistoryEntries -Skipped @($plan.Skipped) -RunId $runId -Trigger $Trigger -Config $Config
            foreach ($skipped in @($plan.Skipped)) {
                Write-SULog -Event 'candidate_skipped' -Config $Config -Data @{
                    run_id = $runId; package_id = $skipped.Id; reason_code = $skipped.ReasonCode
                }
            }
            $nowUtc = Get-SUNowUtcString
            $queueToRun = @($plan.Eligible | ForEach-Object { New-SUQueueItemFromPackage -Package $_ -NowUtc $nowUtc })
            $notDue = @()
            $skippedSnapshot = @($plan.Skipped | Select-Object -First 100 | ForEach-Object {
                [pscustomobject]@{ Id = $_.Id; Name = $_.Name; ReasonCode = $_.ReasonCode; AtUtc = $nowUtc }
            })
            [void](Update-SUState -Mutate {
                param($s)
                $s.lastFullRunDate = Get-SULocalDateText
                $s.lastDiscoveryAtUtc = $nowUtc
                $s.nextDiscoveryAtUtc = $null
                $s.lastSkipped = @($skippedSnapshot)
                $s.queue = @($queueToRun)
                $s.phase = if ($queueToRun.Count -gt 0) { 'maintaining' } else { 'idle' }
                $s.lastPauseReasons = @()
            })
            Write-SULog -Event 'discovery_complete' -Config $Config -Data @{
                run_id = $runId; candidates = @($plan.All).Count; eligible = $queueToRun.Count; skipped = @($plan.Skipped).Count
            }
            if ($queueToRun.Count -eq 0) {
                $ended = Get-SUNowUtcString
                $summary = [pscustomobject]@{
                    RunId = $runId; Trigger = $Trigger; StartedAtUtc = $runStarted; EndedAtUtc = $ended
                    Outcome = 'no_updates'; Processed = 0; Succeeded = 0; Failed = 0; Pending = 0; Reasons = @()
                }
                [void](Update-SUState -Mutate {
                    param($s)
                    $s.lastMaintenance = $summary
                    $s.lastCompletedAtUtc = $ended
                    $s.phase = 'idle'
                })
                Write-SULog -Event 'maintenance_complete' -Config $Config -Data @{ run_id = $runId; outcome = 'no_updates'; succeeded = 0; failed = 0 }
                return [pscustomobject]@{
                    RunId = $runId; Outcome = 'no_updates'; Reason = 'no_updates'; Reasons = @()
                    Processed = 0; Succeeded = 0; Failed = 0; Pending = 0
                }
            }
        }
        else {
            $queueToRun = @($decision.Queue)
            $notDue = @($decision.NotDue)
            [void](Update-SUState -Mutate { param($s) $s.phase = 'maintaining'; $s.lastPauseReasons = @() })
        }

        $hooks = @{
            OnPackageStart = {
                param($queueItem, $activeRunId)
                Set-SUMaintenanceActivePackageState -Item $queueItem -RunId $activeRunId
            }.GetNewClosure()
            OnPackageEnd = {
                param($queueItem, $packageResult)
                $remainingItem = $null
                if ($null -ne $packageResult -and [string]$packageResult.Status -ne 'success') {
                    $remainingItem = Update-SUQueueItemAfterFailure -Item (Copy-SUQueueItem -Item $queueItem) -Result $packageResult -Config $Config
                }
                Set-SUMaintenancePackageEndedState -ItemId ([string]$queueItem.Id) -RemainingItem $remainingItem
            }.GetNewClosure()
        }

        $queueResult = Invoke-SUQueue -Config $Config -Queue $queueToRun -RunId $runId -Trigger $Trigger -Manual:$manual -Hooks $hooks
        $ended = Get-SUNowUtcString
        $combinedQueue = @($queueResult.Queue | Where-Object { $null -ne $_ }) + @($notDue | Where-Object { $null -ne $_ })
        $outcome = [string]$queueResult.Outcome
        $summary = [pscustomobject]@{
            RunId = $runId; Trigger = $Trigger; StartedAtUtc = $runStarted; EndedAtUtc = $ended
            Outcome = $outcome; Processed = [int]$queueResult.Processed; Succeeded = [int]$queueResult.Succeeded
            Failed = [int]$queueResult.Failed; Pending = $combinedQueue.Count; Reasons = @($queueResult.Reasons)
        }
        $resultOrphanPid = $queueResult.PSObject.Properties['OrphanProcessId']
        $resultOrphanPackage = $queueResult.PSObject.Properties['OrphanPackageId']
        [void](Update-SUState -Mutate {
            param($s)
            $s.queue = @($combinedQueue)
            $s.activePackage = $null
            $s.lastMaintenance = $summary
            if ($outcome -eq 'blocked') {
                $s.phase = 'blocked'
                $s.lastPauseReasons = @($queueResult.Reasons)
            }
            elseif ($outcome -eq 'interrupted') {
                $s.phase = if ([string]$queueResult.Reason -eq 'outside_window') { 'paused' } else { 'interrupted' }
                $s.lastPauseReasons = @($queueResult.Reasons)
            }
            else {
                $s.phase = 'idle'
                $s.lastPauseReasons = @()
            }
            if ($null -ne $resultOrphanPid -and $null -ne $resultOrphanPid.Value) {
                $s.orphanProcess = [pscustomobject]@{
                    processId = $resultOrphanPid.Value; packageId = $resultOrphanPackage.Value
                    detectedAtUtc = $ended
                }
            }
            if ($outcome -in @('completed', 'partial_success')) {
                $s.lastCompletedAtUtc = $ended
            }
        })
        Write-SULog -Event 'maintenance_complete' -Config $Config -Data @{
            run_id = $runId; outcome = $outcome; processed = $queueResult.Processed
            succeeded = $queueResult.Succeeded; failed = $queueResult.Failed; pending = $combinedQueue.Count
        }
        return [pscustomobject]@{
            RunId = $runId; Outcome = $outcome; Reason = $queueResult.Reason; Reasons = @($queueResult.Reasons)
            Processed = [int]$queueResult.Processed; Succeeded = [int]$queueResult.Succeeded
            Failed = [int]$queueResult.Failed; Pending = $combinedQueue.Count
        }
    }
    finally {
        Exit-SUResourceLock -Lock $lock
    }
}
