[CmdletBinding()]
param(
    [switch]$KeepTemporary
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
$manifestPath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
$script:PowershellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $script:PowershellPath -PathType Leaf)) {
    $script:PowershellPath = (Get-Command powershell.exe -ErrorAction Stop).Source
}

$script:Passed = 0
$script:Failed = 0
$script:Failures = New-Object 'System.Collections.Generic.List[string]'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$tempBase = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdateCliTests-{0}-{1}" -f $PID, [Guid]::NewGuid().ToString('N'))

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Invoke-Test {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Body
    )
    try {
        & $Body
        $script:Passed++
        Write-Host ("[PASS] " + $Name)
    }
    catch {
        $script:Failed++
        $detail = "{0}: {1}" -f $Name, $_.Exception.Message
        $script:Failures.Add($detail)
        Write-Host ("[FAIL] " + $detail)
    }
}

function Write-JsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [AllowNull()][object]$Object,
        [int]$Depth = 14
    )
    $directory = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path -LiteralPath $directory)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }
    $json = ConvertTo-Json -InputObject $Object -Depth $Depth
    [IO.File]::WriteAllText($Path, $json, $script:Utf8NoBom)
}

function Read-JsonFileForTest {
    param([Parameter(Mandatory = $true)][string]$Path)
    $text = [IO.File]::ReadAllText($Path, $script:Utf8NoBom)
    return (ConvertFrom-Json -InputObject $text)
}

function Read-ControlFileForTest {
    param([Parameter(Mandatory = $true)][string]$Runtime)
    return (Read-JsonFileForTest -Path (Join-Path $Runtime 'control.json'))
}

function Read-RawJsonStringProperty {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Name
    )
    $text = [IO.File]::ReadAllText($Path, $script:Utf8NoBom)
    $match = [regex]::Match($text, '"' + [regex]::Escape($Name) + '"\s*:\s*"([^"]*)"')
    if ($match.Success) { return $match.Groups[1].Value }
    return $null
}

function ConvertTo-TestUtcDate {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTime]) {
        $date = [DateTime]$Value
        if ($date.Kind -eq [DateTimeKind]::Unspecified) {
            return [DateTime]::SpecifyKind($date, [DateTimeKind]::Utc)
        }
        return $date.ToUniversalTime()
    }
    return [DateTimeOffset]::Parse([string]$Value).UtcDateTime
}

function Test-SameInstant {
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right)
    if ($null -eq $Left -and $null -eq $Right) { return $true }
    if ($null -eq $Left -or $null -eq $Right) { return $false }
    $leftDate = ConvertTo-TestUtcDate -Value $Left
    $rightDate = ConvertTo-TestUtcDate -Value $Right
    return ([Math]::Abs(($leftDate - $rightDate).TotalSeconds) -lt 0.01)
}

function New-TestRuntime {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [switch]$MockCheck
    )
    $runtime = Join-Path $tempBase $Name
    [void](New-Item -ItemType Directory -Path (Join-Path $runtime 'modules') -Force)
    [void](New-Item -ItemType Directory -Path (Join-Path $runtime 'scripts') -Force)
    Copy-Item -LiteralPath (Join-Path $projectRoot 'src\SilentUpdate') -Destination (Join-Path $runtime 'modules\SilentUpdate') -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $projectRoot 'resources') -Destination (Join-Path $runtime 'resources') -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $projectRoot 'scripts\silentupdate.ps1') -Destination (Join-Path $runtime 'scripts\silentupdate.ps1') -Force
    Write-JsonFile -Path (Join-Path $runtime 'install.json') -Object ([pscustomobject]@{
        taskName    = ("SilentUpdate-CliTest-{0}-{1}" -f $PID, $Name)
        taskPath    = '\'
        commandPath = $null
        runtimeRoot = $runtime
    })

    if ($MockCheck) {
        $mockScript = @'
function Get-SUUpgradePlan {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath
    )
    if ($env:SILENTUPDATE_TEST_PLAN_MODE -eq 'failure') {
        return [pscustomobject]@{
            DiscoverySucceeded = $false
            DiscoveryErrorCode = 'winget_discovery_failed'
            DiscoveryErrorText = 'mock discovery failure'
            All                = @()
            Eligible           = @()
            Skipped            = @()
        }
    }
    $chineseName = -join ([char[]](0x6D4B, 0x8BD5, 0x5E94, 0x7528))
    $eligible = [pscustomobject]@{
        Name           = $chineseName
        Id             = 'Mock.One'
        Source         = 'winget'
        Version        = '1.0.0'
        Available      = '2.0.0'
        Scope          = 'User'
        InstallerTypes = @('msi')
        SilentSafe     = $true
        Eligible       = $true
        Status         = 'eligible'
        ReasonCode     = $null
        Reason         = $null
    }
    $skipped = [pscustomobject]@{
        Name           = 'Mock Two'
        Id             = 'Mock.Two'
        Source         = 'winget'
        Version        = '1.0.0'
        Available      = '2.0.0'
        Scope          = 'Machine'
        InstallerTypes = @('exe')
        SilentSafe     = $false
        Eligible       = $false
        Status         = 'skipped'
        ReasonCode     = 'scope_machine'
        Reason         = 'mock skipped'
    }
    return [pscustomobject]@{
        DiscoverySucceeded = $true
        DiscoveryErrorCode = $null
        DiscoveryErrorText = $null
        All                = @($eligible, $skipped)
        Eligible           = @($eligible)
        Skipped            = @($skipped)
    }
}
'@
        $mockTarget = Join-Path $runtime 'modules\SilentUpdate\Private\Winget.ps1'
        [IO.File]::AppendAllText($mockTarget, "`r`n" + $mockScript + "`r`n", $script:Utf8NoBom)
    }
    return $runtime
}

function New-UpdateRuntime {
    param([Parameter(Mandatory = $true)][string]$Name)
    $runtime = New-TestRuntime -Name $Name
    $mockScript = @'
function Get-SUUpgradePlan {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$RootPath
    )
    $mode = [string]$env:SILENTUPDATE_TEST_PLAN_MODE
    if ([string]::IsNullOrWhiteSpace($mode)) { $mode = 'selection' }
    if ($env:SILENTUPDATE_TEST_TRACE) {
        Add-Content -LiteralPath $env:SILENTUPDATE_TEST_TRACE -Value ("plan|" + $mode) -Encoding ASCII
    }
    if ($mode -eq 'failure') {
        return [pscustomobject]@{
            DiscoverySucceeded = $false
            DiscoveryErrorCode = 'winget_discovery_failed'
            DiscoveryErrorText = 'mock discovery failure'
            All                = @()
            Eligible           = @()
            Skipped            = @()
        }
    }
    if ($mode -eq 'empty') {
        return [pscustomobject]@{
            DiscoverySucceeded = $true; DiscoveryErrorCode = $null; DiscoveryErrorText = $null
            All = @(); Eligible = @(); Skipped = @()
        }
    }
    if ($mode -eq 'dedupe') {
        $good = [pscustomobject]@{ Name = 'Good App'; Id = 'Good.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $dupOne = [pscustomobject]@{ Name = 'Same App'; Id = 'Same.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $dupTwo = [pscustomobject]@{ Name = 'Same App'; Id = 'Same.App'; Source = 'msstore'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msix'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $skipped = [pscustomobject]@{ Name = 'Skipped App'; Id = 'Skipped.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'Machine'; InstallerTypes = @('exe'); SilentSafe = $false; Eligible = $false; Status = 'skipped'; ReasonCode = 'scope_machine'; Reason = 'mock scope machine' }
        return [pscustomobject]@{
            DiscoverySucceeded = $true; DiscoveryErrorCode = $null; DiscoveryErrorText = $null
            All = @($good, $dupOne, $dupTwo, $skipped)
            Eligible = @($good, $dupOne, $dupTwo)
            Skipped = @($skipped)
        }
    }
    if ($mode -eq 'skipped_only') {
        $skipped = [pscustomobject]@{ Name = 'Skipped App'; Id = 'Skipped.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'Machine'; InstallerTypes = @('exe'); SilentSafe = $false; Eligible = $false; Status = 'skipped'; ReasonCode = 'scope_machine'; Reason = 'mock scope machine' }
        return [pscustomobject]@{
            DiscoverySucceeded = $true; DiscoveryErrorCode = $null; DiscoveryErrorText = $null
            All = @($skipped); Eligible = @(); Skipped = @($skipped)
        }
    }
    if ($mode -eq 'fullmix') {
        $ok = [pscustomobject]@{ Name = 'Good App'; Id = 'Good.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $fail = [pscustomobject]@{ Name = 'Fail App'; Id = 'Fail.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        return [pscustomobject]@{
            DiscoverySucceeded = $true; DiscoveryErrorCode = $null; DiscoveryErrorText = $null
            All = @($ok, $fail); Eligible = @($ok, $fail); Skipped = @()
        }
    }
    if ($mode -eq 'partial') {
        $good = [pscustomobject]@{ Name = 'Good App'; Id = 'Good.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $same = [pscustomobject]@{ Name = 'Same App'; Id = 'Same.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $leak = [pscustomobject]@{ Name = 'Leak App'; Id = 'Leak.App'; Source = 'msstore'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msix'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $skipped = [pscustomobject]@{ Name = 'Policy App'; Id = 'Policy.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'Machine'; InstallerTypes = @('exe'); SilentSafe = $false; Eligible = $false; Status = 'skipped'; ReasonCode = 'scope_machine'; Reason = 'mock scope machine' }
        return [pscustomobject]@{
            DiscoverySucceeded = $true; DiscoveryErrorCode = $null; DiscoveryErrorText = 'msstore:timeout'
            All = @($good, $same, $leak, $skipped)
            Eligible = @($good, $same, $leak)
            Skipped = @($skipped)
        }
    }
    if ($mode -eq 'agreement') {
        $vendor = [pscustomobject]@{ Name = 'Vendor App'; Id = 'Vendor.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $legacy = [pscustomobject]@{ Name = 'Legacy App'; Id = 'LegacyApp'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $noDot = [pscustomobject]@{ Name = 'No Dot App'; Id = 'NoDotApp'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $noSource = [pscustomobject]@{ Name = 'Missing Source'; Id = 'Missing.Source'; Source = ''; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $dupOne = [pscustomobject]@{ Name = 'Dup App'; Id = 'Dup.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $dupTwo = [pscustomobject]@{ Name = 'Dup App'; Id = 'Dup.App'; Source = 'msstore'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msix'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        $same = [pscustomobject]@{ Name = 'Same App'; Id = 'Same.App'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
        return [pscustomobject]@{
            DiscoverySucceeded = $true; DiscoveryErrorCode = $null; DiscoveryErrorText = 'msstore:agreement_required'
            All = @($vendor, $legacy, $noDot, $noSource, $dupOne, $dupTwo, $same)
            Eligible = @($vendor, $legacy, $noDot, $noSource, $dupOne, $dupTwo, $same)
            Skipped = @()
        }
    }
    $one = [pscustomobject]@{ Name = 'Mock One'; Id = 'Mock.One'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
    $two = [pscustomobject]@{ Name = 'Mock Two'; Id = 'Mock.Two'; Source = 'winget'; Version = '1.0'; Available = '3.0'; Scope = 'User'; InstallerTypes = @('exe'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
    $fail = [pscustomobject]@{ Name = 'Mock Fail'; Id = 'Mock.Fail'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
    $dupOne = [pscustomobject]@{ Name = 'Mock Dup'; Id = 'Mock.Dup'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
    $dupTwo = [pscustomobject]@{ Name = 'Mock Dup'; Id = 'Mock.Dup'; Source = 'msstore'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msix'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
    $machineEligible = [pscustomobject]@{ Name = 'Mock Machine'; Id = 'Mock.MachineEligible'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'Machine'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
    $unsafe = [pscustomobject]@{ Name = 'Mock Unsafe'; Id = 'Mock.UnsafeFlag'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('exe'); SilentSafe = $false; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
    $excluded = [pscustomobject]@{ Name = 'Mock Redist'; Id = 'Microsoft.VCRedist.2015+.arm64'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'User'; InstallerTypes = @('msi'); SilentSafe = $true; Eligible = $true; Status = 'eligible'; ReasonCode = $null; Reason = $null }
    $skipped = [pscustomobject]@{ Name = 'Mock Skipped'; Id = 'Mock.SkippedMachine'; Source = 'winget'; Version = '1.0'; Available = '2.0'; Scope = 'Machine'; InstallerTypes = @('exe'); SilentSafe = $false; Eligible = $false; Status = 'skipped'; ReasonCode = 'scope_machine'; Reason = 'mock scope machine' }
    return [pscustomobject]@{
        DiscoverySucceeded = $true; DiscoveryErrorCode = $null; DiscoveryErrorText = $null
        All = @($one, $two, $fail, $dupOne, $dupTwo, $machineEligible, $unsafe, $excluded, $skipped)
        Eligible = @($one, $two, $fail, $dupOne, $dupTwo, $machineEligible, $unsafe, $excluded)
        Skipped = @($skipped)
    }
}
function Test-SUSafety {
    param([object]$Config, [string]$RootPath, [switch]$RequireIdle)
    if ($env:SILENTUPDATE_TEST_TRACE) {
        Add-Content -LiteralPath $env:SILENTUPDATE_TEST_TRACE -Value ("safety|" + [bool]$RequireIdle) -Encoding ASCII
    }
    if ($env:SILENTUPDATE_TEST_SAFETY_MODE -eq 'blocked') {
        return [pscustomobject]@{ Ok = $false; Reasons = @('cpu_high'); Snapshot = $null }
    }
    if ($env:SILENTUPDATE_TEST_SAFETY_MODE -eq 'blocked_multi') {
        return [pscustomobject]@{ Ok = $false; Reasons = @('cpu_high', 'installer_conflict'); Snapshot = $null }
    }
    return [pscustomobject]@{ Ok = $true; Reasons = @(); Snapshot = $null }
}
function Test-SUElevated {
    return ($env:SILENTUPDATE_TEST_ELEVATED -eq '1')
}
function Invoke-SUPackageUpdate {
    param([Parameter(Mandatory = $true)][object]$Package, [Parameter(Mandatory = $true)][object]$Config, [switch]$Manual)
    $now = Get-SUNowUtcString
    if ($env:SILENTUPDATE_TEST_TRACE) {
        $line = "install|{0}|{1}|{2}|{3}|{4}|{5}|{6}" -f $Package.Id, $Package.Source, $Package.Scope, $Package.FromVersion, $Package.ToVersion, [bool]$Manual, (@($Package.InstallerTypes) -join ',')
        Add-Content -LiteralPath $env:SILENTUPDATE_TEST_TRACE -Value $line -Encoding ASCII
    }
    if ($env:SILENTUPDATE_TEST_ABORT_ID -eq [string]$Package.Id) {
        [Environment]::Exit(99)
    }
    $failIds = @()
    if ($env:SILENTUPDATE_TEST_FAIL_IDS) { $failIds = @($env:SILENTUPDATE_TEST_FAIL_IDS -split ',') }
    if ($failIds -contains [string]$Package.Id) {
        return [pscustomobject]@{
            Status = 'failed'; ExitCode = 42; ExitCodeHex = '0x0000002A'
            ErrorCode = 'winget_failed'; ErrorText = 'mock package failure'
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
'@
        $mockTarget = Join-Path $runtime 'modules\SilentUpdate\Private\Winget.ps1'
        [IO.File]::AppendAllText($mockTarget, "`r`n" + $mockScript + "`r`n", $script:Utf8NoBom)
    return $runtime
}

function Get-TraceLines {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    return @([IO.File]::ReadAllLines($Path) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

function New-CliQueueItem {
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [string]$Name = 'Queue App',
        [string]$Source = 'winget',
        [string]$Scope = 'User',
        [string]$Status = 'pending',
        [int]$AttemptsToday = 0,
        [string]$AttemptDate = $null,
        [int]$TotalAttempts = 0,
        [string]$NextEligibleAtUtc = $null,
        [string]$LastErrorText = $null
    )
    return [pscustomobject]@{
        Id = $Id; Name = $Name; Source = $Source; FromVersion = '1.0'; ToVersion = '2.0'
        Scope = $Scope; InstallerTypes = @('msi'); Status = $Status; AttemptsToday = $AttemptsToday
        AttemptDate = $AttemptDate; TotalAttempts = $TotalAttempts; NextEligibleAtUtc = $NextEligibleAtUtc
        LastAttemptAtUtc = $null; LastExitCode = $null; LastExitCodeHex = $null
        LastErrorCode = $null; LastErrorText = $LastErrorText; LastDurationSeconds = $null
    }
}

function ConvertTo-CliArgument {
    param([string]$Value)
    if ($Value -notmatch '[\s"]') { return $Value }
    return '"' + ($Value -replace '"', '\"') + '"'
}

function Invoke-Cli {
    param(
        [Parameter(Mandatory = $true)][string]$Runtime,
        [string[]]$Arguments = @(),
        [hashtable]$ExtraEnvironment = @{},
        [string]$PathValue = $null
    )
    $cli = Join-Path $Runtime 'scripts\silentupdate.ps1'
    $parts = New-Object 'System.Collections.Generic.List[string]'
    $parts.Add('-NoLogo')
    $parts.Add('-NoProfile')
    $parts.Add('-NonInteractive')
    $parts.Add('-ExecutionPolicy')
    $parts.Add('Bypass')
    $parts.Add('-File')
    $parts.Add('"' + $cli + '"')
    foreach ($argument in @($Arguments)) {
        if ($null -ne $argument) {
            $parts.Add((ConvertTo-CliArgument -Value ([string]$argument)))
        }
    }

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $script:PowershellPath
    $startInfo.Arguments = ($parts -join ' ')
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.WorkingDirectory = $Runtime
    $startInfo.StandardOutputEncoding = $script:Utf8NoBom
    $startInfo.StandardErrorEncoding = $script:Utf8NoBom
    $startInfo.EnvironmentVariables['SILENTUPDATE_UTF8'] = '1'
    if ($null -ne $PathValue) {
        $startInfo.EnvironmentVariables['PATH'] = $PathValue
    }
    foreach ($key in @($ExtraEnvironment.Keys)) {
        $startInfo.EnvironmentVariables[[string]$key] = [string]$ExtraEnvironment[$key]
    }

    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        $exitCode = $process.ExitCode
    }
    finally {
        $process.Dispose()
    }
    return [pscustomobject]@{ ExitCode = $exitCode; StdOut = $stdout; StdErr = $stderr }
}

function ConvertFrom-BareJson {
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory = $true)][string]$Label
    )
    $trimmed = if ($null -eq $Text) { '' } else { $Text.Trim() }
    Assert-True ($trimmed.Length -gt 0) "$Label returned empty output."
    Assert-True ($trimmed.StartsWith('{') -or $trimmed.StartsWith('[')) "$Label output is not bare JSON: [$trimmed]"
    try {
        return (ConvertFrom-Json -InputObject $trimmed)
    }
    catch {
        throw "$Label returned invalid JSON: $($_.Exception.Message); output=[$trimmed]"
    }
}

function Get-MessageText {
    param(
        [Parameter(Mandatory = $true)][object]$Messages,
        [Parameter(Mandatory = $true)][string]$Key
    )
    $property = $Messages.PSObject.Properties[$Key]
    if ($null -eq $property) { return $null }
    return [string]$property.Value
}

try {
    [void](New-Item -ItemType Directory -Path $tempBase -Force)
    $runtime = New-TestRuntime -Name 'runtime'
    $mockRuntime = New-TestRuntime -Name 'mock-runtime' -MockCheck

    Import-Module -Name $manifestPath -Force
    Initialize-SUEnvironment -RootPath $runtime

    $messagesPath = Join-Path $runtime 'resources\messages.json'
    $messagesText = [IO.File]::ReadAllText($messagesPath, $script:Utf8NoBom)
    $messages = ConvertFrom-Json -InputObject $messagesText
    $manifest = Import-PowerShellDataFile -Path $manifestPath
    $expectedVersion = [string]$manifest.ModuleVersion

    Invoke-Test 'help, version and UTF-8 Chinese output' {
        $help = Invoke-Cli -Runtime $runtime -Arguments @('help')
        Assert-True ($help.ExitCode -eq 0) "help failed with $($help.ExitCode): $($help.StdErr)"
        $expectedHelp = Get-MessageText -Messages $messages -Key 'help.text'
        Assert-True ($help.StdOut.Trim() -eq $expectedHelp.Trim()) 'Help output does not match messages.json help.text under UTF-8.'
        Assert-True ($expectedHelp.Contains('--minutes')) 'Help text is missing pause --minutes.'
        Assert-True ($expectedHelp.Contains('--json')) 'Help text is missing --json.'
        Assert-True ($expectedHelp.Contains('queue')) 'Help text is missing queue.'

        $versionTemplate = Get-MessageText -Messages $messages -Key 'version.text'
        $expectedVersionText = ($versionTemplate -f $expectedVersion).Trim()
        $version = Invoke-Cli -Runtime $runtime -Arguments @('version')
        Assert-True ($version.ExitCode -eq 0) "version failed with $($version.ExitCode)."
        Assert-True ($version.StdOut.Trim() -eq $expectedVersionText) "version mismatch: [$($version.StdOut.Trim())] expected [$expectedVersionText]."
        $versionFlag = Invoke-Cli -Runtime $runtime -Arguments @('--version')
        Assert-True ($versionFlag.ExitCode -eq 0 -and $versionFlag.StdOut.Trim() -eq $expectedVersionText) '--version mismatch.'
    }

    Invoke-Test 'messages.json covers verification and downgrade reason codes' {
        $reasonCodes = @(
            'architecture_mismatch', 'id_mismatch', 'publisher_mismatch', 'publisher_missing',
            'signature_unverified', 'source_not_allowed', 'store_product_id_mismatch',
            'store_signature_unverified', 'version_mismatch', 'version_unverified',
            'downgrade_blocked', 'version_downgrade', 'version_unparseable',
            'version_unverified_stale_arp', 'needs_manual_review', 'unknown_id',
            'source_mismatch', 'source_unverified', 'ambiguous_source', 'ambiguous_candidate'
        )
        foreach ($code in $reasonCodes) {
            $text = Get-MessageText -Messages $messages -Key ("reason." + $code)
            Assert-True (-not [string]::IsNullOrWhiteSpace($text)) ("Missing Chinese reason text for reason." + $code)
            Assert-True ($text.Trim() -ne $code) ("Reason text for reason." + $code + " should not fall back to raw code.")
        }
    }

    Invoke-Test 'pause without minutes is indefinite and pause --minutes writes ISO UTC deadline' {
        $indefinite = Invoke-Cli -Runtime $runtime -Arguments @('pause')
        Assert-True ($indefinite.ExitCode -eq 0) "pause failed with $($indefinite.ExitCode): $($indefinite.StdErr)"
        $control = Read-ControlFileForTest -Runtime $runtime
        Assert-True ([bool]$control.manualPaused) 'pause did not set manualPaused.'
        Assert-True ($null -eq $control.pauseUntilUtc) 'Indefinite pause should leave pauseUntilUtc empty.'
        Assert-True ([string]$control.pauseReason -eq 'manual') 'pauseReason should be manual.'
        Assert-True ($null -ne [DateTimeOffset]::Parse([string]$control.pausedAtUtc)) 'pausedAtUtc is not parseable.'

        $timed = Invoke-Cli -Runtime $runtime -Arguments @('pause', '--minutes', '30')
        Assert-True ($timed.ExitCode -eq 0) "pause --minutes 30 failed with $($timed.ExitCode): $($timed.StdErr)"
        $control = Read-ControlFileForTest -Runtime $runtime
        Assert-True ([bool]$control.manualPaused) 'Timed pause did not set manualPaused.'
        $rawUntil = Read-RawJsonStringProperty -Path (Join-Path $runtime 'control.json') -Name 'pauseUntilUtc'
        Assert-True ($null -ne $rawUntil -and $rawUntil -match '^\d{4}-\d{2}-\d{2}T.*Z$') "pauseUntilUtc is not ISO UTC: [$rawUntil]"
        $deltaMinutes = ([DateTimeOffset]::Parse($rawUntil).UtcDateTime - [DateTime]::UtcNow).TotalMinutes
        Assert-True ($deltaMinutes -gt 28.5 -and $deltaMinutes -lt 31.0) "pauseUntilUtc is not about 30 minutes ahead: $deltaMinutes"

        $inline = Invoke-Cli -Runtime $runtime -Arguments @('pause', '--minutes=5')
        Assert-True ($inline.ExitCode -eq 0) "pause --minutes=5 failed with $($inline.ExitCode): $($inline.StdErr)"
        $control = Read-ControlFileForTest -Runtime $runtime
        $inlineUntil = Read-RawJsonStringProperty -Path (Join-Path $runtime 'control.json') -Name 'pauseUntilUtc'
        Assert-True ($null -ne $inlineUntil -and $inlineUntil -match '^\d{4}-\d{2}-\d{2}T.*Z$') "pause --minutes=5 deadline is not ISO UTC: [$inlineUntil]"
        $deltaMinutes = ([DateTimeOffset]::Parse($inlineUntil).UtcDateTime - [DateTime]::UtcNow).TotalMinutes
        Assert-True ($deltaMinutes -gt 3.5 -and $deltaMinutes -lt 6.0) "pause --minutes=5 deadline is wrong: $deltaMinutes"

        $again = Invoke-Cli -Runtime $runtime -Arguments @('pause')
        Assert-True ($again.ExitCode -eq 0) 'Infinite pause after timed pause failed.'
        $control = Read-ControlFileForTest -Runtime $runtime
        Assert-True ($null -eq $control.pauseUntilUtc) 'Infinite pause should clear a previous deadline.'
    }

    Invoke-Test 'pause rejects invalid minutes and unknown options' {
        $seed = Invoke-Cli -Runtime $runtime -Arguments @('pause', '--minutes', '15')
        Assert-True ($seed.ExitCode -eq 0) 'Seed pause failed.'
        $before = Read-ControlFileForTest -Runtime $runtime
        $invalidCases = @(
            @('pause', '--minutes', '0'),
            @('pause', '--minutes', '10081'),
            @('pause', '--minutes', 'abc'),
            @('pause', '--minutes'),
            @('pause', '--bogus')
        )
        foreach ($case in $invalidCases) {
            $result = Invoke-Cli -Runtime $runtime -Arguments $case
            Assert-True ($result.ExitCode -ne 0) "Expected non-zero exit for: $($case -join ' ')"
            $after = Read-ControlFileForTest -Runtime $runtime
            Assert-True ([string]$after.pauseUntilUtc -eq [string]$before.pauseUntilUtc) "Invalid pause changed control: $($case -join ' ')"
        }
    }

    Invoke-Test 'resume clears deadline without cancelling stopRequested' {
        $stopDate = [DateTime]::UtcNow.AddMinutes(-3)
        $stopAt = $stopDate.ToString('o')
        $pauseUntil = [DateTime]::UtcNow.AddMinutes(25).ToString('o')
        Write-JsonFile -Path (Join-Path $runtime 'control.json') -Object ([pscustomobject]@{
            schemaVersion      = 1
            manualPaused       = $true
            pausedAtUtc        = [DateTime]::UtcNow.AddMinutes(-5).ToString('o')
            pauseUntilUtc      = $pauseUntil
            pauseReason        = 'manual'
            stopRequested      = $true
            stopRequestedAtUtc = $stopAt
            updatedAtUtc       = $null
        })
        $resume = Invoke-Cli -Runtime $runtime -Arguments @('resume')
        Assert-True ($resume.ExitCode -eq 0) "resume failed with $($resume.ExitCode): $($resume.StdErr)"
        $control = Read-ControlFileForTest -Runtime $runtime
        Assert-True (-not [bool]$control.manualPaused) 'resume did not clear manualPaused.'
        Assert-True ($null -eq $control.pauseUntilUtc) 'resume did not clear pauseUntilUtc.'
        Assert-True ($null -eq $control.pausedAtUtc) 'resume did not clear pausedAtUtc.'
        Assert-True ($null -eq $control.pauseReason) 'resume did not clear pauseReason.'
        Assert-True ([bool]$control.stopRequested) 'resume must not cancel stopRequested.'
        Assert-True (Test-SameInstant -Left $control.stopRequestedAtUtc -Right $stopDate) 'resume must not clear stopRequestedAtUtc.'
        # Clear the stop flag for later CLI tests.
        Write-JsonFile -Path (Join-Path $runtime 'control.json') -Object ([pscustomobject]@{
            schemaVersion = 1; manualPaused = $false; pausedAtUtc = $null; pauseUntilUtc = $null
            pauseReason = $null; stopRequested = $false; stopRequestedAtUtc = $null; updatedAtUtc = $null
        })
    }

    Invoke-Test 'Read-SUControl returns effective manualPaused and expires timed pause' {
        Initialize-SUEnvironment -RootPath $runtime
        $controlPath = Join-Path $runtime 'control.json'
        $futureDate = [DateTime]::UtcNow.AddMinutes(10)
        $future = $futureDate.ToString('o')
        Write-JsonFile -Path $controlPath -Object ([pscustomobject]@{
            schemaVersion = 1; manualPaused = $true; pausedAtUtc = [DateTime]::UtcNow.ToString('o')
            pauseUntilUtc = $future; pauseReason = 'manual'; stopRequested = $false; stopRequestedAtUtc = $null; updatedAtUtc = $null
        })
        $notYet = Read-SUControl
        Assert-True ([bool]$notYet.manualPaused) 'Future deadline should remain paused.'
        Assert-True (Test-SameInstant -Left $notYet.pauseUntilUtc -Right $futureDate) 'Future deadline was unexpectedly changed.'

        $stopDate = [DateTime]::UtcNow.AddMinutes(-1)
        $stopAt = $stopDate.ToString('o')
        Write-JsonFile -Path $controlPath -Object ([pscustomobject]@{
            schemaVersion = 1; manualPaused = $true; pausedAtUtc = [DateTime]::UtcNow.AddHours(-2).ToString('o')
            pauseUntilUtc = [DateTime]::UtcNow.AddMinutes(-2).ToString('o'); pauseReason = 'manual'
            stopRequested = $true; stopRequestedAtUtc = $stopAt; updatedAtUtc = $null
        })
        $expired = Read-SUControl
        Assert-True (-not [bool]$expired.manualPaused) 'Expired timed pause did not auto-resume.'
        Assert-True ($null -eq $expired.pauseUntilUtc) 'Expired pause did not clear pauseUntilUtc.'
        Assert-True ($null -eq $expired.pausedAtUtc) 'Expired pause did not clear pausedAtUtc.'
        Assert-True ($null -eq $expired.pauseReason) 'Expired pause did not clear pauseReason.'
        Assert-True ([bool]$expired.stopRequested) 'Auto-resume must not cancel stopRequested.'
        Assert-True (Test-SameInstant -Left $expired.stopRequestedAtUtc -Right $stopDate) 'Auto-resume must not clear stopRequestedAtUtc.'
        $persisted = Read-ControlFileForTest -Runtime $runtime
        Assert-True (-not [bool]$persisted.manualPaused) 'Auto-resume was not persisted to control.json.'
        Assert-True ($null -eq $persisted.pauseUntilUtc) 'Persisted auto-resume did not clear pauseUntilUtc.'

        Write-JsonFile -Path $controlPath -Object ([pscustomobject]@{
            schemaVersion = 1; manualPaused = $true; pausedAtUtc = [DateTime]::UtcNow.AddHours(-2).ToString('o')
            pauseUntilUtc = [DateTime]::UtcNow.AddMinutes(-2).ToString('o'); pauseReason = 'manual'
            stopRequested = $false; stopRequestedAtUtc = $null; updatedAtUtc = $null
        })
        $statusResult = Invoke-Cli -Runtime $runtime -Arguments @('status', '--json')
        Assert-True ($statusResult.ExitCode -eq 0) "status --json failed with $($statusResult.ExitCode)."
        $statusObject = ConvertFrom-BareJson -Text $statusResult.StdOut -Label 'status --json'
        Assert-True (-not [bool]$statusObject.control.manualPaused) 'status --json did not expose effective manualPaused.'
        Assert-True ($null -eq $statusObject.control.pauseUntilUtc) 'status --json did not expose cleared pauseUntilUtc.'
    }

    Invoke-Test 'status JSON exposes state, control, configError and idleSeconds' {
        $result = Invoke-Cli -Runtime $runtime -Arguments @('status', '--json')
        Assert-True ($result.ExitCode -eq 0) "status --json failed with $($result.ExitCode): $($result.StdErr)"
        $status = ConvertFrom-BareJson -Text $result.StdOut -Label 'status --json'
        foreach ($name in @('state', 'control', 'config', 'configError', 'idleSeconds', 'power', 'task', 'metadata', 'version', 'monitorRunning', 'generatedAtUtc')) {
            Assert-True ($null -ne $status.PSObject.Properties[$name]) "status --json missing property: $name"
        }
        Assert-True ($null -eq $status.configError) "status configError is not empty: $($status.configError)"
        Assert-True ($status.state.phase -is [string] -and -not [string]::IsNullOrWhiteSpace([string]$status.state.phase)) 'status state.phase is invalid.'
        Assert-True (-not [bool]$status.control.manualPaused) 'status control.manualPaused should be false.'
        Assert-True ($null -eq $status.idleSeconds -or [double]$status.idleSeconds -ge 0) 'status idleSeconds is invalid.'
        Assert-True ([string]$status.version -eq $expectedVersion) "status version mismatch: $($status.version)"

        $human = Invoke-Cli -Runtime $runtime -Arguments @('status')
        Assert-True ($human.ExitCode -eq 0) "status failed with $($human.ExitCode): $($human.StdErr)"
        $statusTitle = Get-MessageText -Messages $messages -Key 'status.title'
        Assert-True ($human.StdOut.Contains($statusTitle)) 'Human status output is missing the localized title.'
    }

    Invoke-Test 'config JSON is bare config and invalid config returns parseable error' {
        $result = Invoke-Cli -Runtime $runtime -Arguments @('config', '--json')
        Assert-True ($result.ExitCode -eq 0) "config --json failed with $($result.ExitCode): $($result.StdErr)"
        $config = ConvertFrom-BareJson -Text $result.StdOut -Label 'config --json'
        Assert-True ([int]$config.schemaVersion -eq 1) 'config --json schemaVersion mismatch.'
        Assert-True ($null -ne $config.monitor -and [int]$config.monitor.idleThresholdMinutes -eq 30) 'config --json missing monitor defaults.'
        $human = Invoke-Cli -Runtime $runtime -Arguments @('config')
        Assert-True ($human.ExitCode -eq 0) 'config human output failed.'
        Assert-True ($human.StdOut.Contains('config.json')) 'config human output is missing the config path.'

        $configPath = Join-Path $runtime 'config.json'
        [IO.File]::WriteAllText($configPath, '{"schemaVersion":1,"monitor":{"intervalSeconds":0}}', $script:Utf8NoBom)
        try {
            $bad = Invoke-Cli -Runtime $runtime -Arguments @('config', '--json')
            Assert-True ($bad.ExitCode -ne 0) 'Invalid config --json should return non-zero.'
            $badObject = ConvertFrom-BareJson -Text $bad.StdOut -Label 'config --json (invalid)'
            Assert-True ($null -ne $badObject.PSObject.Properties['error']) 'Invalid config --json should return an error object.'
            $degraded = Invoke-Cli -Runtime $runtime -Arguments @('status', '--json')
            Assert-True ($degraded.ExitCode -eq 0) 'status --json should still succeed with an invalid config.'
            $degradedObject = ConvertFrom-BareJson -Text $degraded.StdOut -Label 'status --json (invalid config)'
            Assert-True ($null -ne $degradedObject.configError -and -not [string]::IsNullOrWhiteSpace([string]$degradedObject.configError)) 'status --json did not report configError.'
            Assert-True ($null -eq $degradedObject.config) 'status --json config should be null when config is invalid.'
        }
        finally {
            if (Test-Path -LiteralPath $configPath) { Remove-Item -LiteralPath $configPath -Force }
        }
    }

    Invoke-Test 'queue is human readable and queue --json preserves arrays' {
        $chineseName = -join ([char[]](0x6D4B, 0x8BD5, 0x5E94, 0x7528))
        $now = [DateTime]::UtcNow.ToString('o')
        $pendingItem = [pscustomobject]@{
            Id = 'App.One'; Name = $chineseName; Source = 'winget'; FromVersion = '1.0'; ToVersion = '2.0'
            Scope = 'User'; InstallerTypes = @('msi'); Status = 'pending'; AttemptsToday = 0
            AttemptDate = $null; TotalAttempts = 0; NextEligibleAtUtc = $now
        }
        $failedItem = [pscustomobject]@{
            Id = 'App.Two'; Name = 'Two'; Source = 'winget'; FromVersion = '3.0'; ToVersion = '4.0'
            Scope = 'User'; InstallerTypes = @('exe'); Status = 'failed'; AttemptsToday = 1
            AttemptDate = $null; TotalAttempts = 2; NextEligibleAtUtc = $now
            LastErrorText = 'mock error detail'
        }
        $state = [pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = $now; phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($pendingItem, $failedItem)
        }
        Write-JsonFile -Path (Join-Path $runtime 'state.json') -Object $state

        $human = Invoke-Cli -Runtime $runtime -Arguments @('queue')
        Assert-True ($human.ExitCode -eq 0) "queue failed with $($human.ExitCode): $($human.StdErr)"
        Assert-True ($human.StdOut.Contains($chineseName)) 'queue human output lost the Chinese package name.'
        Assert-True ($human.StdOut.Contains('App.One') -and $human.StdOut.Contains('App.Two')) 'queue human output is missing package ids.'
        Assert-True ($human.StdOut.Contains('mock error detail')) 'queue human output is missing failure detail.'

        $jsonResult = Invoke-Cli -Runtime $runtime -Arguments @('queue', '--json')
        Assert-True ($jsonResult.ExitCode -eq 0) "queue --json failed with $($jsonResult.ExitCode)."
        $trimmed = $jsonResult.StdOut.Trim()
        Assert-True ($trimmed.StartsWith('[') -and $trimmed.EndsWith(']')) 'queue --json should output a JSON array.'
        $items = @(ConvertFrom-BareJson -Text $jsonResult.StdOut -Label 'queue --json')
        Assert-True ($items.Count -eq 2) "queue --json expected 2 items, got $($items.Count)."
        Assert-True ([string]$items[0].Name -eq $chineseName) 'queue --json lost the Chinese package name.'
        Assert-True ([string]$items[1].Status -eq 'failed') 'queue --json did not preserve item fields.'

        $state.queue = @($pendingItem)
        Write-JsonFile -Path (Join-Path $runtime 'state.json') -Object $state
        $singleResult = Invoke-Cli -Runtime $runtime -Arguments @('queue', '--json')
        Assert-True ($singleResult.ExitCode -eq 0) 'queue --json single item failed.'
        $singleTrimmed = $singleResult.StdOut.Trim()
        Assert-True ($singleTrimmed.StartsWith('[') -and $singleTrimmed.EndsWith(']')) 'queue --json collapsed a single-item array.'
        $singleItems = @(ConvertFrom-BareJson -Text $singleResult.StdOut -Label 'queue --json (single)')
        Assert-True ($singleItems.Count -eq 1) 'queue --json single item count mismatch.'
    }

    Invoke-Test 'history filters by status and count with parseable JSON' {
        $statuses = @('success', 'failed', 'skipped', 'success', 'failed', 'skipped')
        $entries = New-Object 'System.Collections.Generic.List[object]'
        for ($i = 0; $i -lt $statuses.Count; $i++) {
            $index = $i + 1
            $entries.Add([pscustomobject]@{
                TimestampUtc = [DateTime]::UtcNow.AddMinutes(-10 + $index).ToString('o')
                RunId        = 'run'
                Trigger      = 'test'
                PackageId    = "Pkg$index"
                Name         = "App$index"
                Source       = 'winget'
                FromVersion  = '1.0'
                ToVersion    = '2.0'
                AfterVersion = '2.0'
                Status       = $statuses[$i]
                ExitCodeHex  = '0x00000001'
                ReasonCode   = 'mock_code'
                Reason       = "reason-$index"
            })
        }
        Write-JsonFile -Path (Join-Path $runtime 'history.json') -Object ([pscustomobject]@{
            schemaVersion = 1
            entries       = @($entries.ToArray())
        })

        $recent = Invoke-Cli -Runtime $runtime -Arguments @('history', '-n', '2')
        Assert-True ($recent.ExitCode -eq 0) "history -n 2 failed with $($recent.ExitCode): $($recent.StdErr)"
        Assert-True ($recent.StdOut.Contains('Pkg5') -and $recent.StdOut.Contains('Pkg6')) 'history -n 2 did not show newest entries.'
        Assert-True (-not $recent.StdOut.Contains('Pkg1')) 'history -n 2 showed an entry outside the limit.'

        $failedOnly = Invoke-Cli -Runtime $runtime -Arguments @('history', '--status', 'failed')
        Assert-True ($failedOnly.ExitCode -eq 0) "history --status failed failed with $($failedOnly.ExitCode)."
        Assert-True ($failedOnly.StdOut.Contains('Pkg2') -and $failedOnly.StdOut.Contains('Pkg5')) 'history --status failed missed failed entries.'
        Assert-True (-not $failedOnly.StdOut.Contains('Pkg1') -and -not $failedOnly.StdOut.Contains('Pkg3')) 'history --status failed included other statuses.'

        $skippedJson = Invoke-Cli -Runtime $runtime -Arguments @('history', '--status=skipped', '-n', '1', '--json')
        Assert-True ($skippedJson.ExitCode -eq 0) "history skipped --json failed with $($skippedJson.ExitCode)."
        $skippedRaw = $skippedJson.StdOut.Trim()
        Assert-True ($skippedRaw.StartsWith('[') -and $skippedRaw.EndsWith(']')) 'history --json did not preserve a single-item array.'
        $skippedItems = @(ConvertFrom-BareJson -Text $skippedJson.StdOut -Label 'history --json (skipped)')
        Assert-True ($skippedItems.Count -eq 1 -and [string]$skippedItems[0].PackageId -eq 'Pkg6') 'history --status skipped filter returned the wrong entry.'

        $successJson = Invoke-Cli -Runtime $runtime -Arguments @('history', '--status', 'success', '-n', '1', '--json')
        Assert-True ($successJson.ExitCode -eq 0) 'history success --json failed.'
        $successItems = @(ConvertFrom-BareJson -Text $successJson.StdOut -Label 'history --json (success)')
        Assert-True ($successItems.Count -eq 1 -and [string]$successItems[0].PackageId -eq 'Pkg4') 'history --status success filter returned the wrong entry.'

        $allJson = Invoke-Cli -Runtime $runtime -Arguments @('history', '--json')
        Assert-True ($allJson.ExitCode -eq 0) 'history --json failed.'
        $allItems = @(ConvertFrom-BareJson -Text $allJson.StdOut -Label 'history --json (all)')
        Assert-True ($allItems.Count -eq 6) "history --json expected 6 entries, got $($allItems.Count)."

        $badStatus = Invoke-Cli -Runtime $runtime -Arguments @('history', '--status', 'bogus')
        Assert-True ($badStatus.ExitCode -ne 0) 'history --status bogus should return non-zero.'
        $badCount = Invoke-Cli -Runtime $runtime -Arguments @('history', '-n', '0')
        Assert-True ($badCount.ExitCode -ne 0) 'history -n 0 should return non-zero.'
        $badCountText = Invoke-Cli -Runtime $runtime -Arguments @('history', '-n', 'abc')
        Assert-True ($badCountText.ExitCode -ne 0) 'history -n abc should return non-zero.'

        Write-JsonFile -Path (Join-Path $runtime 'history.json') -Object ([pscustomobject]@{ schemaVersion = 1; entries = @() })
        $emptyJson = Invoke-Cli -Runtime $runtime -Arguments @('history', '--json')
        Assert-True ($emptyJson.ExitCode -eq 0) 'Empty history --json failed.'
        Assert-True ($emptyJson.StdOut.Trim() -eq '[]') "Empty history JSON should be [], got [$($emptyJson.StdOut.Trim())]."
        $emptyHuman = Invoke-Cli -Runtime $runtime -Arguments @('history', '--status', 'failed')
        Assert-True ($emptyHuman.ExitCode -eq 0) 'Empty filtered history failed.'
        $emptyFilteredText = Get-MessageText -Messages $messages -Key 'history.empty_filtered'
        Assert-True ($emptyHuman.StdOut.Contains($emptyFilteredText)) 'Empty filtered history is missing the localized message.'
    }

    Invoke-Test 'check JSON returns the complete plan and non-zero on failure' {
        $success = Invoke-Cli -Runtime $mockRuntime -Arguments @('check', '--json')
        Assert-True ($success.ExitCode -eq 0) "Mock check --json failed with $($success.ExitCode): $($success.StdErr)"
        $raw = $success.StdOut
        Assert-True ($raw -match '"All"\s*:\s*\[') 'check --json lost the All array.'
        Assert-True ($raw -match '"Eligible"\s*:\s*\[') 'check --json lost the Eligible array.'
        Assert-True ($raw -match '"Skipped"\s*:\s*\[') 'check --json lost the Skipped array.'
        Assert-True ($raw -match '"InstallerTypes"\s*:\s*\[') 'check --json lost the InstallerTypes array.'
        $plan = ConvertFrom-BareJson -Text $raw -Label 'check --json'
        Assert-True ([bool]$plan.DiscoverySucceeded) 'check --json plan did not report DiscoverySucceeded.'
        Assert-True (@($plan.All).Count -eq 2) 'check --json All count mismatch.'
        Assert-True (@($plan.Eligible).Count -eq 1) 'check --json Eligible count mismatch.'
        Assert-True (@($plan.Skipped).Count -eq 1) 'check --json Skipped count mismatch.'
        $chineseName = -join ([char[]](0x6D4B, 0x8BD5, 0x5E94, 0x7528))
        Assert-True ([string]@($plan.All)[0].Name -eq $chineseName) 'check --json lost Chinese package name.'
        Assert-True ([string]@($plan.Skipped)[0].ReasonCode -eq 'scope_machine') 'check --json lost skipped item fields.'

        $failure = Invoke-Cli -Runtime $mockRuntime -Arguments @('check', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_PLAN_MODE = 'failure' }
        Assert-True ($failure.ExitCode -ne 0) 'Failed check --json should return non-zero.'
        $failureRaw = $failure.StdOut
        Assert-True ($failureRaw -match '"All"\s*:\s*\[\s*\]') 'Failed check --json should keep an empty All array.'
        Assert-True ($failureRaw -match '"Eligible"\s*:\s*\[\s*\]') 'Failed check --json should keep an empty Eligible array.'
        Assert-True ($failureRaw -match '"Skipped"\s*:\s*\[\s*\]') 'Failed check --json should keep an empty Skipped array.'
        $failurePlan = ConvertFrom-BareJson -Text $failureRaw -Label 'check --json (failure)'
        Assert-True (-not [bool]$failurePlan.DiscoverySucceeded) 'Failed check plan should report DiscoverySucceeded false.'
        Assert-True ([string]$failurePlan.DiscoveryErrorCode -eq 'winget_discovery_failed') 'Failed check plan lost DiscoveryErrorCode.'

        $humanFailure = Invoke-Cli -Runtime $mockRuntime -Arguments @('check') -ExtraEnvironment @{ SILENTUPDATE_TEST_PLAN_MODE = 'failure' }
        Assert-True ($humanFailure.ExitCode -ne 0) 'Failed human check should return non-zero.'
    }

    Invoke-Test 'logs --detailed exposes raw transaction transcripts' {
        $transcriptDir = Join-Path $runtime 'logs\transactions'
        if (Test-Path -LiteralPath $transcriptDir) { Remove-Item -LiteralPath $transcriptDir -Recurse -Force }
        [void](New-Item -ItemType Directory -Path $transcriptDir -Force)
        [IO.File]::WriteAllText((Join-Path $transcriptDir '20260101-000000-000-update-Demo.App.log'),
            "package_id=Demo.App`r`nstatus=failed`r`n=== stdout (raw) ===`r`ninstaller exploded`r`n",
            (New-Object Text.UTF8Encoding($false)))

        $plain = Invoke-Cli -Runtime $runtime -Arguments @('logs', '--json')
        Assert-True ($plain.ExitCode -eq 0) "logs --json should succeed, got $($plain.ExitCode)."
        $plainJson = ConvertFrom-BareJson -Text $plain.StdOut -Label 'logs --json'
        Assert-True ($plainJson -is [array] -or $plainJson -is [string]) 'Plain logs --json must stay a bare list of lines.'

        $detailed = Invoke-Cli -Runtime $runtime -Arguments @('logs', '--detailed', '--json')
        Assert-True ($detailed.ExitCode -eq 0) "logs --detailed --json should succeed, got $($detailed.ExitCode)."
        $detailedJson = ConvertFrom-BareJson -Text $detailed.StdOut -Label 'logs --detailed --json'
        Assert-True ($null -ne $detailedJson.PSObject.Properties['Summary'] -and $null -ne $detailedJson.PSObject.Properties['Transcripts']) 'Detailed logs --json must expose Summary and Transcripts.'
        $transcriptText = (@($detailedJson.Transcripts) -join "`n")
        Assert-True ($transcriptText -match 'installer exploded' -and $transcriptText -match 'update-Demo.App') 'Detailed logs must include the raw transcript body.'

        $short = Invoke-Cli -Runtime $runtime -Arguments @('logs', '--detailed', '-n', '1')
        Assert-True ($short.ExitCode -eq 0) "logs --detailed -n 1 should succeed, got $($short.ExitCode)."
        Assert-True ($short.StdOut -match 'update-Demo.App') 'Human readable detailed logs must show the transcript.'
    }

    Invoke-Test 'unknown options and commands return non-zero' {
        $unknownCommand = Invoke-Cli -Runtime $runtime -Arguments @('does-not-exist')
        Assert-True ($unknownCommand.ExitCode -eq 2) "Unknown command exit code should be 2, got $($unknownCommand.ExitCode)."
        foreach ($case in @(
            @('status', '--bogus'),
            @('queue', '--bogus'),
            @('history', '--bogus'),
            @('logs', '--bogus'),
            @('check', '--bogus'),
            @('resume', '--bogus'),
            @('update', '--dry-run'),
            @('uninstall', '--dry-run'),
            @('config', '--bogus')
        )) {
            $result = Invoke-Cli -Runtime $runtime -Arguments $case
            Assert-True ($result.ExitCode -ne 0) "Expected non-zero exit for: $($case -join ' ')"
        }
    }

    Invoke-Test 'update validates ids and options without side effects' {
        $updateRuntime = New-UpdateRuntime -Name 'update-validation'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $statePath = Join-Path $updateRuntime 'state.json'
        $invalidCases = @(
            @('update', '--id'),
            @('update', '--id', '--json'),
            @('update', '--id=', '--json'),
            @('update', '--id', 'bad id', '--json'),
            @('update', '--id', 'bad;id', '--json'),
            @('update', '--id', '*', '--json'),
            @('update', '--id', '-Leading', '--json'),
            @('update', '--id', 'Quote"x', '--json'),
            @('update', '--json', '--bogus')
        )
        foreach ($case in $invalidCases) {
            $result = Invoke-Cli -Runtime $updateRuntime -Arguments $case -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace }
            Assert-True ($result.ExitCode -eq 2) "Expected exit 2 for: $($case -join ' '), got $($result.ExitCode)"
            Assert-True ($result.StdOut -notmatch '"Outcome"') "Usage error should not emit update JSON: $($case -join ' ')"
        }
        $manyIds = @('update')
        for ($i = 1; $i -le 201; $i++) { $manyIds += @('--id', "Many.$i") }
        $tooMany = Invoke-Cli -Runtime $updateRuntime -Arguments ($manyIds + @('--json')) -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace }
        Assert-True ($tooMany.ExitCode -eq 2) 'More than 200 ids should return usage exit 2.'
        Assert-True (@(Get-TraceLines -Path $trace).Count -eq 0) 'Invalid update options must not invoke discovery, safety or install.'
        Assert-True (-not (Test-Path -LiteralPath $statePath)) 'Invalid update options must not write state.'
    }

    Invoke-Test 'update --id dedupes ids, runs only selected software and preserves unselected queue' {
        $updateRuntime = New-UpdateRuntime -Name 'update-selection'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $future = [DateTime]::UtcNow.AddHours(2).ToString('o')
        $keep = New-CliQueueItem -Id 'Keep.App' -Name 'Keep App' -Status 'failed' -AttemptsToday 2 -AttemptDate '2020-01-01' -TotalAttempts 5 -NextEligibleAtUtc $future -LastErrorText 'keep error'
        $existingOne = New-CliQueueItem -Id 'Mock.One' -Name 'Old Name' -Status 'failed' -AttemptsToday 1 -AttemptDate '2020-01-01' -TotalAttempts 2 -NextEligibleAtUtc $future -LastErrorText 'old error'
        $state = [pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($keep, $existingOne)
            lastFullRunDate = '2000-01-01'
        }
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object $state

        $result = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--json', '--id', 'Mock.One', '--id', 'mock.one', '--id', 'Mock.Two', '--id', 'Mock.One', '--id=Mock.Two') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace }
        Assert-True ($result.ExitCode -eq 0) "update --id failed with $($result.ExitCode): $($result.StdOut) $($result.StdErr)"
        $response = ConvertFrom-BareJson -Text $result.StdOut -Label 'update --id --json'
        Assert-True ($result.StdOut.Trim().StartsWith('{') -and $result.StdOut.Trim().EndsWith('}')) 'update --id --json should be bare JSON.'
        Assert-True ([bool]$response.Success) 'Selection update should succeed.'
        Assert-True ([string]$response.Outcome -eq 'completed') "Expected completed, got $($response.Outcome)"
        Assert-True (@($response.RequestedIds) -join ',' -eq 'Mock.One,Mock.Two') 'RequestedIds dedupe/order mismatch.'
        Assert-True (@($response.SelectedIds) -join ',' -eq 'Mock.One,Mock.Two') 'SelectedIds mismatch.'
        Assert-True (@($response.Duplicates).Count -eq 3) "Expected 3 duplicates reported, got $(@($response.Duplicates).Count)."
        Assert-True (@($response.Skipped).Count -eq 0) 'No explicit ids should be skipped.'
        Assert-True ([int]$response.Processed -eq 2 -and [int]$response.Succeeded -eq 2 -and [int]$response.Failed -eq 0 -and [int]$response.Pending -eq 1) 'Selection counts mismatch.'
        Assert-True (@($response.Items).Count -eq 2) 'Selection Items count mismatch.'
        Assert-True (@($response.Results).Count -eq 2) 'Selection Results alias count mismatch.'
        Assert-True ([string]@($response.Items)[0].Id -eq 'Mock.One' -and [string]@($response.Items)[1].Id -eq 'Mock.Two') 'Selection item order mismatch.'
        Assert-True ([string]@($response.Items)[0].Source -eq 'winget') 'Selection item lost source.'

        $lines = @(Get-TraceLines -Path $trace)
        $installs = @($lines | Where-Object { $_ -like 'install|*' })
        Assert-True ($installs.Count -eq 2) "Expected 2 install calls, got $($installs.Count)."
        Assert-True ($installs[0] -eq 'install|Mock.One|winget|User|1.0|2.0|True|msi') "Unexpected first install trace: $($installs[0])"
        Assert-True ($installs[1] -eq 'install|Mock.Two|winget|User|1.0|3.0|True|exe') "Unexpected second install trace: $($installs[1])"
        $safetyLines = @($lines | Where-Object { $_ -like 'safety|*' })
        Assert-True ($safetyLines.Count -ge 3) 'Selection should run pre-discovery and per-package safety checks.'
        Assert-True (@($safetyLines | Where-Object { $_ -eq 'safety|True' }).Count -eq 0) 'Manual selection must not require idle.'
        Assert-True (@($lines | Where-Object { $_ -like 'install|Keep.App|*' -or $_ -like 'install|Mock.Machine*' }).Count -eq 0) 'Unselected or ineligible packages must not install.'

        $after = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        Assert-True (@($after.queue).Count -eq 1) "Unselected queue should keep exactly one item, got $(@($after.queue).Count)."
        $remaining = @($after.queue)[0]
        Assert-True ([string]$remaining.Id -eq 'Keep.App' -and [string]$remaining.Status -eq 'failed' -and [int]$remaining.AttemptsToday -eq 2 -and [int]$remaining.TotalAttempts -eq 5) 'Unselected queue item fields changed.'
        Assert-True ([string]$remaining.AttemptDate -eq '2020-01-01' -and [string]$remaining.NextEligibleAtUtc -eq $future -and [string]$remaining.LastErrorText -eq 'keep error') 'Unselected queue item details changed.'
        Assert-True ([string]$after.lastFullRunDate -eq '2000-01-01') 'Selection must not consume the daily full-discovery marker.'

        $history = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'history.json')
        $entries = @($history.entries)
        Assert-True ($entries.Count -eq 2) "Selection should record 2 history entries, got $($entries.Count)."
        Assert-True (@($entries | Where-Object { $_.Status -eq 'skipped' }).Count -eq 0) 'Selection must not add skipped history for unrelated plan entries.'
    }

    Invoke-Test 'update --id reports stale, ineligible, ambiguous and mismatched selections without installing' {
        $updateRuntime = New-UpdateRuntime -Name 'update-reject'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $keep = New-CliQueueItem -Id 'Keep.App' -Status 'failed' -LastErrorText 'keep error'
        $state = [pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($keep)
            lastFullRunDate = '2000-01-01'
        }
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object $state

        $ids = @('Unknown.App', 'Mock.SkippedMachine', 'Mock.Dup', 'Mock.MachineEligible', 'Mock.UnsafeFlag', 'Microsoft.VCRedist.2015+.arm64')
        $arguments = @('update', '--json')
        foreach ($id in $ids) { $arguments += @('--id', $id) }
        $result = Invoke-Cli -Runtime $updateRuntime -Arguments $arguments -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace }
        Assert-True ($result.ExitCode -eq 1) "All-rejected selection should exit 1, got $($result.ExitCode)."
        $response = ConvertFrom-BareJson -Text $result.StdOut -Label 'update --id rejected'
        Assert-True (-not [bool]$response.Success) 'Rejected selection should not be successful.'
        Assert-True ([string]$response.Outcome -eq 'failed') "Expected failed outcome, got $($response.Outcome)"
        Assert-True ([int]$response.Processed -eq 0 -and [int]$response.Succeeded -eq 0 -and [int]$response.Failed -eq 0) 'Rejected selection must not process packages.'
        Assert-True (@($response.SelectedIds).Count -eq 0) 'Rejected selection must not report selected ids.'
        $skipped = @($response.Skipped)
        Assert-True ($skipped.Count -eq 6) "Expected 6 skipped selections, got $($skipped.Count)."
        $reasonById = @{}
        foreach ($skip in $skipped) { $reasonById[[string]$skip.Id] = [string]$skip.ReasonCode }
        Assert-True ($reasonById['Unknown.App'] -eq 'unknown_id') 'Unknown id should report unknown_id.'
        Assert-True ($reasonById['Mock.SkippedMachine'] -eq 'scope_machine') 'Plan-skipped id should report its reason.'
        Assert-True ($reasonById['Mock.Dup'] -eq 'ambiguous_source') 'Same id from multiple sources must report ambiguous_source.'
        Assert-True ($reasonById['Mock.MachineEligible'] -eq 'scope_machine') 'Machine scope must be rejected without admin mode.'
        Assert-True ($reasonById['Mock.UnsafeFlag'] -eq 'unsafe_interactive_installer') 'Unsafe silent capability must be rejected.'
        Assert-True ($reasonById['Microsoft.VCRedist.2015+.arm64'] -eq 'excluded_id') 'Excluded id must be rejected even if the plan marks it eligible.'
        Assert-True (@(Get-TraceLines -Path $trace | Where-Object { $_ -like 'install|*' }).Count -eq 0) 'Rejected selection must not install anything.'
        $after = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        Assert-True (@($after.queue).Count -eq 1 -and [string]$after.queue[0].Id -eq 'Keep.App' -and [string]$after.queue[0].LastErrorText -eq 'keep error') 'Rejected selection must preserve queue.'
        Assert-True ([string]$after.lastFullRunDate -eq '2000-01-01') 'Rejected selection must not consume discovery quota.'

        $today = Get-Date -Format 'yyyy-MM-dd'
        $mismatch = New-CliQueueItem -Id 'Mock.Two' -Source 'msstore' -Status 'failed' -LastErrorText 'other source'
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($mismatch); lastFullRunDate = '2000-01-01'
        })
        $mismatchResult = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--id', 'Mock.Two', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace }
        $mismatchResponse = ConvertFrom-BareJson -Text $mismatchResult.StdOut -Label 'update --id source mismatch'
        Assert-True ([string]@($mismatchResponse.Skipped)[0].ReasonCode -eq 'source_mismatch') 'Existing queue item from another source must be rejected.'
        $afterMismatch = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        Assert-True (@($afterMismatch.queue).Count -eq 1 -and [string]$afterMismatch.queue[0].Source -eq 'msstore') 'Source mismatch must preserve queue item.'

        $capped = New-CliQueueItem -Id 'Mock.One' -Status 'failed' -AttemptsToday 3 -AttemptDate $today -TotalAttempts 3
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($capped); lastFullRunDate = '2000-01-01'
        })
        $cappedResult = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--id', 'Mock.One', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace }
        $cappedResponse = ConvertFrom-BareJson -Text $cappedResult.StdOut -Label 'update --id daily limit'
        Assert-True ([string]@($cappedResponse.Skipped)[0].ReasonCode -eq 'daily_limit') 'Daily retry cap must reject selection.'
        Assert-True (@(Get-TraceLines -Path $trace | Where-Object { $_ -like 'install|*' }).Count -eq 0) 'Rejected selections must never install.'

        $duplicateQueue = @(
            (New-CliQueueItem -Id 'Mock.Two' -Source 'winget'),
            (New-CliQueueItem -Id 'Mock.Two' -Source 'msstore')
        )
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = $duplicateQueue; lastFullRunDate = '2000-01-01'
        })
        $dupResult = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--id', 'Mock.Two', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace }
        $dupResponse = ConvertFrom-BareJson -Text $dupResult.StdOut -Label 'update --id duplicate queue'
        Assert-True ([string]@($dupResponse.Skipped)[0].ReasonCode -eq 'ambiguous_source') 'Duplicate queue ids from multiple sources must be rejected.'
        Assert-True (@(Get-TraceLines -Path $trace | Where-Object { $_ -like 'install|*' }).Count -eq 0) 'Ambiguous queue ids must not install.'
    }

    Invoke-Test 'update --id exposes failure and stale feedback while preserving unselected items' {
        $updateRuntime = New-UpdateRuntime -Name 'update-failure'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $keep = New-CliQueueItem -Id 'Keep.App' -Status 'failed' -LastErrorText 'keep error'
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($keep); lastFullRunDate = '2000-01-01'
        })
        $result = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--id', 'Mock.One', '--id', 'Mock.Fail', '--id', 'Unknown.App', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_TEST_FAIL_IDS = 'Mock.Fail' }
        Assert-True ($result.ExitCode -eq 1) "Partial selection failure should exit 1, got $($result.ExitCode)."
        $response = ConvertFrom-BareJson -Text $result.StdOut -Label 'update --id failure'
        Assert-True (-not [bool]$response.Success) 'Partial failure should not report success.'
        Assert-True ([string]$response.Outcome -eq 'partial_success') "Expected partial_success, got $($response.Outcome)"
        Assert-True ([int]$response.Processed -eq 2 -and [int]$response.Succeeded -eq 1 -and [int]$response.Failed -eq 1 -and [int]$response.Pending -eq 2) 'Failure selection counts mismatch.'
        $skipped = @($response.Skipped)
        Assert-True ($skipped.Count -eq 1 -and [string]$skipped[0].Id -eq 'Unknown.App' -and [string]$skipped[0].ReasonCode -eq 'unknown_id') 'Stale id feedback mismatch.'
        $items = @($response.Items)
        Assert-True ($items.Count -eq 2) 'Selection failure should report both attempted items.'
        $failedItem = @($items | Where-Object { [string]$_.Id -eq 'Mock.Fail' })[0]
        Assert-True ([string]$failedItem.Status -eq 'failed' -and [string]$failedItem.ReasonCode -eq 'winget_failed' -and [int]$failedItem.ExitCode -eq 42) 'Failed item feedback mismatch.'
        Assert-True ([string]$failedItem.ErrorText -eq 'mock package failure' -and [string]$failedItem.ExitCodeHex -eq '0x0000002A') 'Failed item error details mismatch.'

        $after = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        $queue = @($after.queue)
        Assert-True ($queue.Count -eq 2) "Expected unselected plus failed item in queue, got $($queue.Count)."
        $keepAfter = @($queue | Where-Object { [string]$_.Id -eq 'Keep.App' })[0]
        Assert-True ($null -ne $keepAfter -and [string]$keepAfter.Status -eq 'failed' -and [string]$keepAfter.LastErrorText -eq 'keep error') 'Unselected item changed after partial selection failure.'
        $failAfter = @($queue | Where-Object { [string]$_.Id -eq 'Mock.Fail' })[0]
        Assert-True ($null -ne $failAfter -and [string]$failAfter.Status -eq 'failed' -and [int]$failAfter.AttemptsToday -eq 1 -and [int]$failAfter.TotalAttempts -eq 1) 'Failed selected item should remain queued with updated attempts.'
        Assert-True ([string]$failAfter.LastErrorText -eq 'mock package failure' -and [string]$failAfter.Source -eq 'winget') 'Failed selected item should retain source and error.'
        $history = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'history.json')
        $historyEntries = @($history.entries)
        Assert-True ($historyEntries.Count -eq 3) "Failure selection should record success, failure and rejected-selection history entries, got $($historyEntries.Count)."
        Assert-True (@($historyEntries | Where-Object { [string]$_.Status -eq 'skipped' -and [string]$_.PackageId -eq 'Unknown.App' -and [string]$_.ReasonCode -eq 'unknown_id' }).Count -eq 1) 'Rejected manual selection must be recorded as a skipped history entry.'
    }

    Invoke-Test 'update reports blocked safety and discovery failure without errors or queue changes' {
        $updateRuntime = New-UpdateRuntime -Name 'update-guards'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $keep = New-CliQueueItem -Id 'Keep.App' -Status 'failed' -LastErrorText 'keep error'
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($keep); lastFullRunDate = $null
        })
        $blocked = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_TEST_SAFETY_MODE = 'blocked'; SILENTUPDATE_TEST_PLAN_MODE = 'empty' }
        Assert-True ($blocked.ExitCode -eq 0) "Blocked immediate maintenance should not be an error, got $($blocked.ExitCode)."
        $blockedResponse = ConvertFrom-BareJson -Text $blocked.StdOut -Label 'update --json blocked'
        Assert-True ([string]$blockedResponse.Outcome -eq 'blocked' -and [string]$blockedResponse.Reason -eq 'cpu_high') 'Blocked outcome/reason mismatch.'
        $blockedTrace = @(Get-TraceLines -Path $trace)
        Assert-True ($blockedTrace.Count -eq 1 -and $blockedTrace[0] -eq 'safety|False') 'Blocked maintenance should stop after safety check.'
        $afterBlocked = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        Assert-True (@($afterBlocked.queue).Count -eq 1 -and [string]$afterBlocked.queue[0].Id -eq 'Keep.App') 'Blocked maintenance must preserve queue.'

        $trace2 = Join-Path $updateRuntime 'trace2.txt'
        $selectionBlocked = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--id', 'Mock.One', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace2; SILENTUPDATE_TEST_SAFETY_MODE = 'blocked' }
        Assert-True ($selectionBlocked.ExitCode -eq 0) 'Blocked selection maintenance should not be an error.'
        $selectionResponse = ConvertFrom-BareJson -Text $selectionBlocked.StdOut -Label 'update --id blocked'
        Assert-True ([string]$selectionResponse.Outcome -eq 'blocked' -and [string]$selectionResponse.Reason -eq 'cpu_high') 'Selection blocked outcome mismatch.'
        $selectionTrace = @(Get-TraceLines -Path $trace2)
        Assert-True ($selectionTrace.Count -eq 1 -and $selectionTrace[0] -eq 'safety|False') 'Blocked selection must not run discovery or install.'
        $afterSelectionBlocked = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        Assert-True (@($afterSelectionBlocked.queue).Count -eq 1 -and [string]$afterSelectionBlocked.queue[0].Id -eq 'Keep.App') 'Blocked selection must preserve queue.'

        $trace3 = Join-Path $updateRuntime 'trace3.txt'
        $discoveryFailed = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--id', 'Mock.One', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace3; SILENTUPDATE_TEST_PLAN_MODE = 'failure' }
        Assert-True ($discoveryFailed.ExitCode -eq 1) 'Failed selection discovery should exit 1.'
        $discoveryResponse = ConvertFrom-BareJson -Text $discoveryFailed.StdOut -Label 'update --id discovery failed'
        Assert-True ([string]$discoveryResponse.Outcome -eq 'discovery_failed' -and [string]$discoveryResponse.DiscoveryErrorCode -eq 'winget_discovery_failed' -and [string]$discoveryResponse.DiscoveryErrorText -eq 'mock discovery failure') 'Discovery failure feedback mismatch.'
        Assert-True (@($discoveryResponse.Skipped).Count -eq 0 -and @($discoveryResponse.SelectedIds).Count -eq 0) 'Discovery failure should not report selected or skipped ids.'
        $failedTrace = @(Get-TraceLines -Path $trace3)
        Assert-True ($failedTrace.Count -eq 2 -and $failedTrace[0] -eq 'safety|False' -and $failedTrace[1] -eq 'plan|failure') 'Discovery failure trace mismatch.'
        $afterDiscoveryFailed = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        Assert-True (@($afterDiscoveryFailed.queue).Count -eq 1 -and [string]$afterDiscoveryFailed.queue[0].Id -eq 'Keep.App' -and $null -eq $afterDiscoveryFailed.lastFullRunDate) 'Discovery failure must leave queue and discovery marker intact.'
    }

    Invoke-Test 'selection keeps admin mode guard before discovery' {
        $adminRuntime = New-UpdateRuntime -Name 'update-admin'
        $config = Get-SUDefaultConfig
        $config.elevation.enabled = $true
        Write-JsonFile -Path (Join-Path $adminRuntime 'config.json') -Object $config
        $keep = New-CliQueueItem -Id 'Keep.App' -Status 'failed'
        Write-JsonFile -Path (Join-Path $adminRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($keep); lastFullRunDate = '2000-01-01'
        })
        $trace = Join-Path $adminRuntime 'trace.txt'
        $result = Invoke-Cli -Runtime $adminRuntime -Arguments @('update', '--id', 'Mock.One', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_ELEVATED_CHILD = '1' }
        Assert-True ($result.ExitCode -eq 0) "Blocked admin guard should not be an error, got $($result.ExitCode)."
        $response = ConvertFrom-BareJson -Text $result.StdOut -Label 'update --id admin guard'
        Assert-True ([string]$response.Outcome -eq 'blocked' -and [string]$response.Reason -eq 'elevation_required') 'Admin mode guard should block selection.'
        Assert-True (@(Get-TraceLines -Path $trace).Count -eq 0) 'Admin guard must run before safety, discovery or install.'
        $after = Read-JsonFileForTest -Path (Join-Path $adminRuntime 'state.json')
        Assert-True (@($after.queue).Count -eq 1 -and [string]$after.queue[0].Id -eq 'Keep.App') 'Admin guard must preserve queue.'
    }

    Invoke-Test 'full update skips duplicate ids across sources and history compacts repeated skips' {
        $updateRuntime = New-UpdateRuntime -Name 'update-dedupe'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $oldEntries = New-Object 'System.Collections.Generic.List[object]'
        for ($i = 0; $i -lt 4; $i++) {
            $oldEntries.Add([pscustomobject]@{
                TimestampUtc = [DateTime]::UtcNow.AddMinutes(-20 + $i).ToString('o'); RunId = "old-$i"; Trigger = 'test'
                PackageId = 'Skipped.App'; Name = 'Skipped App'; Source = 'winget'; FromVersion = '1.0'; ToVersion = '2.0'
                AfterVersion = $null; Status = 'skipped'; ReasonCode = 'scope_machine'; Reason = 'old skip'
            })
        }
        Write-JsonFile -Path (Join-Path $updateRuntime 'history.json') -Object ([pscustomobject]@{ schemaVersion = 1; entries = @($oldEntries.ToArray()) })
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @(); lastFullRunDate = $null
        })

        $first = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_TEST_PLAN_MODE = 'dedupe' }
        Assert-True ($first.ExitCode -eq 1) "Full update with ambiguous skip should exit 1, got $($first.ExitCode): $($first.StdOut)"
        $firstResponse = ConvertFrom-BareJson -Text $first.StdOut -Label 'update --json full dedupe'
        Assert-True ([string]$firstResponse.Outcome -eq 'partial_success' -and -not [bool]$firstResponse.Success -and [int]$firstResponse.Processed -eq 1 -and [int]$firstResponse.Succeeded -eq 1) 'Full update should install only the unique eligible id and report partial success.'
        Assert-True (@($firstResponse.Skipped).Count -eq 2 -and (@($firstResponse.Reasons) -contains 'ambiguous_source')) 'Full update JSON should expose skipped and ambiguous details.'
        Assert-True (@($firstResponse.Skipped | ForEach-Object { $_.ReasonCode }) -contains 'scope_machine') 'Full update JSON should include policy skip details.'
        $installs = @(Get-TraceLines -Path $trace | Where-Object { $_ -like 'install|*' })
        Assert-True ($installs.Count -eq 1 -and $installs[0] -like 'install|Good.App|winget|*') 'Duplicate multi-source id must not be installed.'
        $history = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'history.json')
        $entries = @($history.entries)
        $skipped = @($entries | Where-Object { $_.Status -eq 'skipped' })
        Assert-True ($skipped.Count -eq 2) "Expected 2 compacted skipped entries, got $($skipped.Count)."
        Assert-True (@($skipped | Where-Object { $_.PackageId -eq 'Skipped.App' }).Count -eq 1) 'Repeated skip row was not compacted.'
        Assert-True (@($skipped | Where-Object { $_.PackageId -eq 'Same.App' -and $_.ReasonCode -eq 'ambiguous_source' }).Count -eq 1) 'Ambiguous multi-source skip was not recorded.'
        Assert-True (@($entries | Where-Object { $_.Status -eq 'success' -and $_.PackageId -eq 'Good.App' }).Count -eq 1) 'Unique package success was not recorded.'

        $state = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        $state.lastFullRunDate = $null
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object $state
        $second = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_TEST_PLAN_MODE = 'dedupe' }
        Assert-True ($second.ExitCode -eq 1) 'Second full update with ambiguous skip should exit 1.'
        $secondResponse = ConvertFrom-BareJson -Text $second.StdOut -Label 'update --json full dedupe second'
        Assert-True ([string]$secondResponse.Outcome -eq 'partial_success' -and -not [bool]$secondResponse.Success) 'Second full update should remain partial success.'
        $history2 = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'history.json')
        $skipped2 = @($history2.entries | Where-Object { $_.Status -eq 'skipped' })
        Assert-True ($skipped2.Count -eq 2) "Repeated discovery should not grow skipped history, got $($skipped2.Count)."
        Assert-True (@(Get-TraceLines -Path $trace | Where-Object { $_ -like 'install|Same.App|*' }).Count -eq 0) 'Duplicate id was installed on a later run.'

        $readRuntime = New-UpdateRuntime -Name 'history-read-compact'
        $duplicateEntries = New-Object 'System.Collections.Generic.List[object]'
        for ($i = 0; $i -lt 5; $i++) {
            $duplicateEntries.Add([pscustomobject]@{
                TimestampUtc = [DateTime]::UtcNow.AddMinutes(-10 + $i).ToString('o'); RunId = "dup-$i"; Trigger = 'test'
                PackageId = 'Repeat.App'; Name = 'Repeat App'; Source = 'winget'; FromVersion = '1.0'; ToVersion = '2.0'
                AfterVersion = $null; Status = 'skipped'; ReasonCode = 'scope_machine'; Reason = 'duplicate'
            })
        }
        $duplicateEntries.Add([pscustomobject]@{
            TimestampUtc = [DateTime]::UtcNow.ToString('o'); RunId = 'other'; Trigger = 'test'
            PackageId = 'Other.App'; Name = 'Other App'; Source = 'winget'; FromVersion = '1.0'; ToVersion = '2.0'
            AfterVersion = $null; Status = 'skipped'; ReasonCode = 'excluded_id'; Reason = 'other'
        })
        $duplicateEntries.Add([pscustomobject]@{
            TimestampUtc = [DateTime]::UtcNow.ToString('o'); RunId = 'ok'; Trigger = 'test'
            PackageId = 'Good.App'; Name = 'Good App'; Source = 'winget'; FromVersion = '1.0'; ToVersion = '2.0'
            AfterVersion = '2.0'; Status = 'success'; ReasonCode = $null; Reason = 'ok'
        })
        Write-JsonFile -Path (Join-Path $readRuntime 'history.json') -Object ([pscustomobject]@{ schemaVersion = 1; entries = @($duplicateEntries.ToArray()) })
        $compacted = Invoke-Cli -Runtime $readRuntime -Arguments @('history', '--status', 'skipped', '--json')
        Assert-True ($compacted.ExitCode -eq 0) 'Compacted history query failed.'
        $compactedItems = @(ConvertFrom-BareJson -Text $compacted.StdOut -Label 'history compacted')
        Assert-True ($compactedItems.Count -eq 2) "Expected 2 unique skipped entries, got $($compactedItems.Count)."
        $repeat = @($compactedItems | Where-Object { $_.PackageId -eq 'Repeat.App' })
        Assert-True ($repeat.Count -eq 1 -and [string]$repeat[0].RunId -eq 'dup-4') 'Compaction should keep the newest skipped entry.'
        $empty = Invoke-Cli -Runtime $readRuntime -Arguments @('update', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_PLAN_MODE = 'empty' }
        Assert-True ($empty.ExitCode -eq 0) 'Empty update --json should succeed.'
        $emptyResponse = ConvertFrom-BareJson -Text $empty.StdOut -Label 'update --json empty'
        Assert-True ([string]$emptyResponse.Outcome -eq 'no_updates' -and [bool]$emptyResponse.Success) 'Empty update --json outcome mismatch.'
        Assert-True ($empty.StdOut -match '"Outcome"') 'update --json should emit JSON without human preamble.'
        Assert-True ([int]$emptyResponse.Processed -eq 0 -and [int]$emptyResponse.Pending -eq 0) 'Empty update counts mismatch.'
    }

    Invoke-Test 'selection process abort mid-run preserves unselected queue on disk' {
        $updateRuntime = New-UpdateRuntime -Name 'update-abort'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $future = [DateTime]::UtcNow.AddHours(2).ToString('o')
        $keep = New-CliQueueItem -Id 'Keep.App' -Name 'Keep App' -Status 'failed' -AttemptsToday 2 -AttemptDate '2020-01-01' -TotalAttempts 5 -NextEligibleAtUtc $future -LastErrorText 'keep error'
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($keep); lastFullRunDate = '2000-01-01'
        })
        $result = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--id', 'Mock.One', '--id', 'Mock.Two', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_TEST_ABORT_ID = 'Mock.One' }
        Assert-True ($result.ExitCode -eq 99) "Aborted selection should terminate with the injected exit code, got $($result.ExitCode)."
        $lines = @(Get-TraceLines -Path $trace)
        $installs = @($lines | Where-Object { $_ -like 'install|*' })
        Assert-True ($installs.Count -eq 1 -and $installs[0] -like 'install|Mock.One|*') 'Abort should happen during the first selected package only.'
        $state = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        $queue = @($state.queue)
        Assert-True ($queue.Count -eq 3) "Aborted selection must keep unselected and selected queue items, got $($queue.Count)."
        $keepAfter = @($queue | Where-Object { [string]$_.Id -eq 'Keep.App' })[0]
        Assert-True ($null -ne $keepAfter -and [string]$keepAfter.Status -eq 'failed' -and [int]$keepAfter.AttemptsToday -eq 2 -and [int]$keepAfter.TotalAttempts -eq 5) 'Aborted selection changed the unselected queue item.'
        Assert-True ([string]$keepAfter.LastErrorText -eq 'keep error' -and [string]$keepAfter.NextEligibleAtUtc -eq $future) 'Aborted selection lost unselected queue details.'
        Assert-True (@($queue | Where-Object { [string]$_.Id -eq 'Mock.One' }).Count -eq 1) 'Active selected item should remain in the queue after abort.'
        Assert-True (@($queue | Where-Object { [string]$_.Id -eq 'Mock.Two' }).Count -eq 1) 'Pending selected item should remain in the queue after abort.'
        $active = $state.activePackage
        Assert-True ($null -ne $active -and [string]$active.Id -eq 'Mock.One') 'Aborted selection should still record the active package.'
    }

    Invoke-Test 'partial source failure preserves failed-source queue and blocks unverified installs' {
        $updateRuntime = New-UpdateRuntime -Name 'update-partial-full'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $oldMs = New-CliQueueItem -Id 'Old.Ms' -Source 'msstore' -Status 'failed' -AttemptsToday 1 -AttemptDate '2020-01-01' -TotalAttempts 2 -LastErrorText 'old ms error'
        $sameOld = New-CliQueueItem -Id 'Same.App' -Source 'msstore' -Status 'failed' -LastErrorText 'same old'
        $oldWin = New-CliQueueItem -Id 'Old.Win' -Source 'winget' -Status 'pending'
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($oldMs, $sameOld, $oldWin); lastFullRunDate = $null
        })
        $result = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_TEST_PLAN_MODE = 'partial' }
        Assert-True ($result.ExitCode -eq 1) "Partial source discovery run should exit 1, got $($result.ExitCode): $($result.StdOut)"
        $response = ConvertFrom-BareJson -Text $result.StdOut -Label 'update --json partial source failure'
        Assert-True ([string]$response.Outcome -eq 'partial_success' -and -not [bool]$response.Success) 'Partial source discovery should not report success.'
        Assert-True ([bool]$response.PartialDiscovery -and [string]$response.DiscoveryErrorText -eq 'msstore:timeout') 'Partial discovery details missing.'
        Assert-True (@($response.FailedSources) -contains 'msstore') 'FailedSources should identify msstore.'
        Assert-True ((@($response.Reasons) -contains 'discovery_partial_failure') -and (@($response.Reasons) -contains 'ambiguous_source')) 'Partial source failure reasons missing.'
        Assert-True ([int]$response.Processed -eq 1 -and [int]$response.Succeeded -eq 1 -and [int]$response.Pending -eq 2) 'Partial source discovery counts mismatch.'
        $installs = @(Get-TraceLines -Path $trace | Where-Object { $_ -like 'install|*' })
        Assert-True ($installs.Count -eq 1 -and $installs[0] -like 'install|Good.App|winget|*') "Only verified source package should install, got $($installs -join ',')."
        $skipped = @($response.Skipped)
        Assert-True (@($skipped | Where-Object { $_.Id -eq 'Leak.App' -and $_.ReasonCode -eq 'source_unverified' }).Count -eq 1) 'Package from failed source must be skipped as source_unverified.'
        Assert-True (@($skipped | Where-Object { $_.Id -eq 'Same.App' -and $_.ReasonCode -eq 'ambiguous_source' }).Count -eq 1) 'Same id preserved from failed source must block new-source candidate.'
        Assert-True (@($skipped | Where-Object { $_.Id -eq 'Policy.App' -and $_.ReasonCode -eq 'scope_machine' }).Count -eq 1) 'Policy skips should remain visible in JSON.'

        $state = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        $queue = @($state.queue)
        Assert-True ($queue.Count -eq 2) "Failed source old queue should be preserved, got $($queue.Count)."
        $oldMsAfter = @($queue | Where-Object { [string]$_.Id -eq 'Old.Ms' -and [string]$_.Source -eq 'msstore' })[0]
        Assert-True ($null -ne $oldMsAfter -and [string]$oldMsAfter.Status -eq 'failed' -and [int]$oldMsAfter.AttemptsToday -eq 1 -and [string]$oldMsAfter.LastErrorText -eq 'old ms error') 'Preserved failed-source queue item changed.'
        Assert-True ([bool]$oldMsAfter.SourceUnverified) 'Preserved failed-source item should be marked unverified.'
        $sameAfter = @($queue | Where-Object { [string]$_.Id -eq 'Same.App' -and [string]$_.Source -eq 'msstore' })[0]
        Assert-True ($null -ne $sameAfter -and [string]$sameAfter.LastErrorText -eq 'same old') 'Conflicting old source queue item should be preserved.'
        Assert-True (@($queue | Where-Object { [string]$_.Id -eq 'Old.Win' }).Count -eq 0) 'Successful source old queue should be rebuilt, not preserved.'

        $trace2 = Join-Path $updateRuntime 'trace2.txt'
        $next = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace2; SILENTUPDATE_TEST_PLAN_MODE = 'partial' }
        Assert-True (@(Get-TraceLines -Path $trace2 | Where-Object { $_ -like 'install|*' }).Count -eq 0) 'Preserved unverified source items must not install on a later queue run.'
        $nextResponse = ConvertFrom-BareJson -Text $next.StdOut -Label 'update --json later queue unverified'
        Assert-True ([string]$nextResponse.Outcome -eq 'blocked' -and [string]$nextResponse.Reason -eq 'source_unverified' -and -not [bool]$nextResponse.Success) 'Later queue run should stay blocked on unverified source items.'
        Assert-True (@($nextResponse.Skipped | Where-Object { $_.ReasonCode -eq 'source_unverified' }).Count -ge 1) 'Blocked later queue run should report source_unverified details.'
        $afterNext = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        Assert-True (@($afterNext.queue).Count -eq 2) 'Later queue run must keep preserved unverified items.'
    }

    Invoke-Test 'selection allows clear winget id and rejects stale source during partial discovery' {
        $updateRuntime = New-UpdateRuntime -Name 'update-partial-select'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $oldMs = New-CliQueueItem -Id 'Same.App' -Source 'msstore' -Status 'failed' -LastErrorText 'old ms'
        $keep = New-CliQueueItem -Id 'Keep.App' -Status 'failed' -LastErrorText 'keep error'
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($oldMs, $keep); lastFullRunDate = '2000-01-01'
        })
        $result = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--id', 'Good.App', '--id', 'Same.App', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_TEST_PLAN_MODE = 'partial' }
        Assert-True ($result.ExitCode -eq 1) 'Mixed partial discovery selection with a rejected id should exit 1.'
        $response = ConvertFrom-BareJson -Text $result.StdOut -Label 'update --id partial discovery'
        Assert-True ([string]$response.Outcome -eq 'partial_success' -and -not [bool]$response.Success) 'Mixed partial discovery selection should report partial success.'
        Assert-True ([bool]$response.PartialDiscovery -and [string]$response.DiscoveryErrorText -eq 'msstore:timeout') 'Selection partial discovery details missing.'
        Assert-True (@($response.FailedSources) -contains 'msstore') 'Selection FailedSources missing msstore.'
        Assert-True ((@($response.SelectedIds) -join ',') -eq 'Good.App') 'Dotted winget id should remain selectable during msstore failure.'
        Assert-True ([int]$response.Processed -eq 1 -and [int]$response.Succeeded -eq 1 -and [int]$response.Pending -eq 2) 'Mixed partial discovery selection counts mismatch.'
        $skipped = @($response.Skipped)
        Assert-True ($skipped.Count -eq 1 -and [string]$skipped[0].Id -eq 'Same.App' -and [string]$skipped[0].ReasonCode -eq 'source_mismatch') 'Stale-source id should be rejected as source_mismatch.'
        Assert-True ((@($response.Reasons) -contains 'discovery_partial_failure') -and (@($response.Reasons) -contains 'source_mismatch')) 'Selection partial discovery reasons missing.'
        $installs = @(Get-TraceLines -Path $trace | Where-Object { $_ -like 'install|*' })
        Assert-True ($installs.Count -eq 1 -and $installs[0] -eq 'install|Good.App|winget|User|1.0|2.0|True|msi') 'Clear winget id should install while stale source does not.'
        $after = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        $queue = @($after.queue)
        Assert-True ($queue.Count -eq 2) "Mixed partial discovery selection should preserve unselected queue, got $($queue.Count)."
        $oldMsAfter = @($queue | Where-Object { [string]$_.Id -eq 'Same.App' })[0]
        Assert-True ($null -ne $oldMsAfter -and [string]$oldMsAfter.Source -eq 'msstore' -and [string]$oldMsAfter.LastErrorText -eq 'old ms') 'Stale source queue item changed.'
        $keepAfter = @($queue | Where-Object { [string]$_.Id -eq 'Keep.App' })[0]
        Assert-True ($null -ne $keepAfter -and [string]$keepAfter.LastErrorText -eq 'keep error') 'Unselected queue item changed during partial discovery selection.'
        Assert-True ([string]$after.lastFullRunDate -eq '2000-01-01') 'Partial discovery selection must not consume discovery quota.'
    }

    Invoke-Test 'selection allows dotted winget id during msstore agreement failure' {
        $updateRuntime = New-UpdateRuntime -Name 'update-agreement'
        $trace = Join-Path $updateRuntime 'trace.txt'
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @(); lastFullRunDate = '2000-01-01'
        })
        $result = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--id', 'Vendor.App', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_TEST_PLAN_MODE = 'agreement' }
        Assert-True ($result.ExitCode -eq 0) "Unambiguous winget selection should succeed, got $($result.ExitCode): $($result.StdOut)"
        $response = ConvertFrom-BareJson -Text $result.StdOut -Label 'update --id msstore agreement'
        Assert-True ([string]$response.Outcome -eq 'completed' -and [bool]$response.Success -eq $false) 'Completed partial discovery selection should retain non-success flag.'
        Assert-True (@($response.SelectedIds) -join ',' -eq 'Vendor.App' -and @($response.Skipped).Count -eq 0) 'Dotted winget id should be selected without rejection.'
        Assert-True ([int]$response.Processed -eq 1 -and [int]$response.Succeeded -eq 1 -and [int]$response.Failed -eq 0) 'Agreement failure selection counts mismatch.'
        Assert-True ([bool]$response.PartialDiscovery -and [string]$response.DiscoveryErrorText -eq 'msstore:agreement_required') 'Agreement failure partial discovery hint missing.'
        Assert-True (@($response.FailedSources) -contains 'msstore') 'Agreement failure FailedSources missing msstore.'
        Assert-True (@($response.Reasons) -contains 'discovery_partial_failure') 'Agreement failure reason hint missing.'
        $installs = @(Get-TraceLines -Path $trace | Where-Object { $_ -like 'install|*' })
        Assert-True ($installs.Count -eq 1 -and $installs[0] -eq 'install|Vendor.App|winget|User|1.0|2.0|True|msi') 'Dotted winget id should install during msstore agreement failure.'
        $after = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        Assert-True (@($after.queue).Count -eq 0 -and [string]$after.lastFullRunDate -eq '2000-01-01') 'Agreement failure selection should leave queue and discovery marker intact.'
    }

    Invoke-Test 'selection partial discovery returns allowed, queue-consistent and rejected ids per item' {
        $updateRuntime = New-UpdateRuntime -Name 'update-agreement-mixed'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $legacy = New-CliQueueItem -Id 'LegacyApp' -Source 'winget' -Status 'failed' -LastErrorText 'old legacy'
        $oldMs = New-CliQueueItem -Id 'Same.App' -Source 'msstore' -Status 'failed' -LastErrorText 'old ms'
        $keep = New-CliQueueItem -Id 'Keep.App' -Status 'failed' -LastErrorText 'keep error'
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($legacy, $oldMs, $keep); lastFullRunDate = '2000-01-01'
        })
        $args = @('update', '--id', 'Vendor.App', '--id', 'LegacyApp', '--id', 'NoDotApp', '--id', 'Missing.Source', '--id', 'Dup.App', '--id', 'Same.App', '--json')
        $result = Invoke-Cli -Runtime $updateRuntime -Arguments $args -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_TEST_PLAN_MODE = 'agreement' }
        Assert-True ($result.ExitCode -eq 1) 'Mixed agreement selection should exit 1.'
        $response = ConvertFrom-BareJson -Text $result.StdOut -Label 'update --id agreement mixed'
        Assert-True ([string]$response.Outcome -eq 'partial_success' -and -not [bool]$response.Success) 'Mixed agreement selection should report partial success.'
        Assert-True ((@($response.SelectedIds) -join ',') -eq 'Vendor.App,LegacyApp') 'Only unambiguous and queue-consistent ids should be selected.'
        Assert-True ([int]$response.Processed -eq 2 -and [int]$response.Succeeded -eq 2 -and [int]$response.Failed -eq 0 -and [int]$response.Pending -eq 2) 'Mixed agreement selection counts mismatch.'
        $skipped = @($response.Skipped)
        Assert-True ($skipped.Count -eq 4) "Expected 4 skipped ids, got $($skipped.Count)."
        $reasonById = @{}
        foreach ($skip in $skipped) { $reasonById[[string]$skip.Id] = [string]$skip.ReasonCode }
        Assert-True ($reasonById['NoDotApp'] -eq 'ambiguous_source') 'Undotted winget id without old queue basis should be rejected.'
        Assert-True ($reasonById['Missing.Source'] -eq 'invalid_candidate') 'Missing source id should be rejected.'
        Assert-True ($reasonById['Dup.App'] -eq 'ambiguous_source') 'Conflicting multi-source id should be rejected.'
        Assert-True ($reasonById['Same.App'] -eq 'source_mismatch') 'Source-mismatched queue id should be rejected.'
        Assert-True ([bool]$response.PartialDiscovery -and [string]$response.DiscoveryErrorText -eq 'msstore:agreement_required' -and (@($response.FailedSources) -contains 'msstore')) 'Mixed agreement selection lost partial discovery hint.'
        Assert-True ((@($response.Reasons) -contains 'ambiguous_source') -and (@($response.Reasons) -contains 'source_mismatch') -and (@($response.Reasons) -contains 'discovery_partial_failure')) 'Mixed agreement selection reasons mismatch.'
        $installs = @(Get-TraceLines -Path $trace | Where-Object { $_ -like 'install|*' })
        Assert-True ($installs.Count -eq 2 -and $installs[0] -like 'install|Vendor.App|winget|*' -and $installs[1] -like 'install|LegacyApp|winget|*') 'Mixed agreement selection installed wrong packages.'
        $after = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        $queue = @($after.queue)
        Assert-True ($queue.Count -eq 2) "Expected preserved Keep.App and Same.App queue items, got $($queue.Count)."
        Assert-True ($null -ne @($queue | Where-Object { [string]$_.Id -eq 'Keep.App' -and [string]$_.LastErrorText -eq 'keep error' })[0]) 'Unselected Keep.App changed.'
        Assert-True ($null -ne @($queue | Where-Object { [string]$_.Id -eq 'Same.App' -and [string]$_.Source -eq 'msstore' -and [string]$_.LastErrorText -eq 'old ms' })[0]) 'Stale msstore queue item changed.'
        Assert-True (@($queue | Where-Object { [string]$_.Id -eq 'LegacyApp' }).Count -eq 0) 'Succeeded queue-consistent item should be removed.'
        Assert-True ([string]$after.lastFullRunDate -eq '2000-01-01') 'Mixed agreement selection must not consume discovery quota.'
    }

    Invoke-Test 'update --json exposes blocked reasons, all-skipped and partial failure details' {
        $updateRuntime = New-UpdateRuntime -Name 'update-json-details'
        $trace = Join-Path $updateRuntime 'trace.txt'
        $keep = New-CliQueueItem -Id 'Keep.App' -Status 'failed' -LastErrorText 'keep error'
        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($keep); lastFullRunDate = $null
        })
        $blocked = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace; SILENTUPDATE_TEST_SAFETY_MODE = 'blocked_multi'; SILENTUPDATE_TEST_PLAN_MODE = 'empty' }
        Assert-True ($blocked.ExitCode -eq 0) "Blocked JSON maintenance should remain non-error exit, got $($blocked.ExitCode)."
        $blockedResponse = ConvertFrom-BareJson -Text $blocked.StdOut -Label 'update --json blocked multi'
        Assert-True ([string]$blockedResponse.Outcome -eq 'blocked' -and -not [bool]$blockedResponse.Success) 'Blocked response outcome mismatch.'
        Assert-True ([string]$blockedResponse.Reason -eq 'cpu_high') 'Blocked primary reason mismatch.'
        $blockedReasons = @($blockedResponse.Reasons)
        Assert-True ($blockedReasons.Count -eq 2 -and ($blockedReasons -contains 'cpu_high') -and ($blockedReasons -contains 'installer_conflict')) 'Blocked response must contain all real safety reasons.'
        Assert-True (@($blockedResponse.Skipped).Count -eq 0 -and [int]$blockedResponse.Processed -eq 0) 'Blocked response should not include skipped or processed items.'

        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @(); lastFullRunDate = $null
        })
        $allSkipped = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_PLAN_MODE = 'skipped_only' }
        Assert-True ($allSkipped.ExitCode -eq 1) "All-skipped full update should exit 1, got $($allSkipped.ExitCode)."
        $allSkippedResponse = ConvertFrom-BareJson -Text $allSkipped.StdOut -Label 'update --json all skipped'
        Assert-True ([string]$allSkippedResponse.Outcome -eq 'no_updates' -and -not [bool]$allSkippedResponse.Success) 'All-skipped update must not report success.'
        Assert-True ([bool]$allSkippedResponse.AllSkipped -and [int]$allSkippedResponse.SkippedCount -eq 1) 'All-skipped flags/count mismatch.'
        $allSkippedItems = @($allSkippedResponse.Skipped)
        Assert-True ($allSkippedItems.Count -eq 1 -and [string]$allSkippedItems[0].Id -eq 'Skipped.App' -and [string]$allSkippedItems[0].ReasonCode -eq 'scope_machine') 'All-skipped details missing.'
        Assert-True ([string]$allSkippedItems[0].FromVersion -eq '1.0' -and [string]$allSkippedItems[0].ToVersion -eq '2.0') 'All-skipped version details missing.'
        Assert-True (@($allSkippedResponse.Reasons) -contains 'scope_machine') 'All-skipped reasons missing.'
        Assert-True ([int]$allSkippedResponse.Processed -eq 0 -and @($allSkippedResponse.Items).Count -eq 0) 'All-skipped update must not process packages.'

        Write-JsonFile -Path (Join-Path $updateRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @(); lastFullRunDate = $null
        })
        $trace2 = Join-Path $updateRuntime 'trace2.txt'
        $mixed = Invoke-Cli -Runtime $updateRuntime -Arguments @('update', '--json') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $trace2; SILENTUPDATE_TEST_PLAN_MODE = 'fullmix'; SILENTUPDATE_TEST_FAIL_IDS = 'Fail.App' }
        Assert-True ($mixed.ExitCode -eq 1) 'Partial failure full update should exit 1.'
        $mixedResponse = ConvertFrom-BareJson -Text $mixed.StdOut -Label 'update --json full partial failure'
        Assert-True ([string]$mixedResponse.Outcome -eq 'partial_success' -and -not [bool]$mixedResponse.Success) 'Partial failure update must not report success.'
        Assert-True ([int]$mixedResponse.Processed -eq 2 -and [int]$mixedResponse.Succeeded -eq 1 -and [int]$mixedResponse.Failed -eq 1) 'Partial failure counts mismatch.'
        $mixedItems = @($mixedResponse.Items)
        Assert-True ($mixedItems.Count -eq 2) 'Partial failure Items count mismatch.'
        $failedItem = @($mixedItems | Where-Object { [string]$_.Id -eq 'Fail.App' })[0]
        Assert-True ([string]$failedItem.Status -eq 'failed' -and [string]$failedItem.ReasonCode -eq 'winget_failed' -and [int]$failedItem.ExitCode -eq 42) 'Partial failure item details missing.'
        Assert-True ([string]$failedItem.ErrorText -eq 'mock package failure' -and [string]$failedItem.ErrorCode -eq 'winget_failed') 'Partial failure item error text missing.'
        Assert-True (@($mixedResponse.Results).Count -eq 2) 'Partial failure Results alias missing.'
        $stateAfterMixed = Read-JsonFileForTest -Path (Join-Path $updateRuntime 'state.json')
        Assert-True (@($stateAfterMixed.queue).Count -eq 1 -and [string]$stateAfterMixed.queue[0].Id -eq 'Fail.App' -and [string]$stateAfterMixed.queue[0].Status -eq 'failed') 'Full partial failure should keep failed item queued.'
    }

    Invoke-Test 'update --progress keeps bare JSON stdout and emits NDJSON progress on stderr' {
        $progressRuntime = New-UpdateRuntime -Name 'update-progress-json'
        $progressTrace = Join-Path $progressRuntime 'trace.txt'
        $progress = Invoke-Cli -Runtime $progressRuntime -Arguments @('update', '--id', 'Mock.One', '--json', '--progress') -ExtraEnvironment @{ SILENTUPDATE_TEST_TRACE = $progressTrace }
        Assert-True ($progress.ExitCode -eq 0) "update --json --progress failed with $($progress.ExitCode): $($progress.StdErr)"
        $progressResponse = ConvertFrom-BareJson -Text $progress.StdOut -Label 'update --json --progress'
        Assert-True ([string]$progressResponse.Outcome -eq 'completed' -and [bool]$progressResponse.Success) 'Progress update JSON outcome mismatch.'
        Assert-True ($progress.StdOut.TrimStart().StartsWith('{') -and $progress.StdOut -notmatch 'SU-PROGRESS') 'Progress output must not pollute stdout JSON.'
        $events = @($progress.StdErr -split "`r?`n" | Where-Object { $_.StartsWith('SU-PROGRESS ') } | ForEach-Object { $_.Substring(12) | ConvertFrom-Json })
        Assert-True (@($events | Where-Object { $_.event -eq 'update_start' -and [int]$_.total -eq 1 }).Count -eq 1) 'update_start progress event missing.'
        $endEvent = @($events | Where-Object { $_.event -eq 'update_end' })[0]
        Assert-True ($null -ne $endEvent -and [string]$endEvent.outcome -eq 'completed' -and [int]$endEvent.processed -eq 1 -and [bool]$endEvent.success) 'update_end progress event missing counts or success flag.'
        $plainRuntime = New-UpdateRuntime -Name 'update-progress-off'
        $plain = Invoke-Cli -Runtime $plainRuntime -Arguments @('update', '--id', 'Mock.One', '--json')
        Assert-True ($plain.ExitCode -eq 0 -and $plain.StdErr.Trim().Length -eq 0) "Without --progress stderr must stay empty: $($plain.StdErr)"
        $null = ConvertFrom-BareJson -Text $plain.StdOut -Label 'update --json without progress'
    }

    Invoke-Test 'update --json reports all-filtered queue as visible no_updates with exit 1' {
        $filteredRuntime = New-UpdateRuntime -Name 'update-all-filtered-queue'
        $today = Get-Date -Format 'yyyy-MM-dd'
        $future = [DateTime]::UtcNow.AddHours(2).ToString('o')
        $excluded = New-CliQueueItem -Id 'Microsoft.VCRedist.2015+.x64' -Name 'VCRedist'
        Write-JsonFile -Path (Join-Path $filteredRuntime 'state.json') -Object ([pscustomobject]@{
            schemaVersion = 1; updatedAtUtc = [DateTime]::UtcNow.ToString('o'); phase = 'idle'
            monitor = [pscustomobject]@{ processId = $null; startedAtUtc = $null; lastHeartbeatAt = $null; lastCycleAtUtc = $null; running = $false }
            queue = @($excluded); lastFullRunDate = $today; nextDiscoveryAtUtc = $future
        })
        $filteredResult = Invoke-Cli -Runtime $filteredRuntime -Arguments @('update', '--json')
        Assert-True ($filteredResult.ExitCode -eq 1) "All-filtered queue update should exit 1, got $($filteredResult.ExitCode): $($filteredResult.StdErr)"
        $filteredResponse = ConvertFrom-BareJson -Text $filteredResult.StdOut -Label 'update --json all filtered queue'
        Assert-True ([string]$filteredResponse.Outcome -eq 'no_updates' -and -not [bool]$filteredResponse.Success) "All-filtered queue must not report completed success, got $($filteredResponse.Outcome)/$($filteredResponse.Success)."
        Assert-True ([int]$filteredResponse.Processed -eq 0 -and [int]$filteredResponse.SkippedCount -eq 1 -and [bool]$filteredResponse.AllSkipped) 'All-filtered queue skip visibility mismatch.'
        Assert-True ([string]@($filteredResponse.Skipped)[0].ReasonCode -eq 'excluded_id') 'All-filtered queue skipped reason mismatch.'
        Assert-True (@($filteredResponse.Reasons) -contains 'excluded_id') 'All-filtered queue reasons missing excluded_id.'
        $stateAfter = Read-JsonFileForTest -Path (Join-Path $filteredRuntime 'state.json')
        Assert-True (@($stateAfter.queue).Count -eq 0) 'Filtered queue item should be removed after being reported as skipped.'
    }
}
catch {
    $script:Failed++
    $script:Failures.Add(("Harness error: " + $_.Exception.Message))
    Write-Host ("[FAIL] Harness error: " + $_.Exception.Message)
}
finally {
    if ($KeepTemporary) {
        Write-Host ("Temporary test directory kept: " + $tempBase)
    }
    elseif (Test-Path -LiteralPath $tempBase) {
        $resolvedTemp = [IO.Path]::GetFullPath($tempBase)
        $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        if ($resolvedTemp.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $resolvedTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Host ""
Write-Host ("CLI tests passed: {0}; failed: {1}" -f $script:Passed, $script:Failed)
if ($script:Failed -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host $failure }
    exit 1
}
exit 0
