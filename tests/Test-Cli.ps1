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
        $mockPath = Join-Path $runtime 'modules\SilentUpdate\Private\ZzCliTestMock.ps1'
        [IO.File]::WriteAllText($mockPath, $mockScript, $script:Utf8NoBom)
    }
    return $runtime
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
