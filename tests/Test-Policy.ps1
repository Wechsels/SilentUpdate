$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force
$script:Module = Get-Module SilentUpdate

$tempBase = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdatePolicyTests-" + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempBase -Force)
$script:RootCounter = 0
$script:Passed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Invoke-PolicyTest {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
    }
    catch {
        throw ("[FAIL] $Name :: " + $_.Exception.Message)
    }
    $script:Passed++
    Write-Host ("[PASS] " + $Name)
}

function New-PolicyRoot {
    param([string]$Name = 'case')
    $script:RootCounter++
    $root = Join-Path $tempBase ("{0:D2}-{1}" -f $script:RootCounter, $Name)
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

function Set-PolicyConfigJson {
    param([string]$Root, [string]$Json)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText((Join-Path $Root 'config.json'), $Json, $utf8)
}

function Write-PolicyConfigObject {
    param([string]$Root, [object]$Config)
    Set-PolicyConfigJson -Root $Root -Json ($Config | ConvertTo-Json -Depth 12)
}

function New-PolicyQueueItem {
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [string]$Name = '',
        [string]$Source = 'winget',
        [string]$Status = 'pending',
        [int]$AttemptsToday = 0,
        [object]$AttemptDate = $null,
        [int]$TotalAttempts = 0,
        [object]$NextEligibleAtUtc = $null
    )
    if ([string]::IsNullOrEmpty($Name)) { $Name = $Id }
    if ($null -eq $NextEligibleAtUtc) {
        $NextEligibleAtUtc = [DateTime]::UtcNow.AddMinutes(-5).ToString('o')
    }
    return [pscustomobject]@{
        Id                  = $Id
        Name                = $Name
        Source              = $Source
        FromVersion         = '1.0'
        ToVersion           = '2.0'
        Scope               = 'User'
        InstallerTypes      = @('msi')
        Status              = $Status
        AttemptsToday       = $AttemptsToday
        AttemptDate         = $AttemptDate
        TotalAttempts       = $TotalAttempts
        NextEligibleAtUtc   = $NextEligibleAtUtc
        LastAttemptAtUtc    = $null
        LastExitCode        = $null
        LastExitCodeHex     = $null
        LastErrorCode       = $null
        LastErrorText       = $null
        LastDurationSeconds = $null
    }
}

function New-PolicyContext {
    return @{
        Launched      = (New-Object 'System.Collections.Generic.List[string]')
        SafetyCalls   = (New-Object 'System.Collections.Generic.List[bool]')
        FailIds       = @()
        SafetyReasons = @()
        Paused        = $false
        Stop          = $false
        Active        = $false
    }
}

function New-PolicyHooks {
    param([Parameter(Mandatory = $true)][hashtable]$Context)

    $hooks = @{
        GetControl = {
            param($hookRoot)
            [pscustomobject]@{ manualPaused = [bool]$Context.Paused; stopRequested = [bool]$Context.Stop; updatedAtUtc = $null }
        }.GetNewClosure()
        GetIdleSeconds = {
            if ([bool]$Context.Active) { 12 } else { 3600 }
        }.GetNewClosure()
        TestSafety = {
            param($hookConfig, $hookRequireIdle)
            $Context.SafetyCalls.Add([bool]$hookRequireIdle)
            if (@($Context.SafetyReasons).Count -gt 0) {
                return [pscustomobject]@{ Ok = $false; Reasons = @($Context.SafetyReasons) }
            }
            return [pscustomobject]@{ Ok = $true; Reasons = @() }
        }.GetNewClosure()
        InvokePackage = {
            param($pkg, $cfg, $rootPath, $manual)
            $Context.Launched.Add([string]$pkg.Id)
            if ($Context.ContainsKey('OnPackage') -and $null -ne $Context.OnPackage) {
                return (& $Context.OnPackage $pkg $cfg $rootPath $manual)
            }
            $now = Get-SUNowUtcString
            if (@($Context.FailIds) -contains [string]$pkg.Id) {
                return [pscustomobject]@{
                    Status = 'failed'; ExitCode = 42; ExitCodeHex = '0x0000002A'
                    ErrorCode = 'winget_failed'; ErrorText = 'simulated failure'
                    FromVersion = $pkg.FromVersion; AfterVersion = $null
                    StartedAtUtc = $now; EndedAtUtc = $now; DurationSeconds = 0.1
                    TimedOut = $false; LeavingProcess = $false; ProcessId = 1001
                    UserInterrupted = $false; InterruptReason = $null; SafeCancelRequested = $false
                }
            }
            return [pscustomobject]@{
                Status = 'success'; ExitCode = 0; ExitCodeHex = '0x00000000'
                ErrorCode = $null; ErrorText = ''
                FromVersion = $pkg.FromVersion; AfterVersion = $pkg.ToVersion
                StartedAtUtc = $now; EndedAtUtc = $now; DurationSeconds = 0.1
                TimedOut = $false; LeavingProcess = $false; ProcessId = 1002
                UserInterrupted = $false; InterruptReason = $null; SafeCancelRequested = $false
            }
        }.GetNewClosure()
    }
    if ($Context.ContainsKey('GetNow') -and $null -ne $Context.GetNow) {
        $hooks.GetNow = { & $Context.GetNow }.GetNewClosure()
    }
    if ($Context.ContainsKey('TestPackageFilter') -and $null -ne $Context.TestPackageFilter) {
        $hooks.TestPackageFilter = { param($c, $i, $n, $s) & $Context.TestPackageFilter $c $i $n $s }.GetNewClosure()
    }
    return $hooks
}

function Get-ModuleFunctionBody {
    param([string]$Name)
    return (& $script:Module { param($n) (Get-Item ("function:" + $n)).ScriptBlock } $Name)
}

function Set-ModuleFunction {
    param([string]$Name, [scriptblock]$Body)
    & $script:Module { param($n, $b) Set-Item -Path ("function:" + $n) -Value $b } $Name $Body
}

$originalTestSafety = Get-ModuleFunctionBody 'Test-SUSafety'
$originalUpgradePlan = Get-ModuleFunctionBody 'Get-SUUpgradePlan'
$originalPackageUpdate = Get-ModuleFunctionBody 'Invoke-SUPackageUpdate'

function Restore-PolicyModuleMocks {
    Set-ModuleFunction 'Test-SUSafety' $originalTestSafety
    Set-ModuleFunction 'Get-SUUpgradePlan' $originalUpgradePlan
    Set-ModuleFunction 'Invoke-SUPackageUpdate' $originalPackageUpdate
}

function Set-PolicyWindowExcludingNow {
    param([Parameter(Mandatory = $true)][object]$Config)
    $today = [int](Get-Date).DayOfWeek
    $otherDay = ($today + 1) % 7
    $Config.schedule.window.enabled = $true
    $Config.schedule.window.start = '00:00'
    $Config.schedule.window.end = '00:01'
    $Config.schedule.window.days = @($otherDay)
}

try {
    Invoke-PolicyTest 'Default config merges new v2 fields and stays backward compatible' {
        $root = New-PolicyRoot 'config-merge'
        $defaults = Get-SUDefaultConfig
        Assert-True ($defaults.schedule.window.enabled -eq $false) 'Default window should be disabled.'
        Assert-True ($defaults.schedule.window.start -eq '22:00' -and $defaults.schedule.window.end -eq '07:00') 'Default window times are wrong.'
        Assert-True ((@($defaults.schedule.window.days) -join ',') -eq '1,2,3,4,5,6,0') 'Default window days must be Monday..Sunday with 0 as Sunday.'
        Assert-True ([int]$defaults.schedule.maxPackagesPerRun -eq 0) 'Default maxPackagesPerRun must be 0 (unlimited).'
        Assert-True ($null -ne $defaults.winget.PSObject.Properties['includeIds']) 'Default winget.includeIds is missing.'
        Assert-True (@($defaults.winget.includeIds).Count -eq 0) 'Default winget.includeIds must be empty.'
        Assert-True ($null -ne $defaults.PSObject.Properties['elevation']) 'Default elevation section is missing.'
        Assert-True ([bool]$defaults.elevation.enabled -eq $false) 'Default elevation.enabled must be false.'

        Set-PolicyConfigJson -Root $root -Json '{"monitor":{"intervalSeconds":120},"safety":{"cpu":{"thresholdPercent":50}},"winget":{"sources":["winget"],"excludeIds":["Legacy.*"]}}'
        $merged = Read-SUConfig
        Assert-True ([int]$merged.monitor.intervalSeconds -eq 120) 'Old monitor value was not preserved.'
        Assert-True ([double]$merged.safety.cpu.thresholdPercent -eq 50) 'Old safety value was not preserved.'
        Assert-True (@($merged.winget.excludeIds)[0] -eq 'Legacy.*') 'Old winget value was not preserved.'
        Assert-True ([bool]$merged.schedule.window.enabled -eq $false) 'Old config did not receive disabled window default.'
        Assert-True ([string]$merged.schedule.window.start -eq '22:00' -and [string]$merged.schedule.window.end -eq '07:00') 'Old config did not receive window time defaults.'
        Assert-True ((@($merged.schedule.window.days) -join ',') -eq '1,2,3,4,5,6,0') 'Old config did not receive window day defaults.'
        Assert-True ([int]$merged.schedule.maxPackagesPerRun -eq 0) 'Old config did not receive maxPackagesPerRun default.'
        Assert-True ($null -ne $merged.winget.PSObject.Properties['includeIds']) 'Old config did not receive winget.includeIds default.'
        Assert-True (@($merged.winget.includeIds).Count -eq 0) 'Old config includeIds default should be empty.'
        Assert-True ($null -ne $merged.PSObject.Properties['elevation'] -and [bool]$merged.elevation.enabled -eq $false) 'Old config did not receive elevation.enabled=false default.'
        Test-SUConfig -Config $merged

        Set-PolicyConfigJson -Root $root -Json '{}'
        $empty = Read-SUConfig
        Test-SUConfig -Config $empty
    }

    Invoke-PolicyTest 'Strict config validation rejects broken safety values, times, ranges, regex and lists' {
        $root = New-PolicyRoot 'config-invalid'
        $invalidCases = @(
            @{ Name = 'schema version'; Mutate = { param($c) $c.schemaVersion = 2 } },
            @{ Name = 'boolean as string'; Mutate = { param($c) $c.safety.requireAcPower = 'false' } },
            @{ Name = 'boolean as number'; Mutate = { param($c) $c.safety.requireIdle = 0 } },
            @{ Name = 'nested boolean as number'; Mutate = { param($c) $c.safety.cpu.enabled = 1 } },
            @{ Name = 'winget boolean as string'; Mutate = { param($c) $c.winget.onlyUserScope = 'true' } },
            @{ Name = 'window boolean as string'; Mutate = { param($c) $c.schedule.window.enabled = 'false' } },
            @{ Name = 'safety not object'; Mutate = { param($c) $c.safety = 'off' } },
            @{ Name = 'nested safety not object'; Mutate = { param($c) $c.safety.cpu = 'off' } },
            @{ Name = 'window not object'; Mutate = { param($c) $c.schedule.window = @() } },
            @{ Name = 'time single digit hour'; Mutate = { param($c) $c.schedule.window.start = '7:00' } },
            @{ Name = 'time hour 24'; Mutate = { param($c) $c.schedule.window.end = '24:00' } },
            @{ Name = 'time minute 60'; Mutate = { param($c) $c.schedule.window.start = '22:60' } },
            @{ Name = 'time not string'; Mutate = { param($c) $c.schedule.window.start = 2200 } },
            @{ Name = 'equal window times'; Mutate = { param($c) $c.schedule.window.start = '10:00'; $c.schedule.window.end = '10:00' } },
            @{ Name = 'empty days'; Mutate = { param($c) $c.schedule.window.days = @() } },
            @{ Name = 'day out of range'; Mutate = { param($c) $c.schedule.window.days = @(7) } },
            @{ Name = 'negative day'; Mutate = { param($c) $c.schedule.window.days = @(-1) } },
            @{ Name = 'day as string'; Mutate = { param($c) $c.schedule.window.days = @('1') } },
            @{ Name = 'duplicate days'; Mutate = { param($c) $c.schedule.window.days = @(1, 1) } },
            @{ Name = 'days not array'; Mutate = { param($c) $c.schedule.window.days = '1,2' } },
            @{ Name = 'negative max packages'; Mutate = { param($c) $c.schedule.maxPackagesPerRun = -1 } },
            @{ Name = 'fractional max packages'; Mutate = { param($c) $c.schedule.maxPackagesPerRun = 1.5 } },
            @{ Name = 'max packages string'; Mutate = { param($c) $c.schedule.maxPackagesPerRun = '2' } },
            @{ Name = 'max attempts zero'; Mutate = { param($c) $c.schedule.retry.maxAttemptsPerDay = 0 } },
            @{ Name = 'negative base delay'; Mutate = { param($c) $c.schedule.retry.baseDelayMinutes = -1 } },
            @{ Name = 'max delay below base'; Mutate = { param($c) $c.schedule.retry.maxDelayMinutes = 60 } },
            @{ Name = 'negative discovery delay'; Mutate = { param($c) $c.schedule.retry.discoveryFailureDelayMinutes = -1 } },
            @{ Name = 'interval as string'; Mutate = { param($c) $c.monitor.intervalSeconds = '60' } },
            @{ Name = 'startup delay negative'; Mutate = { param($c) $c.monitor.startupDelaySeconds = -1 } },
            @{ Name = 'task repeat zero'; Mutate = { param($c) $c.monitor.taskRepeatMinutes = 0 } },
            @{ Name = 'cpu threshold high'; Mutate = { param($c) $c.safety.cpu.thresholdPercent = 101 } },
            @{ Name = 'disk sample count zero'; Mutate = { param($c) $c.safety.disk.sampleCount = 0 } },
            @{ Name = 'network timeout zero'; Mutate = { param($c) $c.safety.network.timeoutSeconds = 0 } },
            @{ Name = 'probe urls empty while enabled'; Mutate = { param($c) $c.safety.network.probeUrls = @() } },
            @{ Name = 'probe url scheme'; Mutate = { param($c) $c.safety.network.probeUrls = @('ftp://example.com/probe') } },
            @{ Name = 'probe url relative'; Mutate = { param($c) $c.safety.network.probeUrls = @('/relative') } },
            @{ Name = 'probe urls not array'; Mutate = { param($c) $c.safety.network.probeUrls = 'https://example.com' } },
            @{ Name = 'compute process names empty'; Mutate = { param($c) $c.safety.compute.processNames = @() } },
            @{ Name = 'compute process names blank'; Mutate = { param($c) $c.safety.compute.processNames = @('vasp', ' ') } },
            @{ Name = 'transfer process names not array'; Mutate = { param($c) $c.safety.transfer.processNames = 'robocopy' } },
            @{ Name = 'conflict process names number item'; Mutate = { param($c) $c.safety.conflicts.processNames = @(1) } },
            @{ Name = 'include ids string'; Mutate = { param($c) $c.winget.includeIds = 'Google.*' } },
            @{ Name = 'include ids blank item'; Mutate = { param($c) $c.winget.includeIds = @('') } },
            @{ Name = 'include ids number item'; Mutate = { param($c) $c.winget.includeIds = @(5) } },
            @{ Name = 'include ids null'; Mutate = { param($c) $c.winget.includeIds = $null } },
            @{ Name = 'invalid inclusion wildcard'; Mutate = { param($c) $c.winget.includeIds = @('Product.[abc') } },
            @{ Name = 'invalid exclusion wildcard'; Mutate = { param($c) $c.winget.excludeIds = @('Product.[abc') } },
            @{ Name = 'exclude ids null'; Mutate = { param($c) $c.winget.excludeIds = $null } },
            @{ Name = 'sources empty'; Mutate = { param($c) $c.winget.sources = @() } },
            @{ Name = 'sources blank'; Mutate = { param($c) $c.winget.sources = @('winget', '') } },
            @{ Name = 'allowed installer types empty'; Mutate = { param($c) $c.winget.allowedSilentInstallerTypes = @() } },
            @{ Name = 'invalid regex'; Mutate = { param($c) $c.winget.excludeNamePatterns = @('(') } },
            @{ Name = 'blank regex'; Mutate = { param($c) $c.winget.excludeNamePatterns = @('') } },
            @{ Name = 'regex list not array'; Mutate = { param($c) $c.winget.excludeNamePatterns = '(?i)driver' } },
            @{ Name = 'safe cancel list number'; Mutate = { param($c) $c.interruption.safeCancelPackageIds = @(7) } },
            @{ Name = 'logging too small'; Mutate = { param($c) $c.logging.maxFileBytes = 512 } },
            @{ Name = 'install directory not string'; Mutate = { param($c) $c.install.commandDirectory = 5 } },
            @{ Name = 'elevation not object'; Mutate = { param($c) $c.elevation = $true } },
            @{ Name = 'elevation enabled string'; Mutate = { param($c) $c.elevation.enabled = 'true' } },
            @{ Name = 'elevation enabled number'; Mutate = { param($c) $c.elevation.enabled = 1 } },
            @{ Name = 'elevation enabled null'; Mutate = { param($c) $c.elevation.enabled = $null } }
        )
        foreach ($case in $invalidCases) {
            $bad = Get-SUDefaultConfig
            & $case.Mutate $bad
            Write-PolicyConfigObject -Root $root -Config $bad
            $threw = $false
            $detail = ''
            try { $null = Read-SUConfig }
            catch { $threw = $true; $detail = $_.Exception.Message }
            Assert-True $threw ("Invalid config was accepted ({0}). {1}" -f $case.Name, $detail)
        }

        $validCases = @(
            @{ Name = 'disabled window with empty probe urls'; Mutate = { param($c) $c.safety.network.enabled = $false; $c.safety.network.probeUrls = @() } },
            @{ Name = 'zero retry delays'; Mutate = { param($c) $c.schedule.retry.baseDelayMinutes = 0; $c.schedule.retry.maxDelayMinutes = 0 } },
            @{ Name = 'positive batch size'; Mutate = { param($c) $c.schedule.maxPackagesPerRun = 5 } },
            @{ Name = 'enabled window'; Mutate = { param($c) $c.schedule.window.enabled = $true; $c.schedule.window.start = '00:00'; $c.schedule.window.end = '23:59'; $c.schedule.window.days = @(0) } },
            @{ Name = 'include whitelist'; Mutate = { param($c) $c.winget.includeIds = @('Google.*', '*PowerToys*') } },
            @{ Name = 'whitelist and pattern regex'; Mutate = { param($c) $c.winget.excludeNamePatterns = @('(?i)\b(driver|firmware)\b') } },
            @{ Name = 'disabled compute empty list'; Mutate = { param($c) $c.safety.compute.enabled = $false; $c.safety.compute.processNames = @() } },
            @{ Name = 'elevation enabled'; Mutate = { param($c) $c.elevation.enabled = $true } }
        )
        foreach ($case in $validCases) {
            $good = Get-SUDefaultConfig
            & $case.Mutate $good
            Write-PolicyConfigObject -Root $root -Config $good
            $loaded = Read-SUConfig
            Assert-True ($null -ne $loaded) ("Valid config was rejected ({0})." -f $case.Name)
        }
    }

    Invoke-PolicyTest 'Schedule window checks local time, start day across midnight, left-closed right-open' {
        $config = Get-SUDefaultConfig
        $config.schedule.window.enabled = $false
        Assert-True (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 5, 12, 0, 0))) 'Disabled window must always be open.'

        $config.schedule.window.enabled = $true
        $config.schedule.window.start = '09:00'
        $config.schedule.window.end = '17:00'
        $config.schedule.window.days = @(1)
        Assert-True (-not (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 5, 8, 59, 59)))) 'Non-cross early time should be outside.'
        Assert-True (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 5, 9, 0, 0))) 'Non-cross start must be included.'
        Assert-True (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 5, 16, 59, 59))) 'Non-cross before end must be included.'
        Assert-True (-not (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 5, 17, 0, 0)))) 'Non-cross end must be excluded.'
        Assert-True (-not (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 6, 10, 0, 0)))) 'Non-enabled day must be outside.'

        $config.schedule.window.start = '22:00'
        $config.schedule.window.end = '07:00'
        $config.schedule.window.days = @(1)
        Assert-True (-not (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 5, 21, 59, 59)))) 'Cross-midnight before start should be outside.'
        Assert-True (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 5, 22, 0, 0))) 'Cross-midnight start must be included.'
        Assert-True (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 6, 1, 0, 0))) 'After-midnight belongs to start day and must be included.'
        Assert-True (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 6, 6, 59, 59))) 'After-midnight before end must be included.'
        Assert-True (-not (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 6, 7, 0, 0)))) 'After-midnight end must be excluded.'
        Assert-True (-not (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 4, 23, 0, 0)))) 'Sunday night belongs to Sunday, not Monday.'

        $config.schedule.window.days = @(0)
        Assert-True (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 4, 23, 0, 0))) 'Sunday night should belong to Sunday window.'
        Assert-True (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 5, 6, 0, 0))) 'Monday early morning should belong to Sunday window.'
        Assert-True (-not (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 5, 7, 0, 0)))) 'Monday 07:00 should be excluded for Sunday window.'

        $config.schedule.window.enabled = $false
        Assert-True (Test-SUScheduleWindow -Config $config -Time ([DateTime]::new(2026, 1, 6, 12, 0, 0))) 'Disabled window should ignore day and time.'
    }

    Invoke-PolicyTest 'Queue decision enforces daily retry cap for auto and manual, but allows manual cooldown skip' {
        $config = Get-SUDefaultConfig
        $config.schedule.retry.maxAttemptsPerDay = 2
        $today = Get-SULocalDateText
        $yesterday = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
        $future = [DateTime]::UtcNow.AddMinutes(30).ToString('o')
        $past = [DateTime]::UtcNow.AddMinutes(-30).ToString('o')

        foreach ($eligible in @($future, $past)) {
            $item = New-PolicyQueueItem -Id 'Exhausted.App' -Status 'failed' -AttemptsToday 2 -AttemptDate $today -NextEligibleAtUtc $eligible
            $state = [pscustomobject]@{ queue = @($item); lastFullRunDate = $today; nextDiscoveryAtUtc = $null }
            $auto = Get-SUQueueDecision -State $state -Config $config
            $man = Get-SUQueueDecision -State $state -Config $config -Manual
            Assert-True ($auto.Type -eq 'none' -and @($auto.Queue).Count -eq 0) 'Automatic decision must stop at daily retry cap.'
            Assert-True ($man.Type -eq 'none' -and @($man.Queue).Count -eq 0) 'Manual decision must not bypass daily retry cap.'
        }

        $underCap = New-PolicyQueueItem -Id 'Cooling.App' -Status 'failed' -AttemptsToday 1 -AttemptDate $today -NextEligibleAtUtc $future
        $state = [pscustomobject]@{ queue = @($underCap); lastFullRunDate = $today; nextDiscoveryAtUtc = $null }
        $auto = Get-SUQueueDecision -State $state -Config $config
        Assert-True ($auto.Type -eq 'none' -and $auto.Reason -eq 'retry_cooldown') 'Automatic decision should keep waiting during retry cooldown.'
        Assert-True (@($auto.NotDue).Count -eq 1) 'Cooling item should be reported as not due.'
        $man = Get-SUQueueDecision -State $state -Config $config -Manual
        Assert-True ($man.Type -eq 'queue' -and $man.Queue[0].Id -eq 'Cooling.App') 'Manual decision should skip retry cooldown while below daily cap.'

        $yesterdayItem = New-PolicyQueueItem -Id 'Yesterday.App' -Status 'failed' -AttemptsToday 2 -AttemptDate $yesterday -NextEligibleAtUtc $past
        $state = [pscustomobject]@{ queue = @($yesterdayItem); lastFullRunDate = $today; nextDiscoveryAtUtc = $null }
        $auto = Get-SUQueueDecision -State $state -Config $config
        $man = Get-SUQueueDecision -State $state -Config $config -Manual
        Assert-True ($auto.Type -eq 'queue' -and $man.Type -eq 'queue') 'New local day should reset daily retry cap.'

        $pendingCapped = New-PolicyQueueItem -Id 'Pending.Capped' -Status 'pending' -AttemptsToday 2 -AttemptDate $today -NextEligibleAtUtc $past
        $state = [pscustomobject]@{ queue = @($pendingCapped); lastFullRunDate = $today; nextDiscoveryAtUtc = $null }
        $man = Get-SUQueueDecision -State $state -Config $config -Manual
        Assert-True ($man.Type -eq 'none') 'Manual decision must also cap pending entries already at daily attempts.'
    }

    Invoke-PolicyTest 'Queue enforces maxPackagesPerRun batches for auto and manual and preserves remainder' {
        $root = New-PolicyRoot 'batch'
        $config = Read-SUConfig
        $config.schedule.maxPackagesPerRun = 2
        $context = New-PolicyContext
        $hooks = New-PolicyHooks -Context $context
        $queue = @(
            New-PolicyQueueItem 'A'; New-PolicyQueueItem 'B'; New-PolicyQueueItem 'C'
            New-PolicyQueueItem 'D'; New-PolicyQueueItem 'E'
        )
        $first = Invoke-SUQueue -Config $config -Queue $queue -RunId 'batch-1' -Trigger 'test' -Hooks $hooks
        Assert-True ($first.Outcome -eq 'interrupted' -and $first.Reason -eq 'batch_limit') 'First batch should stop with batch_limit.'
        Assert-True (@($first.Reasons) -contains 'batch_limit') 'batch_limit reason must be reported.'
        Assert-True ($first.Processed -eq 2 -and $first.Succeeded -eq 2 -and $first.Failed -eq 0) 'First batch counts are wrong.'
        Assert-True (@($first.Queue).Count -eq 3) 'First batch should preserve 3 remaining items.'
        Assert-True (((@($first.Queue) | ForEach-Object { $_.Id }) -join ',') -eq 'C,D,E') 'First batch remainder order is wrong.'
        Assert-True ((($context.Launched) -join ',') -eq 'A,B') 'First batch launched wrong packages.'

        $second = Invoke-SUQueue -Config $config -Queue @($first.Queue) -RunId 'batch-2' -Trigger 'test' -Hooks $hooks
        Assert-True ($second.Outcome -eq 'interrupted' -and $second.Reason -eq 'batch_limit') 'Second batch should also stop at batch_limit.'
        Assert-True ($second.Processed -eq 2 -and @($second.Queue).Count -eq 1 -and $second.Queue[0].Id -eq 'E') 'Second batch remainder is wrong.'
        Assert-True ((($context.Launched) -join ',') -eq 'A,B,C,D') 'Second batch launched wrong packages.'

        $third = Invoke-SUQueue -Config $config -Queue @($second.Queue) -RunId 'batch-3' -Trigger 'test' -Hooks $hooks
        Assert-True ($third.Outcome -eq 'completed' -and $third.Reason -eq $null) 'Final batch should finish without limit reason.'
        Assert-True ($third.Processed -eq 1 -and @($third.Queue).Count -eq 0) 'Final batch counts are wrong.'

        $config.schedule.maxPackagesPerRun = 1
        $manualContext = New-PolicyContext
        $manualHooks = New-PolicyHooks -Context $manualContext
        $manual = Invoke-SUQueue -Config $config -Queue @((New-PolicyQueueItem 'M1'), (New-PolicyQueueItem 'M2')) -RunId 'batch-manual' -Trigger 'test' -Manual -Hooks $manualHooks
        Assert-True ($manual.Outcome -eq 'interrupted' -and $manual.Reason -eq 'batch_limit') 'Manual run must also honor batch_limit.'
        Assert-True ($manual.Processed -eq 1 -and @($manual.Queue).Count -eq 1 -and $manual.Queue[0].Id -eq 'M2') 'Manual batch remainder is wrong.'
        Assert-True ((($manualContext.Launched) -join ',') -eq 'M1') 'Manual batch launched wrong packages.'

        $config.schedule.maxPackagesPerRun = 0
        $unlimitedContext = New-PolicyContext
        $unlimitedHooks = New-PolicyHooks -Context $unlimitedContext
        $unlimited = Invoke-SUQueue -Config $config -Queue @((New-PolicyQueueItem 'U1'), (New-PolicyQueueItem 'U2'), (New-PolicyQueueItem 'U3')) -RunId 'batch-unlimited' -Trigger 'test' -Manual -Hooks $unlimitedHooks
        Assert-True ($unlimited.Outcome -eq 'completed' -and $unlimited.Processed -eq 3 -and @($unlimited.Queue).Count -eq 0) 'Zero maxPackagesPerRun should be unlimited.'
    }

    Invoke-PolicyTest 'Queued items are re-filtered with current include and exclude policy before install' {
        $root = New-PolicyRoot 'filter'
        $config = Read-SUConfig
        $config.winget.includeIds = @('Allowed.*')
        $config.schedule.maxPackagesPerRun = 0
        $context = New-PolicyContext
        $hooks = New-PolicyHooks -Context $context
        $queue = @(
            (New-PolicyQueueItem -Id 'Allowed.One' -Name 'Allowed One'),
            (New-PolicyQueueItem -Id 'Other.Two' -Name 'Allowed.Two'),
            (New-PolicyQueueItem -Id 'Microsoft.VCRedist.2015' -Name 'VCRedist'),
            (New-PolicyQueueItem -Id 'Allowed.Store' -Name 'Store App' -Source 'msstore')
        )
        $result = Invoke-SUQueue -Config $config -Queue $queue -RunId 'filter-1' -Trigger 'test' -Manual -Hooks $hooks
        Assert-True ((($context.Launched) -join ',') -eq 'Allowed.One') 'Only the whitelisted winget package may install.'
        Assert-True ($result.Outcome -eq 'completed' -and $result.Processed -eq 1 -and $result.Succeeded -eq 1) 'Filtered run counts are wrong.'
        Assert-True (@($result.Queue).Count -eq 0) 'Filtered out packages must be removed from the queue.'
        $entries = @((Read-SUHistory).entries)
        $skipped = @($entries | Where-Object { $_.Status -eq 'skipped' })
        Assert-True ($skipped.Count -eq 3) "Expected 3 skipped history entries, got $($skipped.Count)."
        Assert-True (@($skipped | ForEach-Object { $_.ReasonCode }) -contains 'not_included') 'Whitelist rejection should log not_included.'
        Assert-True (@($skipped | ForEach-Object { $_.ReasonCode }) -contains 'excluded_id') 'Excluded ID rejection should log excluded_id.'
        Assert-True (@($skipped | ForEach-Object { $_.ReasonCode }) -contains 'excluded_source') 'Excluded source rejection should log excluded_source.'

        $config.schedule.maxPackagesPerRun = 1
        $batchContext = New-PolicyContext
        $batchHooks = New-PolicyHooks -Context $batchContext
        $batchQueue = @(
            (New-PolicyQueueItem -Id 'Microsoft.DotNet.DesktopRuntime' -Name 'DotNet'),
            (New-PolicyQueueItem -Id 'Allowed.A' -Name 'Allowed A'),
            (New-PolicyQueueItem -Id 'Allowed.B' -Name 'Allowed B')
        )
        $batchResult = Invoke-SUQueue -Config $config -Queue $batchQueue -RunId 'filter-2' -Trigger 'test' -Manual -Hooks $batchHooks
        Assert-True ((($batchContext.Launched) -join ',') -eq 'Allowed.A') 'Filtered package must not consume batch budget.'
        Assert-True ($batchResult.Outcome -eq 'interrupted' -and $batchResult.Reason -eq 'batch_limit' -and $batchResult.Processed -eq 1) 'Batch should stop after one installed package.'
        Assert-True (@($batchResult.Queue).Count -eq 1 -and $batchResult.Queue[0].Id -eq 'Allowed.B') 'Batch remainder should exclude filtered packages.'
    }

    Invoke-PolicyTest 'Automatic queue checks window before every package and pauses outside_window' {
        $root = New-PolicyRoot 'window-queue'
        $config = Read-SUConfig
        $config.schedule.window.enabled = $true
        $config.schedule.window.start = '22:00'
        $config.schedule.window.end = '07:00'
        $config.schedule.window.days = @(1)
        $times = New-Object 'System.Collections.Generic.Queue[DateTime]'
        $times.Enqueue([DateTime]::new(2026, 1, 5, 23, 30, 0))
        $times.Enqueue([DateTime]::new(2026, 1, 5, 23, 30, 0))
        $times.Enqueue([DateTime]::new(2026, 1, 6, 7, 0, 0))
        $context = New-PolicyContext
        $context.GetNow = { $times.Dequeue() }.GetNewClosure()
        $hooks = New-PolicyHooks -Context $context
        $queue = @((New-PolicyQueueItem 'A'), (New-PolicyQueueItem 'B'))
        $result = Invoke-SUQueue -Config $config -Queue $queue -RunId 'window-1' -Trigger 'test' -Hooks $hooks
        Assert-True ((($context.Launched) -join ',') -eq 'A') 'No package may start after the window closes.'
        Assert-True ($result.Outcome -eq 'interrupted' -and $result.Reason -eq 'outside_window') 'Window close should interrupt with outside_window.'
        Assert-True (@($result.Reasons) -contains 'outside_window') 'outside_window reason must be reported.'
        Assert-True ($result.Processed -eq 1 -and @($result.Queue).Count -eq 1 -and $result.Queue[0].Id -eq 'B') 'Remaining package must be preserved after window closes.'

        $outsideContext = New-PolicyContext
        $outsideContext.GetNow = { [DateTime]::new(2026, 1, 6, 7, 0, 0) }
        $outsideHooks = New-PolicyHooks -Context $outsideContext
        $outside = Invoke-SUQueue -Config $config -Queue @((New-PolicyQueueItem 'C'), (New-PolicyQueueItem 'D')) -RunId 'window-2' -Trigger 'test' -Hooks $outsideHooks
        Assert-True (@($outsideContext.Launched).Count -eq 0) 'No package may start when already outside the window.'
        Assert-True ($outside.Outcome -eq 'interrupted' -and $outside.Reason -eq 'outside_window' -and @($outside.Queue).Count -eq 2) 'Outside window should preserve the whole queue.'
    }

    Invoke-PolicyTest 'Monitor cycle pauses with outside_window without probing idle or starting maintenance' {
        $root = New-PolicyRoot 'monitor-window'
        $config = Read-SUConfig
        Set-PolicyWindowExcludingNow -Config $config
        Write-PolicyConfigObject -Root $root -Config $config
        $cycle = Invoke-SUMonitorCycle -Config $config
        Assert-True ($cycle.Action -eq 'paused' -and $cycle.Reason -eq 'outside_window') 'Monitor should pause outside window.'
        $state = Read-SUState
        Assert-True ($state.phase -eq 'paused') 'Monitor should set paused phase outside window.'
        Assert-True (@($state.lastPauseReasons) -contains 'outside_window') 'Monitor should record outside_window reason.'
    }

    Invoke-PolicyTest 'Idle opt-out is consistent in the monitor and between packages' {
        $root = New-PolicyRoot 'idle-opt-out'
        $config = Read-SUConfig
        $config.safety.requireIdle = $false
        $state = Read-SUState
        $state.lastFullRunDate = Get-SULocalDateText
        $state.phase = 'paused'
        $state.lastPauseReasons = @('outside_window')
        $state.lastIdleState = $true
        $state.nextDiscoveryAtUtc = [DateTime]::UtcNow.AddDays(1).ToString('o')
        Write-SUState -State $state
        $cycle = Invoke-SUMonitorCycle -Config $config
        Assert-True ($cycle.Action -eq 'no_work' -and (Read-SUState).phase -ne 'paused') 'Monitor did not leave its previous pause.'
        $context = New-PolicyContext
        $context.Active = $true
        $queue = @((New-PolicyQueueItem 'Idle.A'), (New-PolicyQueueItem 'Idle.B'))
        $result = Invoke-SUQueue -Config $config -Queue $queue -RunId 'idle' -Trigger 'automatic' -Hooks (New-PolicyHooks -Context $context)
        Assert-True ($result.Processed -eq 2 -and $result.Outcome -eq 'completed') 'Disabling idle must apply between packages too.'
    }

    Invoke-PolicyTest 'A timed-out installer blocks manual work even when conflict checks are disabled' {
        $root = New-PolicyRoot 'timeout'
        $config = Read-SUConfig
        $config.safety.conflicts.enabled = $false
        $state = Read-SUState
        $state.orphanProcess = [pscustomobject]@{ processId = $PID; packageId = 'Busy.App' }
        $state.nextDiscoveryAtUtc = [DateTime]::UtcNow.AddDays(1).ToString('o')
        Write-SUState -State $state
        $result = Invoke-SUMaintenance -Trigger manual -Config $config -RootPath $root
        Assert-True ($result.Outcome -eq 'blocked' -and $result.Reason -eq 'package_timeout') 'Live installer was ignored.'
    }

    Invoke-PolicyTest 'Automatic maintenance checks window before discovery and safety probes' {
        $root = New-PolicyRoot 'auto-outside'
        $config = Read-SUConfig
        Set-PolicyWindowExcludingNow -Config $config
        Write-PolicyConfigObject -Root $root -Config $config
        $state = Read-SUState
        $state.lastFullRunDate = $null
        $state.nextDiscoveryAtUtc = $null
        $state.queue = @((New-PolicyQueueItem 'Keep.App'))
        Write-SUState -State $state
        $global:SUPolicyMock = @{
            SafetyCalls = (New-Object 'System.Collections.Generic.List[object]')
            UpgradeCalls = 0
        }
        Set-ModuleFunction 'Test-SUSafety' {
            param([object]$Config, [string]$RootPath, [switch]$RequireIdle)
            $global:SUPolicyMock.SafetyCalls.Add([bool]$RequireIdle)
            return [pscustomobject]@{ Ok = $true; Reasons = @(); Snapshot = $null }
        }
        Set-ModuleFunction 'Get-SUUpgradePlan' {
            param([object]$Config, [string]$RootPath)
            $global:SUPolicyMock.UpgradeCalls++
            return [pscustomobject]@{ DiscoverySucceeded = $true; DiscoveryErrorCode = $null; DiscoveryErrorText = $null; All = @(); Eligible = @(); Skipped = @() }
        }
        try {
            $result = Invoke-SUMaintenance -Trigger automatic -Config $config -RootPath $root
            Assert-True ($result.Outcome -eq 'paused' -and $result.Reason -eq 'outside_window') 'Automatic maintenance outside window should pause.'
            Assert-True (@($result.Reasons) -contains 'outside_window') 'Maintenance pause reason should include outside_window.'
            Assert-True ($result.Processed -eq 0 -and $result.Pending -eq 1) 'Outside window must not process queue items.'
            Assert-True ($global:SUPolicyMock.UpgradeCalls -eq 0) 'Discovery must not start outside window.'
            Assert-True ($global:SUPolicyMock.SafetyCalls.Count -eq 0) 'Safety probes must not run outside window.'
            $after = Read-SUState
            Assert-True ($after.phase -eq 'paused' -and (@($after.lastPauseReasons) -contains 'outside_window')) 'Maintenance should persist outside_window pause state.'
            Assert-True (@($after.queue).Count -eq 1 -and $after.queue[0].Id -eq 'Keep.App') 'Outside window must preserve queued items.'
        }
        finally {
            Restore-PolicyModuleMocks
        }
    }

    Invoke-PolicyTest 'Manual queue skips window and idle but keeps safety checks' {
        $root = New-PolicyRoot 'manual-rules'
        $config = Read-SUConfig
        Set-PolicyWindowExcludingNow -Config $config
        $context = New-PolicyContext
        $context.Active = $true
        $hooks = New-PolicyHooks -Context $context
        $result = Invoke-SUQueue -Config $config -Queue @((New-PolicyQueueItem 'Manual.A')) -RunId 'manual-rules-1' -Trigger 'test' -Manual -Hooks $hooks
        Assert-True ($result.Outcome -eq 'completed' -and $result.Processed -eq 1) 'Manual run must skip window and idle checks.'
        Assert-True ((($context.Launched) -join ',') -eq 'Manual.A') 'Manual package should run despite active user and closed window.'
        Assert-True ($context.SafetyCalls.Count -eq 1 -and $context.SafetyCalls[0] -eq $false) 'Manual run must call safety without requiring idle.'

        $blockedContext = New-PolicyContext
        $blockedContext.Active = $true
        $blockedContext.SafetyReasons = @('on_battery')
        $blockedHooks = New-PolicyHooks -Context $blockedContext
        $blocked = Invoke-SUQueue -Config $config -Queue @((New-PolicyQueueItem 'Manual.B')) -RunId 'manual-rules-2' -Trigger 'test' -Manual -Hooks $blockedHooks
        Assert-True ($blocked.Outcome -eq 'blocked' -and (@($blocked.Reasons) -contains 'on_battery')) 'Manual run must still respect non-idle safety checks.'
        Assert-True (@($blockedContext.Launched).Count -eq 0) 'Safety block must prevent manual package launch.'
    }

    Invoke-PolicyTest 'Pause request interrupts automatic queue between packages and preserves remainder' {
        $root = New-PolicyRoot 'pause'
        $config = Read-SUConfig
        $context = New-PolicyContext
        $context.Paused = $true
        $hooks = New-PolicyHooks -Context $context
        $before = Invoke-SUQueue -Config $config -Queue @((New-PolicyQueueItem 'A'), (New-PolicyQueueItem 'B')) -RunId 'pause-1' -Trigger 'test' -Hooks $hooks
        Assert-True ($before.Outcome -eq 'interrupted' -and $before.Reason -eq 'pause_requested') 'Paused control should interrupt automatic queue.'
        Assert-True (@($context.Launched).Count -eq 0 -and @($before.Queue).Count -eq 2) 'Paused control must not launch any package.'

        $midContext = New-PolicyContext
        $midContext.OnPackage = {
            param($pkg, $cfg, $rootPath, $manual)
            $midContext.Paused = $true
            $now = Get-SUNowUtcString
            return [pscustomobject]@{
                Status = 'success'; ExitCode = 0; ExitCodeHex = '0x00000000'
                ErrorCode = $null; ErrorText = ''
                FromVersion = $pkg.FromVersion; AfterVersion = $pkg.ToVersion
                StartedAtUtc = $now; EndedAtUtc = $now; DurationSeconds = 0.1
                TimedOut = $false; LeavingProcess = $false; ProcessId = 1003
                UserInterrupted = $false; InterruptReason = $null; SafeCancelRequested = $false
            }
        }.GetNewClosure()
        $midHooks = New-PolicyHooks -Context $midContext
        $mid = Invoke-SUQueue -Config $config -Queue @((New-PolicyQueueItem 'A'), (New-PolicyQueueItem 'B')) -RunId 'pause-2' -Trigger 'test' -Hooks $midHooks
        Assert-True ($mid.Outcome -eq 'interrupted' -and $mid.Reason -eq 'pause_requested') 'Pause during package should interrupt after package completes.'
        Assert-True ((($midContext.Launched) -join ',') -eq 'A') 'Pause must stop before the next package.'
        Assert-True ($mid.Processed -eq 1 -and @($mid.Queue).Count -eq 1 -and $mid.Queue[0].Id -eq 'B') 'Pause must preserve the remaining package.'
    }

    Invoke-PolicyTest 'Manual maintenance skips window and idle, keeps safety, and closure updates state between packages' {
        $root = New-PolicyRoot 'manual-maintenance'
        $config = Read-SUConfig
        Set-PolicyWindowExcludingNow -Config $config
        Write-PolicyConfigObject -Root $root -Config $config
        $state = Read-SUState
        $state.lastFullRunDate = Get-SULocalDateText
        $state.nextDiscoveryAtUtc = $null
        $state.queue = @(
            (New-PolicyQueueItem -Id 'Fail.App'),
            (New-PolicyQueueItem -Id 'Ok.App')
        )
        Write-SUState -State $state
        $global:SUPolicyMock = @{
            Calls = (New-Object 'System.Collections.Generic.List[object]')
            SafetyCalls = (New-Object 'System.Collections.Generic.List[bool]')
            UpgradeCalls = 0
        }
        Set-ModuleFunction 'Test-SUSafety' {
            param([object]$Config, [string]$RootPath, [switch]$RequireIdle)
            $global:SUPolicyMock.SafetyCalls.Add([bool]$RequireIdle)
            return [pscustomobject]@{ Ok = $true; Reasons = @(); Snapshot = $null }
        }
        Set-ModuleFunction 'Get-SUUpgradePlan' {
            param([object]$Config, [string]$RootPath)
            $global:SUPolicyMock.UpgradeCalls++
            return [pscustomobject]@{ DiscoverySucceeded = $true; DiscoveryErrorCode = $null; DiscoveryErrorText = $null; All = @(); Eligible = @(); Skipped = @() }
        }
        Set-ModuleFunction 'Invoke-SUPackageUpdate' {
            param([object]$Package, [object]$Config, [switch]$Manual)
            $current = Read-SUState
            $activeId = ''
            if ($null -ne $current.activePackage) { $activeId = [string]$current.activePackage.Id }
            $queueSnapshot = @($current.queue | ForEach-Object { ([string]$_.Id + ':' + [string]$_.Status) })
            $global:SUPolicyMock.Calls.Add([pscustomobject]@{
                Id = [string]$Package.Id; Manual = [bool]$Manual; ActiveId = $activeId; Queue = $queueSnapshot
            })
            $now = Get-SUNowUtcString
            if ([string]$Package.Id -eq 'Fail.App') {
                return [pscustomobject]@{
                    Status = 'failed'; ExitCode = 42; ExitCodeHex = '0x0000002A'
                    ErrorCode = 'winget_failed'; ErrorText = 'simulated failure'
                    FromVersion = $Package.FromVersion; AfterVersion = $null
                    StartedAtUtc = $now; EndedAtUtc = $now; DurationSeconds = 0.1
                    TimedOut = $false; LeavingProcess = $false; ProcessId = 2001
                    UserInterrupted = $false; InterruptReason = $null; SafeCancelRequested = $false
                }
            }
            return [pscustomobject]@{
                Status = 'success'; ExitCode = 0; ExitCodeHex = '0x00000000'
                ErrorCode = $null; ErrorText = ''
                FromVersion = $Package.FromVersion; AfterVersion = $Package.ToVersion
                StartedAtUtc = $now; EndedAtUtc = $now; DurationSeconds = 0.1
                TimedOut = $false; LeavingProcess = $false; ProcessId = 2002
                UserInterrupted = $false; InterruptReason = $null; SafeCancelRequested = $false
            }
        }
        try {
            $result = Invoke-SUMaintenance -Trigger manual -Config $config -RootPath $root
            Assert-True ($result.Outcome -eq 'partial_success') "Expected partial_success, got $($result.Outcome)."
            Assert-True ($result.Processed -eq 2 -and $result.Succeeded -eq 1 -and $result.Failed -eq 1 -and $result.Pending -eq 1) 'Manual maintenance counts are wrong.'
            Assert-True ($global:SUPolicyMock.UpgradeCalls -eq 0) 'Existing queue should not run discovery.'
            Assert-True ($global:SUPolicyMock.SafetyCalls.Count -ge 2) 'Manual maintenance should keep running safety checks.'
            Assert-True (@($global:SUPolicyMock.SafetyCalls | Where-Object { $_ -eq $true }).Count -eq 0) 'Manual maintenance must not require idle.'
            Assert-True ($global:SUPolicyMock.Calls.Count -eq 2) 'Both queued packages should be attempted.'
            Assert-True ($global:SUPolicyMock.Calls[0].Id -eq 'Fail.App' -and $global:SUPolicyMock.Calls[0].ActiveId -eq 'Fail.App') 'Active package was not published before Fail.App.'
            Assert-True ($global:SUPolicyMock.Calls[1].Id -eq 'Ok.App' -and $global:SUPolicyMock.Calls[1].ActiveId -eq 'Ok.App') 'Active package was not published before Ok.App.'
            Assert-True (@($global:SUPolicyMock.Calls[1].Queue) -contains 'Fail.App:failed') 'Closure bug: failed item was not updated in state before next package.'
            $after = Read-SUState
            Assert-True ($null -eq $after.activePackage) 'Active package must be cleared after run.'
            Assert-True (@($after.queue).Count -eq 1 -and $after.queue[0].Id -eq 'Fail.App' -and $after.queue[0].Status -eq 'failed') 'Final queue should keep only failed item.'
            Assert-True ([int]$after.queue[0].AttemptsToday -eq 1) 'Failed item attempt count should be one.'
            Assert-True ($after.phase -eq 'idle' -and @($after.lastPauseReasons).Count -eq 0) 'Successful partial run should end idle without pause reasons.'
        }
        finally {
            Restore-PolicyModuleMocks
        }
    }

    Invoke-PolicyTest 'Elevation mode blocks maintenance with elevation_required without consuming queue or daily quota' {
        $root = New-PolicyRoot 'elevation-maintenance-guard'
        $config = Read-SUConfig
        $config.elevation.enabled = $true
        Write-PolicyConfigObject -Root $root -Config $config
        $today = Get-SULocalDateText
        $state = Read-SUState
        $state.lastFullRunDate = $today
        $state.nextDiscoveryAtUtc = [DateTime]::UtcNow.AddDays(1).ToString('o')
        $state.queue = @((New-PolicyQueueItem 'Keep.Elev'))
        $state.lastPauseReasons = @()
        Write-SUState -State $state

        $originalElevated = Get-ModuleFunctionBody 'Test-SUElevated'
        try {
            Set-ModuleFunction 'Test-SUElevated' { return $false }
            $manual = Invoke-SUMaintenance -Trigger manual -Config $config -RootPath $root
            Assert-True ($manual.Outcome -eq 'blocked' -and $manual.Reason -eq 'elevation_required') "Manual maintenance should be blocked with elevation_required, got $($manual.Outcome)/$($manual.Reason)."
            Assert-True (@($manual.Reasons) -contains 'elevation_required' -and [int]$manual.Pending -eq 1) 'Manual blocked result should report elevation_required and pending queue.'
            $afterManual = Read-SUState
            Assert-True (@($afterManual.queue).Count -eq 1 -and $afterManual.queue[0].Id -eq 'Keep.Elev' -and [int]$afterManual.queue[0].AttemptsToday -eq 0) 'Manual guard must preserve queue items and attempts.'
            Assert-True ([string]$afterManual.lastFullRunDate -eq $today) 'Manual guard must not consume daily full-run quota.'
            Assert-True ($afterManual.phase -eq 'blocked' -and @($afterManual.lastPauseReasons) -contains 'elevation_required') 'Manual guard should persist blocked elevation_required state.'

            $auto = Invoke-SUMaintenance -Trigger automatic -Config $config -RootPath $root
            Assert-True ($auto.Outcome -eq 'blocked' -and $auto.Reason -eq 'elevation_required') "Automatic maintenance should be blocked with elevation_required, got $($auto.Outcome)/$($auto.Reason)."
            $afterAuto = Read-SUState
            Assert-True (@($afterAuto.queue).Count -eq 1 -and $afterAuto.queue[0].Id -eq 'Keep.Elev' -and [int]$afterAuto.queue[0].AttemptsToday -eq 0) 'Automatic guard must preserve queue items and attempts.'
            Assert-True ([string]$afterAuto.lastFullRunDate -eq $today) 'Automatic guard must not clear daily full-run marker.'

            Set-ModuleFunction 'Test-SUElevated' { return $true }
            Set-PolicyWindowExcludingNow -Config $config
            $elevatedRun = Invoke-SUMaintenance -Trigger automatic -Config $config -RootPath $root
            Assert-True ($elevatedRun.Outcome -eq 'paused' -and $elevatedRun.Reason -eq 'outside_window') "Elevated process must pass the guard and reach normal window logic, got $($elevatedRun.Outcome)/$($elevatedRun.Reason)."
        }
        finally {
            Set-ModuleFunction 'Test-SUElevated' $originalElevated
        }
    }

    Invoke-PolicyTest 'Monitor task registration selects Highest only when elevation mode is enabled' {
        $root = New-PolicyRoot 'task-runlevel'
        $scripts = Join-Path $root 'scripts'
        if (-not (Test-Path -LiteralPath $scripts)) { [void](New-Item -ItemType Directory -Path $scripts -Force) }
        [IO.File]::WriteAllText((Join-Path $scripts 'start-hidden.vbs'), "' test launcher")
        $config = Read-SUConfig
        $global:SUPolicyTaskMock = @{ PrincipalRunLevel = $null; Registered = $false; Description = $null; Root = $root }
        $mockNames = @(
            'New-ScheduledTaskAction', 'New-ScheduledTaskTrigger', 'New-ScheduledTaskSettingsSet',
            'New-ScheduledTaskPrincipal', 'Register-ScheduledTask', 'Get-ScheduledTask', 'Get-ScheduledTaskInfo'
        )
        try {
            & $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'New-ScheduledTaskAction' {
                [CmdletBinding()]
                param([string]$Execute, [string]$Argument)
                return [pscustomobject]@{ Execute = $Execute; Arguments = $Argument }
            }
            & $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'New-ScheduledTaskTrigger' {
                [CmdletBinding()]
                param([switch]$AtLogOn, [string]$User, [switch]$Once, [object]$At, [object]$RepetitionInterval)
                return [pscustomobject]@{}
            }
            & $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'New-ScheduledTaskSettingsSet' {
                [CmdletBinding()]
                param(
                    [switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries,
                    [switch]$StartWhenAvailable, [switch]$DontStopOnIdleEnd,
                    [int]$Priority, [object]$ExecutionTimeLimit, [int]$RestartCount,
                    [object]$RestartInterval, [string]$MultipleInstances
                )
                return [pscustomobject]@{ MultipleInstances = $MultipleInstances; Enabled = $true }
            }
            & $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'New-ScheduledTaskPrincipal' {
                [CmdletBinding()]
                param([string]$UserId, [string]$LogonType, [string]$RunLevel)
                $global:SUPolicyTaskMock.PrincipalRunLevel = [string]$RunLevel
                return [pscustomobject]@{ RunLevel = [string]$RunLevel; LogonType = [string]$LogonType }
            }
            & $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'Register-ScheduledTask' {
                [CmdletBinding()]
                param(
                    [string]$TaskName, [string]$TaskPath, [object]$Action, [object[]]$Trigger,
                    [object]$Settings, [object]$Principal, [string]$Description, [switch]$Force
                )
                $global:SUPolicyTaskMock.Registered = $true
                $global:SUPolicyTaskMock.Description = $Description
                return [pscustomobject]@{ TaskName = $TaskName }
            }
            & $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'Get-ScheduledTask' {
                [CmdletBinding()]
                param([string]$TaskName, [string]$TaskPath)
                if (-not [bool]$global:SUPolicyTaskMock.Registered) { return $null }
                $mockRoot = [string]$global:SUPolicyTaskMock.Root
                $mockVbs = Join-Path $mockRoot 'scripts\start-hidden.vbs'
                return [pscustomobject]@{
                    TaskName = $TaskName
                    TaskPath = '\'
                    State = 'Ready'
                    Actions = @([pscustomobject]@{ Execute = (Join-Path $env:SystemRoot 'System32\wscript.exe'); Arguments = "//B //Nologo `"$mockVbs`"" })
                    Principal = [pscustomobject]@{ LogonType = 'Interactive'; RunLevel = [string]$global:SUPolicyTaskMock.PrincipalRunLevel }
                    Settings = [pscustomobject]@{ MultipleInstances = 'IgnoreNew'; Enabled = $true }
                }
            }
            & $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'Get-ScheduledTaskInfo' {
                [CmdletBinding()]
                param([string]$TaskName, [string]$TaskPath)
                return [pscustomobject]@{ LastRunTime = $null; LastTaskResult = $null; NextRunTime = $null; NumberOfMissedRuns = 0 }
            }

            $config.elevation.enabled = $false
            $limitedStatus = Register-SUMonitorTask -RuntimeRoot $root -TaskName 'SU-Policy-Mock-Task' -Config $config -UserId 'TEST\User'
            Assert-True ([string]$global:SUPolicyTaskMock.PrincipalRunLevel -eq 'Limited') 'Limited mode must register principal with RunLevel Limited.'
            Assert-True ([string]$limitedStatus.RunLevel -eq 'Limited') 'Get-SUTaskStatus must return RunLevel Limited.'

            $global:SUPolicyTaskMock.Registered = $false
            $global:SUPolicyTaskMock.PrincipalRunLevel = $null
            $config.elevation.enabled = $true
            $highestStatus = Register-SUMonitorTask -RuntimeRoot $root -TaskName 'SU-Policy-Mock-Task' -Config $config -UserId 'TEST\User'
            Assert-True ([string]$global:SUPolicyTaskMock.PrincipalRunLevel -eq 'Highest') 'Elevation mode must register principal with RunLevel Highest.'
            Assert-True ([string]$highestStatus.RunLevel -eq 'Highest') 'Get-SUTaskStatus must return RunLevel Highest.'
            Assert-True ([string]$global:SUPolicyTaskMock.Description -match 'highest privileges') 'Highest task description should not claim limited rights.'
            Assert-True ((Get-SUMonitorTaskRunLevel -Config (Get-SUDefaultConfig)) -eq 'Limited') 'Default config task run level must stay Limited.'
        }
        finally {
            & $script:Module {
                param($names)
                foreach ($name in $names) { Remove-Item -Path ("function:script:" + $name) -ErrorAction SilentlyContinue }
            } $mockNames
            Remove-Variable -Name SUPolicyTaskMock -Scope Global -ErrorAction SilentlyContinue
        }
    }

    Invoke-PolicyTest 'CLI update and Highest uninstall elevation path is mockable without real UAC' {
        $root = New-PolicyRoot 'cli-elevation'
        $config = Read-SUConfig
        Write-PolicyConfigObject -Root $root -Config $config
        $fakeScript = Join-Path $root 'fake-cli.ps1'
        $fakeText = @(
            'param([string]$Command = "", [Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest = @())'
            'Write-Host ("CHILD-OUT:" + $Command + ":" + ($Rest -join ","))'
            'exit 7'
        ) -join "`r`n"
        [IO.File]::WriteAllText($fakeScript, $fakeText, (New-Object Text.UTF8Encoding($false)))

        $originalElevated = Get-ModuleFunctionBody 'Test-SUElevated'
        $originalStart = Get-ModuleFunctionBody 'Invoke-SUStartProcess'
        $global:SUPolicyElevMock = @{ Calls = New-Object 'System.Collections.Generic.List[object]' }
        try {
            Set-ModuleFunction 'Test-SUElevated' { return $false }
            Set-ModuleFunction 'Invoke-SUStartProcess' {
                param([string]$FilePath, [string]$ArgumentList, [string]$Verb, [switch]$Wait, [switch]$PassThru)
                $global:SUPolicyElevMock.Calls.Add([pscustomobject]@{
                    FilePath = $FilePath; ArgumentList = $ArgumentList; Verb = $Verb; Wait = [bool]$Wait; PassThru = [bool]$PassThru
                })
                return (Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WindowStyle Hidden -Wait -PassThru)
            }
            Assert-True ($null -eq (Invoke-SUCommandElevation -Command 'status' -ScriptPath $fakeScript 4>$null)) 'Read-only command must not request elevation.'
            Assert-True ($null -eq (Invoke-SUCommandElevation -Command 'update' -ScriptPath $fakeScript 4>$null)) 'Elevation disabled must not request elevation.'
            Assert-True ($global:SUPolicyElevMock.Calls.Count -eq 0) 'No elevation process should start when elevation is disabled or command is read-only.'

            $config.elevation.enabled = $true
            Write-PolicyConfigObject -Root $root -Config $config
            $updateCode = Invoke-SUCommandElevation -Command 'update' -Arguments @('x') -ScriptPath $fakeScript 4>$null
            Assert-True ($updateCode -eq 7) "Update elevation should propagate child exit code 7, got $updateCode."
            Assert-True ($global:SUPolicyElevMock.Calls.Count -eq 1) 'Update elevation should start one elevated process.'
            Assert-True ([string]$global:SUPolicyElevMock.Calls[0].Verb -eq 'RunAs' -and [bool]$global:SUPolicyElevMock.Calls[0].Wait -and [bool]$global:SUPolicyElevMock.Calls[0].PassThru) 'Update elevation must use RunAs, Wait and PassThru.'
            Assert-True ([string]$global:SUPolicyElevMock.Calls[0].FilePath -match 'powershell\.exe$') 'Elevation must launch Windows PowerShell.'
            Assert-True ($null -eq $env:SILENTUPDATE_ELEVATED_CHILD) 'Elevated child marker must be restored after launch.'

            $env:SILENTUPDATE_ELEVATED_CHILD = '1'
            try {
                Assert-True ($null -eq (Invoke-SUCommandElevation -Command 'update' -ScriptPath $fakeScript 4>$null)) 'Elevated child must not recursively elevate.'
            }
            finally {
                Remove-Item Env:\SILENTUPDATE_ELEVATED_CHILD -ErrorAction SilentlyContinue
            }

            $metadataPath = Join-Path $root 'install.json'
            [IO.File]::WriteAllText($metadataPath, '{"product":"SilentUpdate","taskName":"No-Such-Elevation-Task","runLevel":"Limited","elevated":false}', (New-Object Text.UTF8Encoding($false)))
            Assert-True (-not (Test-SUUninstallNeedsElevation -Config $config -Metadata (Get-SUInstalledMetadata))) 'Limited metadata must not request elevation for uninstall.'
            $limitedUninstall = Invoke-SUCommandElevation -Command 'uninstall' -ScriptPath $fakeScript 4>$null
            Assert-True ($null -eq $limitedUninstall) 'Uninstall of Limited task must not request elevation.'
            Assert-True ($global:SUPolicyElevMock.Calls.Count -eq 1) 'Limited uninstall should not start an elevated process.'

            [IO.File]::WriteAllText($metadataPath, '{"product":"SilentUpdate","taskName":"No-Such-Elevation-Task","runLevel":"Highest","elevated":true}', (New-Object Text.UTF8Encoding($false)))
            Assert-True (Test-SUUninstallNeedsElevation -Config $config -Metadata (Get-SUInstalledMetadata)) 'Highest metadata must request elevation for uninstall.'
            $highestUninstall = Invoke-SUCommandElevation -Command 'uninstall' -ScriptPath $fakeScript 4>$null
            Assert-True ($highestUninstall -eq 7) "Highest uninstall should elevate and propagate exit code 7, got $highestUninstall."
            Assert-True ($global:SUPolicyElevMock.Calls.Count -eq 2) 'Highest uninstall must start an elevated process.'

            Set-ModuleFunction 'Test-SUElevated' { return $true }
            Assert-True ($null -eq (Invoke-SUCommandElevation -Command 'update' -ScriptPath $fakeScript 4>$null)) 'Already elevated process must not request elevation.'

            Set-ModuleFunction 'Test-SUElevated' { return $false }
            Set-ModuleFunction 'Invoke-SUStartProcess' {
                param([string]$FilePath, [string]$ArgumentList, [string]$Verb, [switch]$Wait, [switch]$PassThru)
                throw (New-Object System.ComponentModel.Win32Exception(1223))
            }
            $cancelCode = Invoke-SUCommandElevation -Command 'update' -ScriptPath $fakeScript 4>$null
            Assert-True ($cancelCode -eq 2) "UAC cancellation should return exit code 2, got $cancelCode."
        }
        finally {
            Set-ModuleFunction 'Test-SUElevated' $originalElevated
            Set-ModuleFunction 'Invoke-SUStartProcess' $originalStart
            Remove-Variable -Name SUPolicyElevMock -Scope Global -ErrorAction SilentlyContinue
            Remove-Item Env:\SILENTUPDATE_ELEVATED_CHILD -ErrorAction SilentlyContinue
        }
    }

    Invoke-PolicyTest 'Daily retry cap exhausted-until-tomorrow uses supplied UTC time' {
        $root = New-PolicyRoot 'retry-next-day'
        $config = Get-SUDefaultConfig
        $config.schedule.retry.maxAttemptsPerDay = 1
        $nowUtc = [DateTime]::new(2026, 1, 5, 12, 0, 0, [DateTimeKind]::Utc)
        $item = New-PolicyQueueItem -Id 'Retry.App' -Status 'failed' -AttemptsToday 1 -AttemptDate '2026-01-05'
        $result = [pscustomobject]@{
            ExitCode = 42; ExitCodeHex = '0x0000002A'; ErrorCode = 'winget_failed'; ErrorText = 'simulated'; DurationSeconds = 0.1
        }
        $updated = Update-SUQueueItemAfterFailure -Item $item -Result $result -Config $config -NowUtc $nowUtc
        $expected = $nowUtc.ToLocalTime().Date.AddDays(1).AddMinutes(5).ToUniversalTime()
        $actual = ConvertTo-SUUtcDate -Value $updated.NextEligibleAtUtc
        Assert-True ($null -ne $actual) 'NextEligibleAtUtc should be a valid timestamp.'
        Assert-True ([math]::Abs(($actual - $expected).TotalSeconds) -lt 1) 'Exhausted retry should cool down until next local day 00:05 based on supplied now.'
        Assert-True ([bool]$updated.ExhaustedToday -eq $true) 'Exhausted flag should be true.'
    }
}
finally {
    try { Restore-PolicyModuleMocks } catch { }
    try { Initialize-SUEnvironment -RootPath $projectRoot } catch { }
    if (Test-Path -LiteralPath $tempBase) {
        $resolvedTemp = [IO.Path]::GetFullPath($tempBase)
        $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        if ($resolvedTemp.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $resolvedTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Host ("Policy tests passed: " + $script:Passed)
