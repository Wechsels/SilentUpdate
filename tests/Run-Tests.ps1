[CmdletBinding()]
param(
    [switch]$KeepTemporary,
    [switch]$SkipLiveEnvironment
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force
Initialize-SUEnvironment -RootPath $projectRoot

$script:TestsPassed = 0
$script:TestsFailed = 0
$script:Failures = New-Object 'System.Collections.Generic.List[string]'
$tempBase = Join-Path ([IO.Path]::GetTempPath()) "SilentUpdateTests-$PID"
if (Test-Path -LiteralPath $tempBase) {
    Remove-Item -LiteralPath $tempBase -Recurse -Force
}
[void](New-Item -ItemType Directory -Path $tempBase -Force)

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function New-TestRoot {
    param([Parameter(Mandatory = $true)][string]$Name)
    $root = Join-Path $tempBase $Name
    if (Test-Path -LiteralPath $root) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
    [void](New-Item -ItemType Directory -Path $root -Force)
    Copy-Item -LiteralPath (Join-Path $projectRoot 'resources') -Destination (Join-Path $root 'resources') -Recurse -Force
    Initialize-SUEnvironment -RootPath $root
    Initialize-SUDirectories
    Write-SUDefaultConfigIfMissing
    Initialize-SUStateFileIfMissing
    Initialize-SUControlIfMissing
    Initialize-SUHistoryFileIfMissing
    return $root
}

function Invoke-Test {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Body
    )
    try {
        & $Body
        $script:TestsPassed++
        Write-Host ("[PASS] " + $Name)
    }
    catch {
        $script:TestsFailed++
        $line = "[FAIL] $Name :: $($_.Exception.Message)"
        $script:Failures.Add($line)
        Write-Host $line
    }
}

function New-BaselineSnapshot {
    return [pscustomobject]@{
        CapturedAtUtc      = Get-SUNowUtcString
        IdleSeconds        = 3600
        AcPowerOk          = $true
        CpuAveragePercent  = 5
        CpuSamples         = @(5, 5, 5)
        MemoryAvailableMB  = 8192
        DiskAveragePercent = 2
        DiskSamples        = @(2, 2, 2)
        NetworkOk          = $true
        ComputeProcesses   = @()
        TransferProcesses  = @()
        ConflictProcesses  = @()
        Errors             = @()
    }
}

function New-FakeControl {
    return [pscustomobject]@{
        manualPaused = $false
        stopRequested = $false
        updatedAtUtc = $null
    }
}

Invoke-Test 'Idle detection API and threshold decision' {
    $root = New-TestRoot 'idle'
    $config = Read-SUConfig
    $idle = Get-SUIdleSeconds
    Assert-True ($null -ne $idle -and [double]$idle -ge 0) 'Get-SUIdleSeconds did not return a non-negative value.'
    $snapshot = New-BaselineSnapshot
    $snapshot.IdleSeconds = 1799
    $decision = Get-SUSafetyDecision -Snapshot $snapshot -Config $config -RequireIdle
    Assert-True (-not $decision.Ok -and $decision.Reasons -contains 'user_active') '1799 seconds should not satisfy a 30 minute threshold.'
    $snapshot.IdleSeconds = 1800
    $decision = Get-SUSafetyDecision -Snapshot $snapshot -Config $config -RequireIdle
    Assert-True ($decision.Ok) '1800 seconds should satisfy a 30 minute threshold.'
}

Invoke-Test 'Safety decisions cover CPU, memory, disk, battery, VASP, transfer, network and conflicts' {
    $root = New-TestRoot 'safety-decisions'
    $config = Read-SUConfig
    $cases = @(
        @{ Field = 'CpuAveragePercent'; Value = 85; Reason = 'cpu_high' },
        @{ Field = 'MemoryAvailableMB'; Value = 512; Reason = 'low_memory' },
        @{ Field = 'DiskAveragePercent'; Value = 95; Reason = 'disk_high' },
        @{ Field = 'AcPowerOk'; Value = $false; Reason = 'on_battery' },
        @{ Field = 'ComputeProcesses'; Value = @('vasp_std'); Reason = 'compute_process' },
        @{ Field = 'TransferProcesses'; Value = @('robocopy'); Reason = 'file_transfer' },
        @{ Field = 'ConflictProcesses'; Value = @('service:msiserver'); Reason = 'installer_conflict' },
        @{ Field = 'NetworkOk'; Value = $false; Reason = 'network_unavailable' }
    )
    foreach ($case in $cases) {
        $snapshot = New-BaselineSnapshot
        $snapshot.($case.Field) = $case.Value
        $decision = Get-SUSafetyDecision -Snapshot $snapshot -Config $config -RequireIdle
        Assert-True (-not $decision.Ok) "Case $($case.Reason) should block."
        Assert-True ($decision.Reasons -contains $case.Reason) "Case $($case.Reason) returned $($decision.Reasons -join ',')."
    }
    $snapshot = New-BaselineSnapshot
    $snapshot.IdleSeconds = 12
    $decision = Get-SUSafetyDecision -Snapshot $snapshot -Config $config -RequireIdle
    Assert-True ($decision.Reasons -contains 'user_active') 'Recent input should block automatic maintenance.'
    $decision = Get-SUSafetyDecision -Snapshot $snapshot -Config $config
    Assert-True ($decision.Ok) 'Manual mode should ignore only the idle requirement when all other checks pass.'
}

Invoke-Test 'Live VASP process-name detection' {
    $root = New-TestRoot 'vasp-live'
    $tools = Join-Path $tempBase 'vasp-test-tools'
    [void](New-Item -ItemType Directory -Path $tools -Force)
    $dummy = Join-Path $tools 'vasp_std.exe'
    Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\ping.exe') -Destination $dummy -Force
    $process = Start-Process -FilePath $dummy -ArgumentList '-n 20 127.0.0.1' -WindowStyle Hidden -PassThru
    try {
        Start-Sleep -Milliseconds 400
        $matches = @(Find-SUProcessMatches -Names @('vasp', 'vasp_std', 'vasp_gam'))
        Assert-True ($matches -contains 'vasp_std') 'Harmless process named vasp_std.exe was not detected.'
    }
    finally {
        if ($null -ne $process -and -not $process.HasExited) {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        }
    }
}

if (-not $SkipLiveEnvironment) {
Invoke-Test 'Live AC power and winget network probes' {
    $root = New-TestRoot 'live-probes'
    $config = Read-SUConfig
    $power = Get-SUPowerStatus
    Assert-True ([bool]$power.Ok) 'BatteryStatus probe failed.'
    Assert-True ($null -ne $power.OnAcPower) 'AC state was null.'
    Assert-True (Test-SUNetwork -Config $config) 'winget CDN network probe failed.'
    $offline = Read-SUConfig
    $offline.safety.network.probeUrls = @('http://127.0.0.1:9/unreachable')
    $offline.safety.network.timeoutSeconds = 1
    Assert-True (-not (Test-SUNetwork -Config $offline)) 'Unreachable probe should return false.'
}

Invoke-Test 'Live winget discovery' {
    $root = New-TestRoot 'winget-live'
    $config = Read-SUConfig
    $result = Get-SUWingetUpgrades -Config $config -RootPath $root
    Assert-True ([bool]$result.Ok) "winget discovery failed: $($result.ErrorCode) $($result.ErrorText)"
    Assert-True ($null -ne $result.Packages) 'winget discovery returned no package collection.'
}
}
else {
    Write-Host '[SKIP] Live AC power and winget network probes (environment-dependent check skipped in CI)'
    Write-Host '[SKIP] Live winget discovery (environment-dependent check skipped in CI)'
}

Invoke-Test 'Config merge, control flags and atomic state persistence' {
    $root = New-TestRoot 'state-config'
    $partial = [pscustomobject]@{ schemaVersion = 1; monitor = [pscustomobject]@{ idleThresholdMinutes = 1 } }
    Write-SUJsonAtomic -Path (Get-SUPath 'config') -Object $partial
    $config = Read-SUConfig
    Assert-True ([double]$config.monitor.idleThresholdMinutes -eq 1) 'Custom config value was lost.'
    Assert-True ([int]$config.monitor.intervalSeconds -eq 60) 'Default config value was not merged.'
    $null = Update-SUControl -Mutate { param($c) $c.manualPaused = $true; $c.pauseReason = 'test' }
    Assert-True ((Read-SUControl).manualPaused) 'Control pause flag did not persist.'
    $null = Update-SUState -Mutate { param($s) $s.phase = 'test-phase'; $s.queue = @([pscustomobject]@{ Id = 'A'; Status = 'pending' }) }
    $state = Read-SUState
    Assert-True ($state.phase -eq 'test-phase' -and @($state.queue).Count -eq 1) 'State did not persist atomically.'
}

Invoke-Test 'winget output parser and installed-scope classifier' {
    $wechatName = [string][char]0x5FAE + [char]0x4FE1
    $text = @"
Name                                            Id                             Version         Available
--------------------------------------------------------------------------------------------------------------
Microsoft Visual C++ 2022 Redistributable (x64) Microsoft.VCRedist.2015+.arm64 14.38.33135.0   14.52.37029.0
$wechatName                                            Tencent.WeChat.Universal       4.2.1.56        4.2.1.57
Example App                                      Vendor.Example.App             1.0.0           2.0.0
3 upgrades available.
"@
    $parsed = @(ConvertFrom-SUWingetUpgradeOutput -Text $text)
    Assert-True ($parsed.Count -eq 3) "Expected 3 parsed packages, got $($parsed.Count)."
    Assert-True ($parsed[0].Id -eq 'Microsoft.VCRedist.2015+.arm64') 'Long package name parsed incorrectly.'
    Assert-True ($parsed[1].Name -eq $wechatName) 'CJK package name parsed incorrectly.'
    $arp = @(
        [pscustomobject]@{ DisplayName = 'Example App'; DisplayVersion = '1.0.0'; Scope = 'User'; RegistryKey = 'u1' },
        [pscustomobject]@{ DisplayName = 'Machine App'; DisplayVersion = '3.0.0'; Scope = 'Machine'; RegistryKey = 'm1' },
        [pscustomobject]@{ DisplayName = 'Both App'; DisplayVersion = '1.0.0'; Scope = 'User'; RegistryKey = 'u2' },
        [pscustomobject]@{ DisplayName = 'Both App'; DisplayVersion = '1.0.0'; Scope = 'Machine'; RegistryKey = 'm2' }
    )
    Assert-True ((Resolve-SUPackageScope -Package $parsed[2] -ArpEntries $arp) -eq 'User') 'User scope was not resolved.'
    $machinePkg = [pscustomobject]@{ Name = 'Machine App'; Version = '3.0.0' }
    Assert-True ((Resolve-SUPackageScope -Package $machinePkg -ArpEntries $arp) -eq 'Machine') 'Machine scope was not resolved.'
    $bothPkg = [pscustomobject]@{ Name = 'Both App'; Version = '1.0.0' }
    Assert-True ((Resolve-SUPackageScope -Package $bothPkg -ArpEntries $arp) -eq 'Unknown') 'Ambiguous scope should be Unknown.'
}

Invoke-Test 'Log rotation and history trimming' {
    $root = New-TestRoot 'rotation-history'
    $config = Get-SUDefaultConfig
    $config.logging.maxFileBytes = 1024
    $config.logging.maxFiles = 2
    $config.history.maxEntries = 3
    Write-SUJsonAtomic -Path (Get-SUPath 'config') -Object $config
    for ($i = 1; $i -le 40; $i++) {
        Write-SULog -Event 'rotation_test' -Message ("padding-" + ('x' * 100) + "-$i") -Config $config
    }
    $logFile = Get-SUPath 'logfile'
    Assert-True (Test-Path -LiteralPath $logFile) 'Active log was not created.'
    Assert-True (Test-Path -LiteralPath ($logFile + '.1')) 'Rotated log .1 was not created.'
    Assert-True (-not (Test-Path -LiteralPath ($logFile + '.3'))) 'Log retention exceeded maxFiles.'
    $tailCount = @(Get-SULogTail -Lines 5).Count
    Assert-True ($tailCount -eq 5) "Get-SULogTail should return 5 recent lines, got $tailCount."
    for ($i = 1; $i -le 5; $i++) {
        Add-SUHistoryEntry -Config $config -Entry ([pscustomobject]@{ TimestampUtc = Get-SUNowUtcString; Name = "P$i"; PackageId = "P$i"; Status = 'success' })
    }
    $tail = @(Get-SUHistoryTail -Count 10)
    Assert-True ($tail.Count -eq 3) "History should retain 3 entries, got $($tail.Count)."
    Assert-True ($tail[-1].PackageId -eq 'P5') 'History did not retain the newest entry.'
}

Invoke-Test 'Failure isolation, continuation and bounded retries' {
    $root = New-TestRoot 'failure-isolation'
    $config = Read-SUConfig
    $config.schedule.retry.baseDelayMinutes = 0
    $config.schedule.retry.maxDelayMinutes = 0
    $config.schedule.retry.maxAttemptsPerDay = 2
    Write-SUJsonAtomic -Path (Get-SUPath 'config') -Object $config
    $now = Get-SUNowUtcString
    $queue = @(
        [pscustomobject]@{ Id='A'; Name='App A'; Source='winget'; FromVersion='1'; ToVersion='2'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now },
        [pscustomobject]@{ Id='B'; Name='App B'; Source='winget'; FromVersion='1'; ToVersion='2'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now },
        [pscustomobject]@{ Id='C'; Name='App C'; Source='winget'; FromVersion='1'; ToVersion='2'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now }
    )
    $context = @{ Launched = (New-Object 'System.Collections.Generic.List[string]'); Mode = 'first' }
    $hooks = @{
        GetControl = { param($r) New-FakeControl }.GetNewClosure()
        GetIdleSeconds = { 3600 }.GetNewClosure()
        TestSafety = { param($c, $needIdle) [pscustomobject]@{ Ok = $true; Reasons = @() } }.GetNewClosure()
        InvokePackage = {
            param($pkg, $cfg, $rootPath, $manual)
            $context.Launched.Add($pkg.Id)
            if ($pkg.Id -eq 'A') {
                return [pscustomobject]@{ Status='failed'; ExitCode=42; ExitCodeHex='0x0000002A'; ErrorCode='winget_failed'; ErrorText='simulated A failure'; AfterVersion=$null; StartedAtUtc=$now; EndedAtUtc=$now; DurationSeconds=0.1; TimedOut=$false; LeavingProcess=$false; ProcessId=100; UserInterrupted=$false; SafeCancelRequested=$false }
            }
            if ($pkg.Id -eq 'B') {
                throw 'simulated B exception'
            }
            return [pscustomobject]@{ Status='success'; ExitCode=0; ExitCodeHex='0x00000000'; ErrorCode=$null; ErrorText=''; AfterVersion='2'; StartedAtUtc=$now; EndedAtUtc=$now; DurationSeconds=0.1; TimedOut=$false; LeavingProcess=$false; ProcessId=101; UserInterrupted=$false; SafeCancelRequested=$false }
        }.GetNewClosure()
    }
    $first = Invoke-SUQueue -Config $config -Queue $queue -RunId 'run-one' -Trigger 'test' -Manual -Hooks $hooks
    Assert-True ($first.Processed -eq 3 -and $first.Succeeded -eq 1 -and $first.Failed -eq 2) 'Failure isolation counts are wrong.'
    Assert-True (($context.Launched -join ',') -eq 'A,B,C') 'All three packages should be attempted.'
    Assert-True (@($first.Queue).Count -eq 2) 'Failed packages should remain queued.'
    Assert-True (@(Read-SUHistory).entries.Count -eq 3) 'Each attempted package should be recorded in history.'

    $hooks.InvokePackage = {
        param($pkg, $cfg, $rootPath, $manual)
        $context.Launched.Add($pkg.Id)
        if ($pkg.Id -eq 'B') {
            return [pscustomobject]@{ Status='failed'; ExitCode=43; ExitCodeHex='0x0000002B'; ErrorCode='winget_failed'; ErrorText='simulated B failure'; AfterVersion=$null; StartedAtUtc=$now; EndedAtUtc=$now; DurationSeconds=0.1; TimedOut=$false; LeavingProcess=$false; ProcessId=102; UserInterrupted=$false; SafeCancelRequested=$false }
        }
        return [pscustomobject]@{ Status='success'; ExitCode=0; ExitCodeHex='0x00000000'; ErrorCode=$null; ErrorText=''; AfterVersion='2'; StartedAtUtc=$now; EndedAtUtc=$now; DurationSeconds=0.1; TimedOut=$false; LeavingProcess=$false; ProcessId=103; UserInterrupted=$false; SafeCancelRequested=$false }
    }.GetNewClosure()
    $second = Invoke-SUQueue -Config $config -Queue @($first.Queue) -RunId 'run-two' -Trigger 'test' -Manual -Hooks $hooks
    Assert-True ($second.Succeeded -eq 1 -and $second.Failed -eq 1 -and @($second.Queue).Count -eq 1) 'Second attempt isolation is wrong.'
    $remaining = @($second.Queue)[0]
    Assert-True ([int]$remaining.AttemptsToday -eq 2) 'Daily attempt counter should be 2.'
    $future = ConvertTo-SUUtcDate -Value $remaining.NextEligibleAtUtc
    Assert-True ($null -ne $future -and $future -gt [DateTime]::UtcNow.AddMinutes(1)) 'Exhausted item should cool down until tomorrow.'
    $fakeState = [pscustomobject]@{ queue = @($remaining); lastFullRunDate = Get-SULocalDateText; nextDiscoveryAtUtc = $null }
    $decision = Get-SUQueueDecision -State $fakeState -Config $config
    Assert-True ($decision.Type -eq 'none' -and $decision.Reason -eq 'retry_cooldown') 'Exhausted queue should enter retry cooldown.'
    $fakeState.lastFullRunDate = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
    $decision = Get-SUQueueDecision -State $fakeState -Config $config
    Assert-True ($decision.Type -eq 'full') 'A new day must prioritize the daily full discovery over an old failed queue.'
}

Invoke-Test 'User activity stops new packages and next idle window resumes remainder' {
    $root = New-TestRoot 'user-interrupt'
    $config = Read-SUConfig
    $now = Get-SUNowUtcString
    $queue = @(
        [pscustomobject]@{ Id='A'; Name='App A'; Source='winget'; FromVersion='1'; ToVersion='2'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now },
        [pscustomobject]@{ Id='B'; Name='App B'; Source='winget'; FromVersion='1'; ToVersion='2'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now },
        [pscustomobject]@{ Id='C'; Name='App C'; Source='winget'; FromVersion='1'; ToVersion='2'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now }
    )
    $context = @{ Active = $false; Launched = (New-Object 'System.Collections.Generic.List[string]'); Finished = (New-Object 'System.Collections.Generic.List[string]') }
    $hooks = @{
        GetControl = { param($r) New-FakeControl }.GetNewClosure()
        GetIdleSeconds = { if ($context.Active) { 12 } else { 3600 } }.GetNewClosure()
        TestSafety = { param($c, $needIdle) [pscustomobject]@{ Ok = $true; Reasons = @() } }.GetNewClosure()
        InvokePackage = {
            param($pkg, $cfg, $rootPath, $manual)
            $context.Launched.Add($pkg.Id)
            if ($pkg.Id -eq 'A') {
                $context.Active = $true
                Start-Sleep -Milliseconds 150
            }
            $context.Finished.Add($pkg.Id)
            return [pscustomobject]@{ Status='success'; ExitCode=0; ExitCodeHex='0x00000000'; ErrorCode=$null; ErrorText=''; AfterVersion='2'; StartedAtUtc=$now; EndedAtUtc=$now; DurationSeconds=0.15; TimedOut=$false; LeavingProcess=$false; ProcessId=200; UserInterrupted=$false; SafeCancelRequested=$false }
        }.GetNewClosure()
    }
    $first = Invoke-SUQueue -Config $config -Queue $queue -RunId 'interrupt-one' -Trigger 'test' -Hooks $hooks
    Assert-True ($first.Outcome -eq 'interrupted' -and $first.Reason -eq 'user_active') 'Activity should interrupt queue.'
    Assert-True (($context.Launched -join ',') -eq 'A') 'No package after A may start after user activity.'
    Assert-True (($context.Finished -join ',') -eq 'A') 'The current package A must be allowed to finish naturally.'
    Assert-True (@($first.Queue).Count -eq 2 -and $first.Queue[0].Id -eq 'B' -and $first.Queue[1].Id -eq 'C') 'Remaining B and C were not preserved.'
    $context.Active = $false
    $second = Invoke-SUQueue -Config $config -Queue @($first.Queue) -RunId 'interrupt-two' -Trigger 'test' -Hooks $hooks
    Assert-True ($second.Outcome -eq 'completed' -and (($context.Launched -join ',') -eq 'A,B,C')) 'Next idle window did not resume B and C.'
}

Invoke-Test 'Duplicate monitor entry is rejected by a cross-process named mutex' {
    $root = New-TestRoot 'duplicate-instance'
    $ready = Join-Path $tempBase 'lock-ready.txt'
    $release = Join-Path $tempBase 'lock-release.txt'
    $holder = Join-Path $PSScriptRoot 'LockHolder.ps1'
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $child = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -ArgumentList @(
        '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$holder`"",
        '-ModulePath', "`"$modulePath`"", '-RootPath', "`"$root`"", '-ReadyFile', "`"$ready`"", '-ReleaseFile', "`"$release`""
    )
    try {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-Path -LiteralPath $ready) -and $watch.Elapsed.TotalSeconds -lt 10) {
            if ($child.HasExited) { throw "Lock holder exited early with code $($child.ExitCode)." }
            Start-Sleep -Milliseconds 100
        }
        Assert-True (Test-Path -LiteralPath $ready) 'Lock holder did not acquire the mutex.'
        $secondLock = Enter-SUResourceLock -Kind 'Monitor' -RootPath $root -TimeoutMilliseconds 0
        Assert-True ($null -eq $secondLock) 'Second monitor lock should have been rejected.'
        if ($null -ne $secondLock) { Exit-SUResourceLock -Lock $secondLock }
        [IO.File]::WriteAllText($release, 'go')
        Assert-True ($child.WaitForExit(10000)) 'Lock holder did not exit cleanly.'
        Assert-True (Test-SUResourceLockAvailable -Kind 'Monitor' -RootPath $root) 'Mutex was not released.'
    }
    finally {
        if (-not (Test-Path -LiteralPath $release)) { [IO.File]::WriteAllText($release, 'go') }
        if (-not $child.HasExited) {
            try { [void]$child.WaitForExit(5000) } catch { }
        }
    }
}

Invoke-Test 'Installation is idempotent and deployed uninstall removes task, shim and runtime' {
    $runtime = Join-Path $tempBase 'deploy-runtime'
    $bin = Join-Path $tempBase 'deploy-bin'
    $taskName = "SilentUpdate-Test-$PID"
    Initialize-SUEnvironment -RootPath $projectRoot
    try {
        $first = Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $runtime -CommandDirectory $bin -TaskName $taskName -SkipStart
        $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        Assert-True ($null -ne $task) 'Test scheduled task was not created.'
        Assert-True ([string]$task.Principal.RunLevel -eq 'Limited') 'Task must use limited rights.'
        Assert-True ([string]$task.Principal.LogonType -eq 'Interactive') 'Task must use interactive current-user logon.'
        Assert-True ([string]$task.Settings.MultipleInstances -eq 'IgnoreNew') 'Task must ignore overlapping instances.'
        Assert-True (-not [bool]$task.Settings.IdleSettings.StopOnIdleEnd) 'Task must not stop when the user resumes activity.'
        Assert-True (-not [bool]$task.Settings.RunOnlyIfIdle) 'Task must run regardless of Task Scheduler idle heuristics.'
        Assert-True (Test-Path -LiteralPath $first.CommandPath) 'CLI shim was not written.'
        $foreignRoot = Join-Path $tempBase 'other-deployment'
        Assert-True (-not (Test-SUMonitorTaskOwner -Task $task -RuntimeRoot $foreignRoot)) 'Task was accepted for the wrong runtime.'
        $collision = $false
        try {
            Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $foreignRoot -CommandDirectory $bin -TaskName $taskName -SkipStart | Out-Null
        }
        catch { $collision = $_.Exception.Message -like '*unrelated scheduled task*' }
        Assert-True ($collision -and -not (Test-Path $foreignRoot)) 'A task name collision was not rejected before installation.'
        & (Join-Path $runtime 'scripts\set-monitor.ps1') disable
        Assert-True ((Get-ScheduledTask -TaskName $taskName -TaskPath '\').State -eq 'Disabled') 'The matching task was not disabled.'

        Initialize-SUEnvironment -RootPath $runtime
        $runtimeConfig = Read-SUConfig
        $runtimeConfig.monitor.idleThresholdMinutes = 7
        Write-SUJsonAtomic -Path (Get-SUPath 'config') -Object $runtimeConfig

        Initialize-SUEnvironment -RootPath $projectRoot
        $second = Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $runtime -CommandDirectory $bin -TaskName $taskName -SkipStart
        $tasks = @(Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)
        Assert-True ($tasks.Count -eq 1) 'Reinstall created duplicate scheduled tasks.'
        Initialize-SUEnvironment -RootPath $runtime
        Assert-True ([double](Read-SUConfig).monitor.idleThresholdMinutes -eq 7) 'Reinstall overwrote user configuration.'

        $entry = Join-Path $runtime 'scripts\silentupdate.ps1'
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $statusProcess = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -Wait -ArgumentList @(
            '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$entry`"", 'status'
        )
        Assert-True ($statusProcess.ExitCode -eq 0) "Deployed status command failed with $($statusProcess.ExitCode)."

        $uninstallProcess = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -Wait -ArgumentList @(
            '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$entry`"", 'uninstall'
        )
        Assert-True ($uninstallProcess.ExitCode -eq 0) "Deployed uninstall failed with $($uninstallProcess.ExitCode)."
        Assert-True ($null -eq (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) 'Scheduled task remained after uninstall.'
        Assert-True (-not (Test-Path -LiteralPath $runtime)) 'Runtime directory remained after uninstall.'
        Assert-True (-not (Test-Path -LiteralPath $second.CommandPath)) 'CLI shim remained after uninstall.'
        Initialize-SUEnvironment -RootPath $projectRoot
        $again = Remove-SUDeployment -RuntimeRoot $runtime -TaskName $taskName
        Assert-True ($again.AlreadyAbsent) 'Second uninstall should be idempotent.'
    }
    finally {
        Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue | ForEach-Object {
            Unregister-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
}

foreach ($suite in 'Policy','Cli','Winget','Upgrade','Validator') {
    Invoke-Test "$suite regression tests" {
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "Test-$suite.ps1")
        Assert-True ($LASTEXITCODE -eq 0) "$suite suite failed with $LASTEXITCODE"
    }
}

if (-not $KeepTemporary -and (Test-Path -LiteralPath $tempBase)) {
    $resolvedTemp = [IO.Path]::GetFullPath($tempBase)
    $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolvedTemp.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $resolvedTemp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ""
Write-Host ("Tests passed: $script:TestsPassed; failed: $script:TestsFailed")
if ($script:TestsFailed -gt 0) {
    $script:Failures | ForEach-Object { Write-Host $_ }
    exit 1
}
exit 0
