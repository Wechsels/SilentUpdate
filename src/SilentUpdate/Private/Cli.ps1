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

function Get-SUModuleVersion {
    return $ExecutionContext.SessionState.Module.Version.ToString()
}

function Get-SUCliValue {
    param(
        [object]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [object]$Default = $null
    )
    if ($null -eq $Object) { return $Default }
    foreach ($property in $Object.PSObject.Properties) {
        if ($property.Name -ieq $Name) { return $property.Value }
    }
    return $Default
}

function Write-SUJsonOutput {
    param(
        [AllowNull()][object]$Object,
        [int]$Depth = 16
    )
    if ($Object -is [System.Array] -and $Object.Count -eq 0) {
        [Console]::Out.WriteLine('[]')
        return
    }
    $json = ConvertTo-Json -InputObject $Object -Depth $Depth
    [Console]::Out.WriteLine($json)
}

function Test-SUJsonFlagToken {
    param([string]$Value)
    return ($Value -ieq '--json' -or $Value -ieq '-json')
}

function Get-SUJsonOnlyOptions {
    param([string[]]$Arguments)
    $json = $false
    foreach ($argument in @($Arguments)) {
        $token = [string]$argument
        if (Test-SUJsonFlagToken -Value $token) {
            $json = $true
            continue
        }
        return [pscustomobject]@{ Ok = $false; Error = $token; Json = $json }
    }
    return [pscustomobject]@{ Ok = $true; Error = $null; Json = $json }
}

function ConvertTo-SUOptionCount {
    param([string]$Raw)
    $parsed = 0
    if (-not [int]::TryParse($Raw, [ref]$parsed) -or $parsed -lt 1) {
        return [pscustomobject]@{ Ok = $false; Value = 0 }
    }
    return [pscustomobject]@{ Ok = $true; Value = $parsed }
}

function Read-SUPauseOptions {
    param([string[]]$Arguments)
    $minutes = $null
    $tokens = @($Arguments)
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        $token = [string]$tokens[$i]
        $raw = $null
        if ($token -ieq '--minutes' -or $token -ieq '-m') {
            if (($i + 1) -ge $tokens.Count) {
                return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.missing_option_value'; ErrorArguments = @($token); Minutes = $null }
            }
            $raw = [string]$tokens[$i + 1]
            $i++
        }
        elseif ($token -match '^(?i)(--minutes|-m)=(.*)$') {
            $raw = [string]$Matches[2]
        }
        else {
            return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.unknown_option'; ErrorArguments = @($token); Minutes = $null }
        }
        $parsed = 0
        if (-not [int]::TryParse($raw, [ref]$parsed) -or $parsed -lt 1 -or $parsed -gt 10080) {
            return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.invalid_pause_minutes'; ErrorArguments = @($raw); Minutes = $null }
        }
        $minutes = $parsed
    }
    return [pscustomobject]@{ Ok = $true; ErrorKey = $null; ErrorArguments = @(); Minutes = $minutes }
}

function Read-SUHistoryOptions {
    param([string[]]$Arguments)
    $count = 20
    $status = $null
    $json = $false
    $tokens = @($Arguments)
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        $token = [string]$tokens[$i]
        if (Test-SUJsonFlagToken -Value $token) {
            $json = $true
            continue
        }
        if ($token -ieq '--status' -or $token -ieq '-s') {
            if (($i + 1) -ge $tokens.Count) {
                return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.missing_option_value'; ErrorArguments = @($token); Count = $count; Status = $status; Json = $json }
            }
            $rawStatus = [string]$tokens[$i + 1]
            $i++
        }
        elseif ($token -match '^(?i)(--status|-s)=(.*)$') {
            $rawStatus = [string]$Matches[2]
        }
        elseif ($token -ieq '-n' -or $token -ieq '--count' -or $token -ieq '--lines') {
            if (($i + 1) -ge $tokens.Count) {
                return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.missing_option_value'; ErrorArguments = @($token); Count = $count; Status = $status; Json = $json }
            }
            $rawCount = [string]$tokens[$i + 1]
            $i++
            $parsedCount = ConvertTo-SUOptionCount -Raw $rawCount
            if (-not $parsedCount.Ok) {
                return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.invalid_count'; ErrorArguments = @($rawCount); Count = $count; Status = $status; Json = $json }
            }
            $count = $parsedCount.Value
            continue
        }
        elseif ($token -match '^(?i)(-n|--count|--lines)=(.*)$') {
            $rawCount = [string]$Matches[2]
            $parsedCount = ConvertTo-SUOptionCount -Raw $rawCount
            if (-not $parsedCount.Ok) {
                return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.invalid_count'; ErrorArguments = @($rawCount); Count = $count; Status = $status; Json = $json }
            }
            $count = $parsedCount.Value
            continue
        }
        else {
            return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.unknown_option'; ErrorArguments = @($token); Count = $count; Status = $status; Json = $json }
        }

        $normalizedStatus = $rawStatus.ToLowerInvariant()
        if (@('success', 'failed', 'skipped') -notcontains $normalizedStatus) {
            return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.invalid_status'; ErrorArguments = @($rawStatus); Count = $count; Status = $status; Json = $json }
        }
        $status = $normalizedStatus
    }
    return [pscustomobject]@{ Ok = $true; ErrorKey = $null; ErrorArguments = @(); Count = $count; Status = $status; Json = $json }
}

function Read-SUCountOptions {
    param(
        [string[]]$Arguments,
        [int]$Default = 80,
        [switch]$AllowJson
    )
    $count = $Default
    $json = $false
    $tokens = @($Arguments)
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        $token = [string]$tokens[$i]
        if ($AllowJson -and (Test-SUJsonFlagToken -Value $token)) {
            $json = $true
            continue
        }
        if ($token -ieq '-n' -or $token -ieq '--count' -or $token -ieq '--lines') {
            if (($i + 1) -ge $tokens.Count) {
                return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.missing_option_value'; ErrorArguments = @($token); Count = $count; Json = $json }
            }
            $rawCount = [string]$tokens[$i + 1]
            $i++
            $parsedCount = ConvertTo-SUOptionCount -Raw $rawCount
            if (-not $parsedCount.Ok) {
                return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.invalid_count'; ErrorArguments = @($rawCount); Count = $count; Json = $json }
            }
            $count = $parsedCount.Value
        }
        elseif ($token -match '^(?i)(-n|--count|--lines)=(.*)$') {
            $rawCount = [string]$Matches[2]
            $parsedCount = ConvertTo-SUOptionCount -Raw $rawCount
            if (-not $parsedCount.Ok) {
                return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.invalid_count'; ErrorArguments = @($rawCount); Count = $count; Json = $json }
            }
            $count = $parsedCount.Value
        }
        else {
            return [pscustomobject]@{ Ok = $false; ErrorKey = 'cli.unknown_option'; ErrorArguments = @($token); Count = $count; Json = $json }
        }
    }
    return [pscustomobject]@{ Ok = $true; ErrorKey = $null; ErrorArguments = @(); Count = $count; Json = $json }
}

function Write-SUUsageError {
    param(
        [Parameter(Mandatory = $true)][string]$Key,
        [object[]]$ErrorArguments = @()
    )
    Write-Host (Get-SUText $Key -Arguments @($ErrorArguments))
    Write-Host (Get-SUText 'cli.help_hint')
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

function Get-SUStatusSnapshot {
    $state = Read-SUState
    $control = Read-SUControl
    $config = $null
    $configError = $null
    try { $config = Read-SUConfig } catch { $configError = $_.Exception.Message }
    $metadata = Get-SUInstalledMetadata
    $taskName = [string](Get-SUCliValue -Object $metadata -Name 'taskName' -Default 'SilentUpdate-Monitor')
    $task = Get-SUTaskStatus -TaskName $taskName
    $idle = Get-SUIdleSeconds
    $power = Get-SUPowerStatus

    $monitor = Get-SUCliValue -Object $state -Name 'monitor' -Default $null
    $monitorPid = Get-SUCliValue -Object $monitor -Name 'processId' -Default $null
    $monitorAlive = $false
    if ($null -ne $monitorPid) {
        $monitorAlive = ($null -ne (Get-Process -Id ([int]$monitorPid) -ErrorAction SilentlyContinue))
    }
    $monitorRunning = (([bool](Get-SUCliValue -Object $monitor -Name 'running' -Default $false)) -and $monitorAlive) -or
        (([bool](Get-SUCliValue -Object $task -Name 'Exists' -Default $false)) -and ([string](Get-SUCliValue -Object $task -Name 'State' -Default '') -eq 'Running'))

    return [pscustomobject]@{
        generatedAtUtc = Get-SUNowUtcString
        version        = Get-SUModuleVersion
        state          = $state
        control        = $control
        config         = $config
        configError    = $configError
        metadata       = $metadata
        task           = $task
        idleSeconds    = $idle
        power          = $power
        monitorPid     = $monitorPid
        monitorAlive   = $monitorAlive
        monitorRunning = $monitorRunning
    }
}

function Show-SUStatus {
    param([switch]$Json)
    $snapshot = Get-SUStatusSnapshot
    if ($Json) {
        Write-SUJsonOutput -Object $snapshot -Depth 20
        return 0
    }

    $state = $snapshot.state
    $control = $snapshot.control
    $config = $snapshot.config
    $configError = $snapshot.configError
    $task = $snapshot.task
    $idle = $snapshot.idleSeconds
    $power = $snapshot.power
    $monitorPid = $snapshot.monitorPid
    $monitorRunning = $snapshot.monitorRunning

    Write-Host (Get-SUText 'status.title')
    Write-Host (Get-SUText 'status.separator')
    Write-Host ((Get-SUText 'status.auto_mode') -f $(if ($control.manualPaused) { Get-SUText 'status.paused' } else { Get-SUText 'status.enabled' }))
    if ($control.manualPaused -and -not [string]::IsNullOrWhiteSpace([string]$control.pauseUntilUtc)) {
        Write-Host ((Get-SUText 'status.pause_until') -f (Format-SUDateText -Value $control.pauseUntilUtc))
    }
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
    $failedCount = @($queue | Where-Object { ([string](Get-SUCliValue -Object $_ -Name 'Status' -Default '')) -eq 'failed' }).Count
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

function Get-SUFilteredHistory {
    param(
        [int]$Count = 20,
        [string]$Status = $null
    )
    $history = Read-SUHistory
    $filtered = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in @($history.entries)) {
        if ($null -eq $entry) { continue }
        if (-not [string]::IsNullOrWhiteSpace($Status)) {
            $entryStatus = [string](Get-SUCliValue -Object $entry -Name 'Status' -Default '')
            if (-not $entryStatus.Equals($Status, [StringComparison]::OrdinalIgnoreCase)) { continue }
        }
        $filtered.Add($entry)
    }
    $all = @($filtered.ToArray())
    if ($all.Count -le $Count) { return $all }
    return @($all[($all.Count - $Count)..($all.Count - 1)])
}

function Show-SUHistory {
    param(
        [int]$Count = 20,
        [string]$Status = $null,
        [switch]$Json
    )
    $entries = @(Get-SUFilteredHistory -Count $Count -Status $Status)
    if ($Json) {
        Write-SUJsonOutput -Object $entries -Depth 12
        return 0
    }
    if ($entries.Count -eq 0) {
        if ([string]::IsNullOrWhiteSpace($Status)) {
            Write-Host (Get-SUText 'history.empty')
        }
        else {
            Write-Host (Get-SUText 'history.empty_filtered')
        }
        return 0
    }
    Write-Host ((Get-SUText 'history.title') -f $entries.Count)
    foreach ($entry in $entries) {
        $entryStatus = [string](Get-SUCliValue -Object $entry -Name 'Status' -Default '')
        $statusKey = "history.status.$entryStatus"
        $statusText = Get-SUText $statusKey
        if ($statusText -eq $statusKey) { $statusText = $entryStatus }
        $fromVersion = [string](Get-SUCliValue -Object $entry -Name 'FromVersion' -Default '')
        if ($entryStatus -eq 'success') {
            $versionText = "$fromVersion -> $([string](Get-SUCliValue -Object $entry -Name 'AfterVersion' -Default ''))"
        }
        else {
            $versionText = "$fromVersion -> $([string](Get-SUCliValue -Object $entry -Name 'ToVersion' -Default ''))"
        }
        $detail = ''
        if ($entryStatus -eq 'failed') {
            $detail = Get-SUText 'history.failure_detail' @(
                (Get-SUCliValue -Object $entry -Name 'ExitCodeHex' -Default ''),
                (Get-SUCliValue -Object $entry -Name 'ReasonCode' -Default ''),
                (Get-SUCliValue -Object $entry -Name 'Reason' -Default ''))
        }
        elseif ($entryStatus -eq 'skipped') {
            $detail = Get-SUText 'history.skip_detail' @((Get-SUCliValue -Object $entry -Name 'Reason' -Default ''))
        }
        Write-Host ((Get-SUText 'history.line') -f (Format-SUDateText -Value (Get-SUCliValue -Object $entry -Name 'TimestampUtc' -Default $null)),
            $statusText, [string](Get-SUCliValue -Object $entry -Name 'Name' -Default ''),
            [string](Get-SUCliValue -Object $entry -Name 'PackageId' -Default ''),
            $versionText, $detail)
    }
    return 0
}

function Show-SUQueue {
    param([switch]$Json)
    $state = Read-SUState
    $queue = @($state.queue | Where-Object { $null -ne $_ })
    if ($Json) {
        Write-SUJsonOutput -Object $queue -Depth 12
        return 0
    }
    $failedCount = @($queue | Where-Object { ([string](Get-SUCliValue -Object $_ -Name 'Status' -Default '')) -eq 'failed' }).Count
    if ($queue.Count -eq 0) {
        Write-Host (Get-SUText 'queue.empty')
    }
    else {
        Write-Host ((Get-SUText 'queue.title') -f $queue.Count, $failedCount)
        for ($i = 0; $i -lt $queue.Count; $i++) {
            $item = $queue[$i]
            $name = [string](Get-SUCliValue -Object $item -Name 'Name' -Default '')
            $id = [string](Get-SUCliValue -Object $item -Name 'Id' -Default '')
            $fromVersion = [string](Get-SUCliValue -Object $item -Name 'FromVersion' -Default '')
            $toVersion = [string](Get-SUCliValue -Object $item -Name 'ToVersion' -Default '')
            $status = [string](Get-SUCliValue -Object $item -Name 'Status' -Default 'pending')
            $statusKey = "queue.status.$status"
            $statusText = Get-SUText $statusKey
            if ($statusText -eq $statusKey) { $statusText = $status }
            $attempts = Get-SUCliValue -Object $item -Name 'TotalAttempts' -Default 0
            if ($null -eq $attempts) { $attempts = 0 }
            $line = (Get-SUText 'queue.line') -f ($i + 1), $name, $id, $fromVersion, $toVersion, $statusText, $attempts
            $nextEligible = Get-SUCliValue -Object $item -Name 'NextEligibleAtUtc' -Default $null
            if (-not [string]::IsNullOrWhiteSpace([string]$nextEligible)) {
                $line += (Get-SUText 'queue.next_eligible') -f (Format-SUDateText -Value $nextEligible)
            }
            if ($status -eq 'failed') {
                $errorText = [string](Get-SUCliValue -Object $item -Name 'LastErrorText' -Default '')
                if ([string]::IsNullOrWhiteSpace($errorText)) {
                    $errorText = [string](Get-SUCliValue -Object $item -Name 'LastErrorCode' -Default '')
                }
                if (-not [string]::IsNullOrWhiteSpace($errorText)) {
                    $line += (Get-SUText 'queue.last_error') -f $errorText
                }
            }
            Write-Host $line
        }
    }
    if ($null -ne $state.activePackage) {
        Write-Host ((Get-SUText 'status.active_package') -f $state.activePackage.Name, $state.activePackage.Id, (Format-SUDateText -Value $state.activePackage.StartedAtUtc))
    }
    if ($null -ne $state.orphanProcess -and $null -ne $state.orphanProcess.processId) {
        Write-Host ((Get-SUText 'status.orphan') -f $state.orphanProcess.packageId, $state.orphanProcess.processId)
    }
    return 0
}

function Show-SULogs {
    param(
        [int]$Count = 80,
        [switch]$Json
    )
    $lines = @(Get-SULogTail -Lines $Count)
    if ($Json) {
        Write-SUJsonOutput -Object $lines -Depth 6
        return 0
    }
    if ($lines.Count -eq 0) {
        Write-Host (Get-SUText 'logs.empty')
        return 0
    }
    Write-Host ((Get-SUText 'logs.title') -f $lines.Count, (Get-SUPath 'logfile'))
    foreach ($line in $lines) { Write-Host $line }
    return 0
}

function Show-SUCheck {
    param([switch]$Json)
    $config = $null
    try {
        $config = Read-SUConfig
    }
    catch {
        if ($Json) {
            $plan = [pscustomobject]@{
                DiscoverySucceeded = $false
                DiscoveryErrorCode = 'config_invalid'
                DiscoveryErrorText = $_.Exception.Message
                All                = @()
                Eligible           = @()
                Skipped            = @()
            }
            Write-SUJsonOutput -Object $plan -Depth 16
            return 1
        }
        throw
    }
    if (-not $Json) {
        Write-Host (Get-SUText 'check.running')
    }
    try {
        $plan = Get-SUUpgradePlan -Config $config
    }
    catch {
        if ($Json) {
            $plan = [pscustomobject]@{
                DiscoverySucceeded = $false
                DiscoveryErrorCode = 'internal_exception'
                DiscoveryErrorText = $_.Exception.Message
                All                = @()
                Eligible           = @()
                Skipped            = @()
            }
            Write-SUJsonOutput -Object $plan -Depth 16
            return 1
        }
        throw
    }
    if ($Json) {
        Write-SUJsonOutput -Object $plan -Depth 16
        if (-not [bool]$plan.DiscoverySucceeded) { return 1 }
        return 0
    }
    if (-not $plan.DiscoverySucceeded) {
        Write-Host ((Get-SUText 'check.discovery_failed') -f $plan.DiscoveryErrorCode, $plan.DiscoveryErrorText)
        return 1
    }
    Write-Host ((Get-SUText 'check.summary') -f @($plan.All).Count, @($plan.Eligible).Count, @($plan.Skipped).Count)
    if ($plan.DiscoveryErrorText) { Write-Host (Get-SUText 'check.partial' @($plan.DiscoveryErrorText)) }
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
    param([switch]$Json)
    if ($Json) {
        try {
            $config = Read-SUConfig
        }
        catch {
            Write-SUJsonOutput -Object ([pscustomobject]@{ error = $_.Exception.Message }) -Depth 4
            return 1
        }
        Write-SUJsonOutput -Object $config -Depth 16
        return 0
    }
    $path = Get-SUPath 'config'
    $config = Read-SUConfig
    Write-Host ((Get-SUText 'config.title') -f $path)
    Write-Host ($config | ConvertTo-Json -Depth 12)
    return 0
}

function Invoke-SUCommand {
    param(
        [Parameter(Position = 0)][string]$Name = 'help',
        [string[]]$Arguments = @()
    )

    if ([string]::IsNullOrWhiteSpace($Name)) { $Name = 'help' }
    $command = $Name.ToLowerInvariant()
    $argumentList = @(@($Arguments) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    switch ($command) {
        'help' { Show-SUHelp; return 0 }
        '--help' { Show-SUHelp; return 0 }
        '-help' { Show-SUHelp; return 0 }
        '-h' { Show-SUHelp; return 0 }
        '/?' { Show-SUHelp; return 0 }
        'version' { Write-Host (Get-SUText 'version.text' @((Get-SUModuleVersion))); return 0 }
        '--version' { Write-Host (Get-SUText 'version.text' @((Get-SUModuleVersion))); return 0 }
        'status' {
            $options = Get-SUJsonOnlyOptions -Arguments $argumentList
            if (-not $options.Ok) {
                Write-SUUsageError -Key 'cli.unknown_option' -ErrorArguments @($options.Error)
                return 2
            }
            return (Show-SUStatus -Json:$options.Json)
        }
        'queue' {
            $options = Get-SUJsonOnlyOptions -Arguments $argumentList
            if (-not $options.Ok) {
                Write-SUUsageError -Key 'cli.unknown_option' -ErrorArguments @($options.Error)
                return 2
            }
            return (Show-SUQueue -Json:$options.Json)
        }
        'history' {
            $options = Read-SUHistoryOptions -Arguments $argumentList
            if (-not $options.Ok) {
                Write-SUUsageError -Key $options.ErrorKey -ErrorArguments @($options.ErrorArguments)
                return 2
            }
            return (Show-SUHistory -Count $options.Count -Status $options.Status -Json:$options.Json)
        }
        'logs' {
            $options = Read-SUCountOptions -Arguments $argumentList -Default 80 -AllowJson
            if (-not $options.Ok) {
                Write-SUUsageError -Key $options.ErrorKey -ErrorArguments @($options.ErrorArguments)
                return 2
            }
            return (Show-SULogs -Count $options.Count -Json:$options.Json)
        }
        'check' {
            $options = Get-SUJsonOnlyOptions -Arguments $argumentList
            if (-not $options.Ok) {
                Write-SUUsageError -Key 'cli.unknown_option' -ErrorArguments @($options.Error)
                return 2
            }
            return (Show-SUCheck -Json:$options.Json)
        }
        'update' {
            if ($argumentList.Count -gt 0) {
                Write-SUUsageError -Key 'cli.unknown_option' -ErrorArguments @($argumentList[0])
                return 2
            }
            return (Invoke-SUUpdateCommand -Manual)
        }
        'pause' {
            $options = Read-SUPauseOptions -Arguments $argumentList
            if (-not $options.Ok) {
                Write-SUUsageError -Key $options.ErrorKey -ErrorArguments @($options.ErrorArguments)
                return 2
            }
            $minutes = $options.Minutes
            $mutate = {
                param($c)
                $now = [DateTime]::UtcNow
                $c.manualPaused = $true
                $c.pausedAtUtc = $now.ToString('o')
                $c.pauseReason = 'manual'
                if ($null -ne $minutes) {
                    $c.pauseUntilUtc = $now.AddMinutes([double]$minutes).ToString('o')
                }
                else {
                    $c.pauseUntilUtc = $null
                }
            }
            $control = Update-SUControl -Mutate ($mutate.GetNewClosure())
            $logData = @{ user = $env:USERNAME }
            if ($null -ne $minutes) {
                $logData['minutes'] = [int]$minutes
                $logData['pause_until_utc'] = $control.pauseUntilUtc
            }
            Write-SULog -Event 'pause_requested' -Data $logData
            if ($null -ne $minutes) {
                Write-Host ((Get-SUText 'pause.done_timed') -f (Format-SUDateText -Value $control.pauseUntilUtc))
            }
            else {
                Write-Host (Get-SUText 'pause.done')
            }
            return 0
        }
        'resume' {
            if ($argumentList.Count -gt 0) {
                Write-SUUsageError -Key 'cli.unknown_option' -ErrorArguments @($argumentList[0])
                return 2
            }
            $control = Update-SUControl -Mutate {
                param($c)
                $c.manualPaused = $false
                $c.pausedAtUtc = $null
                $c.pauseReason = $null
                $c.pauseUntilUtc = $null
            }
            Write-SULog -Event 'resume_requested' -Data @{ user = $env:USERNAME; stop_requested = [bool]$control.stopRequested }
            Write-Host (Get-SUText 'resume.done')
            return 0
        }
        'config' {
            $options = Get-SUJsonOnlyOptions -Arguments $argumentList
            if (-not $options.Ok) {
                Write-SUUsageError -Key 'cli.unknown_option' -ErrorArguments @($options.Error)
                return 2
            }
            return (Show-SUConfig -Json:$options.Json)
        }
        'uninstall' {
            if ($argumentList.Count -gt 0) {
                Write-SUUsageError -Key 'cli.unknown_option' -ErrorArguments @($argumentList[0])
                return 2
            }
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
