[CmdletBinding()]
param(
    [switch]$KeepTemporary,
    [switch]$SkipLiveEnvironment
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'SourceEncodingGuard.ps1')
$encodingViolations = @(Get-SUSourceEncodingViolations -RootPath $projectRoot)
if ($encodingViolations.Count -gt 0) {
    Write-Host '[FAIL] source encoding guard :: files without UTF-8 BOM contain non-ASCII bytes:'
    $encodingViolations | ForEach-Object { Write-Host ('  ' + $_) }
    exit 1
}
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

function Get-ChildPSModulePath {
    param([string]$Current = $env:PSModulePath)
    $segments = New-Object 'System.Collections.Generic.List[string]'
    foreach ($segment in @(([string]$Current) -split ';')) {
        $trimmed = $segment.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
        # Drop PowerShell 7 module roots so Windows PowerShell 5.1 children autoload their own modules.
        if ($trimmed -match '(?i)(^|\\)(Documents\\PowerShell\\Modules|Program Files\\PowerShell\\Modules|PowerShell\\(7|[0-9]+)\\Modules)$') { continue }
        if (-not $segments.Contains($trimmed)) { $segments.Add($trimmed) }
    }
    foreach ($required in @((Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules'), (Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules'))) {
        if (-not $segments.Contains($required) -and (Test-Path -LiteralPath $required)) { $segments.Add($required) }
    }
    return ($segments.ToArray() -join ';')
}

function Invoke-IsolatedPowerShell {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [string[]]$Arguments = @(),
        [int]$TimeoutMilliseconds = 120000
    )
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $items = New-Object 'System.Collections.Generic.List[string]'
    foreach ($item in @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $ScriptPath + '"'))) {
        $items.Add($item)
    }
    foreach ($argument in @($Arguments)) {
        $items.Add([string]$argument)
    }
    $hadModulePath = Test-Path Env:\PSModulePath
    $originalModulePath = $env:PSModulePath
    try {
        $env:PSModulePath = Get-ChildPSModulePath -Current $originalModulePath
        $process = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -ArgumentList $items.ToArray()
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (-not $process.HasExited -and $watch.ElapsedMilliseconds -lt $TimeoutMilliseconds) {
            Start-Sleep -Milliseconds 100
        }
        if (-not $process.HasExited) {
            try {
                $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                if (Test-Path -LiteralPath $taskkill -PathType Leaf) {
                    & $taskkill /PID ([int]$process.Id) /T /F 2>&1 | Out-Null
                }
                if (-not $process.HasExited) { $process.Kill() }
            }
            catch { }
            throw ("Isolated PowerShell timed out after $TimeoutMilliseconds ms: " + $ScriptPath)
        }
        return $process.ExitCode
    }
    finally {
        if ($hadModulePath) { $env:PSModulePath = $originalModulePath }
        else { Remove-Item Env:\PSModulePath -ErrorAction SilentlyContinue }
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

if (-not $SkipLiveEnvironment) {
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
    Write-Host '[SKIP] Live VASP process-name detection (environment-dependent check skipped)'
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
        [pscustomobject]@{ Id='A'; Name='App A'; Source='winget'; FromVersion='1'; ToVersion='2'; Scope='User'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now },
        [pscustomobject]@{ Id='B'; Name='App B'; Source='winget'; FromVersion='1'; ToVersion='2'; Scope='User'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now },
        [pscustomobject]@{ Id='C'; Name='App C'; Source='winget'; FromVersion='1'; ToVersion='2'; Scope='User'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now }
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
    Assert-True ($first.Outcome -eq 'partial_success' -and $first.Reason -eq 'winget_failed') 'Failure isolation should report partial_success with the first failure reason.'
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
    Assert-True ($decision.Type -eq 'none' -and $decision.Reason -eq 'daily_limit') 'Exhausted queue should report the daily retry cap.'
    $fakeState.lastFullRunDate = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
    $decision = Get-SUQueueDecision -State $fakeState -Config $config
    Assert-True ($decision.Type -eq 'full') 'A new day must prioritize the daily full discovery over an old failed queue.'
}

Invoke-Test 'User activity stops new packages and next idle window resumes remainder' {
    $root = New-TestRoot 'user-interrupt'
    $config = Read-SUConfig
    $now = Get-SUNowUtcString
    $queue = @(
        [pscustomobject]@{ Id='A'; Name='App A'; Source='winget'; FromVersion='1'; ToVersion='2'; Scope='User'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now },
        [pscustomobject]@{ Id='B'; Name='App B'; Source='winget'; FromVersion='1'; ToVersion='2'; Scope='User'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now },
        [pscustomobject]@{ Id='C'; Name='App C'; Source='winget'; FromVersion='1'; ToVersion='2'; Scope='User'; Status='pending'; AttemptsToday=0; AttemptDate=$null; TotalAttempts=0; NextEligibleAtUtc=$now }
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
    $hadModulePath = Test-Path Env:\PSModulePath
    $originalModulePath = $env:PSModulePath
    try {
        $env:PSModulePath = Get-ChildPSModulePath -Current $originalModulePath
        $child = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -ArgumentList @(
            '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$holder`"",
            '-ModulePath', "`"$modulePath`"", '-RootPath', "`"$root`"", '-ReadyFile', "`"$ready`"", '-ReleaseFile', "`"$release`""
        )
    }
    finally {
        if ($hadModulePath) { $env:PSModulePath = $originalModulePath }
        else { Remove-Item Env:\PSModulePath -ErrorAction SilentlyContinue }
    }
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

if (-not $SkipLiveEnvironment) {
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
        $installedMetadata = [IO.File]::ReadAllText((Join-Path $runtime 'install.json'), (New-Object Text.UTF8Encoding($false))) | ConvertFrom-Json
        Assert-True ([string]$installedMetadata.runLevel -eq 'Limited' -and [bool]$installedMetadata.elevated -eq $false) 'install.json must record Limited runLevel and elevated=false by default.'
        $foreignRoot = Join-Path $tempBase 'other-deployment'
        Assert-True (-not (Test-SUMonitorTaskOwner -Task $task -RuntimeRoot $foreignRoot)) 'Task was accepted for the wrong runtime.'
        $collision = $false
        try {
            Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $foreignRoot -CommandDirectory $bin -TaskName $taskName -SkipStart | Out-Null
        }
        catch { $collision = $_.Exception.Message -like '*unrelated scheduled task*' }
        Assert-True ($collision -and -not (Test-Path $foreignRoot)) 'A task name collision was not rejected before installation.'
        $foreignOwned = Join-Path $tempBase 'other-owned-deployment'
        $null = Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $foreignOwned -CommandDirectory (Join-Path $tempBase 'other-owned-bin') -TaskName $taskName -NoTask
        $foreignDisable = Invoke-IsolatedPowerShell -ScriptPath (Join-Path $foreignOwned 'scripts\set-monitor.ps1') -Arguments @('disable')
        Assert-True ($foreignDisable -ne 0) 'set-monitor accepted a task owned by another runtime.'
        $foreignTask = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        Assert-True ([bool]$foreignTask.Settings.Enabled) 'Foreign runtime changed another runtime task.'
        Initialize-SUEnvironment -RootPath $foreignOwned
        $null = Remove-SUDeployment -RuntimeRoot $foreignOwned -TaskName ''
        Initialize-SUEnvironment -RootPath $projectRoot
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
        $hadModulePath = Test-Path Env:\PSModulePath
        $originalModulePath = $env:PSModulePath
        try {
            $env:PSModulePath = Get-ChildPSModulePath -Current $originalModulePath
            $statusProcess = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -Wait -ArgumentList @(
                '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$entry`"", 'status'
            )
            Assert-True ($statusProcess.ExitCode -eq 0) "Deployed status command failed with $($statusProcess.ExitCode)."

            $uninstallProcess = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -Wait -ArgumentList @(
                '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$entry`"", 'uninstall'
            )
            Assert-True ($uninstallProcess.ExitCode -eq 0) "Deployed uninstall failed with $($uninstallProcess.ExitCode)."
        }
        finally {
            if ($hadModulePath) { $env:PSModulePath = $originalModulePath }
            else { Remove-Item Env:\PSModulePath -ErrorAction SilentlyContinue }
        }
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

Invoke-Test 'Running monitor task can be disabled and re-enabled safely' {
    $switchRoot = Join-Path $tempBase 'task-switch-root'
    $runtime = Join-Path $switchRoot 'LocalAppData\SilentUpdate'
    $bin = Join-Path $switchRoot 'LocalAppData\Microsoft\WindowsApps'
    $taskName = "SilentUpdate-Switch-$PID"
    $entry = Join-Path $runtime 'scripts\silentupdate.ps1'
    $setMonitor = Join-Path $runtime 'scripts\set-monitor.ps1'
    Initialize-SUEnvironment -RootPath $projectRoot
    try {
        $null = Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $runtime -CommandDirectory $bin -TaskName $taskName -SkipStart
        $pauseExit = Invoke-IsolatedPowerShell -ScriptPath $entry -Arguments @('pause')
        Assert-True ($pauseExit -eq 0) "Failed to pause isolated runtime (exit $pauseExit)."
        $enableExit = Invoke-IsolatedPowerShell -ScriptPath $setMonitor -Arguments @('enable')
        Assert-True ($enableExit -eq 0) "Failed to start isolated monitor task (exit $enableExit)."
        $watch = [Diagnostics.Stopwatch]::StartNew()
        do {
            Start-Sleep -Milliseconds 200
            $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        } while ([string]$task.State -ne 'Running' -and $watch.Elapsed.TotalSeconds -lt 20)
        Assert-True ([string]$task.State -eq 'Running' -and [bool]$task.Settings.Enabled) 'Isolated monitor task did not reach Running state.'
        $disableExit = Invoke-IsolatedPowerShell -ScriptPath $setMonitor -Arguments @('disable')
        Assert-True ($disableExit -eq 0) "Failed to disable running monitor task (exit $disableExit)."
        $runningTask = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        Assert-True (-not [bool]$runningTask.Settings.Enabled) 'Running monitor task stayed enabled after disable.'
        Assert-True ([string]$runningTask.State -eq 'Running') 'Monitor task stopped before the re-enable check.'
        $reenableExit = Invoke-IsolatedPowerShell -ScriptPath $setMonitor -Arguments @('enable')
        Assert-True ($reenableExit -eq 0) "Failed to re-enable running monitor task (exit $reenableExit)."
        $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        Assert-True ([bool]$task.Settings.Enabled) 'Running monitor task stayed disabled after re-enable.'
        $uninstallExit = Invoke-IsolatedPowerShell -ScriptPath $entry -Arguments @('uninstall')
        Assert-True ($uninstallExit -eq 0) "Task-switch uninstall failed (exit $uninstallExit)."
        Assert-True ($null -eq (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) 'Task remained after task-switch uninstall.'
        Assert-True (-not (Test-Path -LiteralPath $runtime)) 'Task-switch runtime remained after uninstall.'
    }
    finally {
        if ($null -ne (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) {
            $statePath = Join-Path $runtime 'state.json'
            if (Test-Path -LiteralPath $statePath) {
                try {
                    $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ([bool]$state.monitor.running -and [int]$state.monitor.processId -gt 0) {
                        Stop-Process -Id ([int]$state.monitor.processId) -Force -ErrorAction SilentlyContinue
                    }
                }
                catch { }
            }
            Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue | ForEach-Object {
                Unregister-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
            }
        }
        if (Test-Path -LiteralPath $runtime) {
            try { [void](Invoke-IsolatedPowerShell -ScriptPath $entry -Arguments @('uninstall')) } catch { }
        }
        Initialize-SUEnvironment -RootPath $projectRoot
    }
}

Invoke-Test 'Missing monitor task disable is idempotent and clears autostart' {
    $missingRoot = Join-Path $tempBase 'missing-task-root'
    $missingRuntime = Join-Path $missingRoot 'LocalAppData\SilentUpdate'
    $missingBin = Join-Path $missingRoot 'LocalAppData\Microsoft\WindowsApps'
    $missingTask = "SilentUpdate-Missing-$PID"
    $ownerRuntime = Join-Path $tempBase 'foreign-owner-runtime'
    $foreignTask = "SilentUpdate-Owned-$PID"
    $foreignRoot = Join-Path $tempBase 'foreign-backend-root'
    $foreignRuntime = Join-Path $foreignRoot 'LocalAppData\SilentUpdate'
    Initialize-SUEnvironment -RootPath $projectRoot
    try {
        $null = Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $missingRuntime -CommandDirectory $missingBin -TaskName $missingTask -NoTask
        $missingScript = Join-Path $missingRuntime 'scripts\set-monitor.ps1'
        $disableExit = Invoke-IsolatedPowerShell -ScriptPath $missingScript -Arguments @('disable')
        Assert-True ($disableExit -eq 0) "Disabling a missing monitor task failed (exit $disableExit)."
        $enableExit = Invoke-IsolatedPowerShell -ScriptPath $missingScript -Arguments @('enable')
        Assert-True ($enableExit -ne 0) 'Enabling a missing monitor task must fail.'

        $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
        if (-not (Test-Path -LiteralPath $csc -PathType Leaf)) {
            $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
        }
        Assert-True (Test-Path -LiteralPath $csc -PathType Leaf) 'Framework csc.exe was not found.'
        $frameworkDir = Split-Path -Parent $csc
        $backendDll = Join-Path $tempBase 'BackendServiceTest.dll'
        $compilerArgs = @('/nologo', '/codepage:65001', '/target:library', '/platform:anycpu', '/optimize+', '/debug-', "/out:$backendDll")
        foreach ($reference in @('mscorlib.dll', 'System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'System.Web.Extensions.dll', 'System.IO.Compression.dll', 'System.IO.Compression.FileSystem.dll')) {
            $compilerArgs += "/reference:$(Join-Path $frameworkDir $reference)"
        }
        $compilerArgs += @(
            (Join-Path $projectRoot 'app\SilentUpdate.Tray\JsonUtil.cs'),
            (Join-Path $projectRoot 'app\SilentUpdate.Tray\AppEnvironment.cs'),
            (Join-Path $projectRoot 'app\SilentUpdate.Tray\NativeMethods.cs'),
            (Join-Path $projectRoot 'app\SilentUpdate.Tray\BackendService.cs')
        )
        $compileOutput = @(& $csc @compilerArgs 2>&1 | ForEach-Object { [string]$_ })
        Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $backendDll -PathType Leaf)) ("BackendService compilation failed: " + ($compileOutput -join ' | '))
        Add-Type -AssemblyName System.Web.Extensions
        $assembly = [Reflection.Assembly]::LoadFrom($backendDll)
        $appEnvironmentType = $assembly.GetType('SilentUpdateTray.AppEnvironment', $true)
        $backendType = $assembly.GetType('SilentUpdateTray.BackendService', $true)
        $applyMethod = $backendType.GetMethod('ApplyAutoStart', [Reflection.BindingFlags]::Instance -bor [Reflection.BindingFlags]::Public)
        Assert-True ($null -ne $applyMethod) 'BackendService.ApplyAutoStart was not found.'
        $appEnvironmentType.GetField('TestMode').SetValue($null, $true)
        $appEnvironmentType.GetField('TestTaskName').SetValue($null, $missingTask)
        $appEnvironmentType.GetField('TestRoot').SetValue($null, $missingRoot)
        $runValueFile = Join-Path $missingRoot 'autostart-run-value.txt'
        [IO.File]::WriteAllText($runValueFile, '"C:\fake\SilentUpdate.exe" --tray', (New-Object Text.UTF8Encoding($false)))
        $backend = [Activator]::CreateInstance($backendType, $true)
        $result = $applyMethod.Invoke($backend, [object[]]@($false, $null))
        $exitCode = [int]$result.GetType().GetField('ExitCode').GetValue($result)
        Assert-True ($exitCode -eq 0) "ApplyAutoStart(false) failed while the task was missing (exit $exitCode)."
        Assert-True (-not (Test-Path -LiteralPath $runValueFile)) 'ApplyAutoStart(false) left the Run value behind for a missing task.'

        $null = Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $ownerRuntime -CommandDirectory (Join-Path $tempBase 'foreign-owner-bin') -TaskName $foreignTask -SkipStart
        $null = Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $foreignRuntime -CommandDirectory (Join-Path $foreignRoot 'LocalAppData\Microsoft\WindowsApps') -TaskName $foreignTask -NoTask
        $foreignRunFile = Join-Path $foreignRoot 'autostart-run-value.txt'
        [IO.File]::WriteAllText($foreignRunFile, '"C:\fake\SilentUpdate.exe" --tray', (New-Object Text.UTF8Encoding($false)))
        $appEnvironmentType.GetField('TestTaskName').SetValue($null, $foreignTask)
        $appEnvironmentType.GetField('TestRoot').SetValue($null, $foreignRoot)
        $foreignBackend = [Activator]::CreateInstance($backendType, $true)
        $foreignResult = $applyMethod.Invoke($foreignBackend, [object[]]@($false, $null))
        $foreignExit = [int]$foreignResult.GetType().GetField('ExitCode').GetValue($foreignResult)
        Assert-True ($foreignExit -ne 0) 'ApplyAutoStart(false) treated an unrelated task as success.'
        Assert-True (-not (Test-Path -LiteralPath $foreignRunFile)) 'ApplyAutoStart(false) left the Run value behind after a task error.'
    }
    finally {
        foreach ($rootToRemove in @($missingRuntime, $ownerRuntime, $foreignRuntime)) {
            if (Test-Path -LiteralPath $rootToRemove) {
                try {
                    Initialize-SUEnvironment -RootPath $rootToRemove
                    $null = Remove-SUDeployment -RuntimeRoot $rootToRemove -TaskName '' -WaitTimeoutSeconds 5
                }
                catch { }
            }
        }
        Get-ScheduledTask -TaskName $foreignTask -ErrorAction SilentlyContinue | ForEach-Object {
            Unregister-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
        }
        Initialize-SUEnvironment -RootPath $projectRoot
    }
}
}
else {
    Write-Host '[SKIP] Scheduled task integration tests (isolated environment skips task creation, autostart registry and task-run checks)'
}

foreach ($suite in 'Policy','Cli','Winget','WingetSources','ElevationPassThrough','ElevationSecurity','Upgrade','Validator','IntegrationManual','MonitorFallback','Hardening','ProcessRunner','SuspendExpiry') {
    Invoke-Test "$suite regression tests" {
        $hadModulePath = Test-Path Env:\PSModulePath
        $originalModulePath = $env:PSModulePath
        $suiteExitCode = 1
        try {
            $env:PSModulePath = Get-ChildPSModulePath -Current $originalModulePath
            & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "Test-$suite.ps1")
            $suiteExitCode = $LASTEXITCODE
        }
        finally {
            if ($hadModulePath) { $env:PSModulePath = $originalModulePath }
            else { Remove-Item Env:\PSModulePath -ErrorAction SilentlyContinue }
        }
        Assert-True ($suiteExitCode -eq 0) "$suite suite failed with $suiteExitCode"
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
