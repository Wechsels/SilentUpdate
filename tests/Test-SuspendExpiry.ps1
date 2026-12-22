[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force

$tempBase = Join-Path ([IO.Path]::GetTempPath()) ('SilentUpdate-SuspendExpiry-' + [Guid]::NewGuid().ToString('N'))
$utf8 = New-Object Text.UTF8Encoding($false)
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$cscript = Join-Path $env:SystemRoot 'System32\cscript.exe'
$checks = 0
$failures = New-Object 'System.Collections.Generic.List[string]'

function Check {
    param([bool]$Condition, [string]$Name)
    $script:checks++
    if ($Condition) { Write-Host "PASS $Name" }
    else {
        $script:failures.Add($Name)
        Write-Host "FAIL $Name"
    }
}

function New-TestRoot {
    param([string]$Name)
    $root = Join-Path $tempBase $Name
    [void](New-Item -ItemType Directory -Path $root -Force)
    Copy-Item -LiteralPath (Join-Path $projectRoot 'resources') -Destination (Join-Path $root 'resources') -Recurse -Force
    Initialize-SUEnvironment -RootPath $root
    Initialize-SUDirectories
    Write-SUDefaultConfigIfMissing
    return $root
}

function Set-SuspendMaxHours {
    param([string]$Root, [double]$Hours)
    $path = Join-Path $Root 'config.json'
    $config = [IO.File]::ReadAllText($path, $utf8) | ConvertFrom-Json
    $prop = $config.monitor.PSObject.Properties['suspendMaxHours']
    if ($null -eq $prop) {
        $config.monitor | Add-Member -NotePropertyName suspendMaxHours -NotePropertyValue $Hours
    }
    else {
        $prop.Value = $Hours
    }
    [IO.File]::WriteAllText($path, ($config | ConvertTo-Json -Depth 12), $utf8)
}

function Write-MarkerText {
    param([string]$Path, [string]$Text, [int]$AgeHours = 0)
    [IO.File]::WriteAllText($Path, $Text, $utf8)
    if ($AgeHours -gt 0) {
        [IO.File]::SetLastWriteTimeUtc($Path, [DateTime]::UtcNow.AddHours(-$AgeHours))
    }
}

try {
    [void](New-Item -ItemType Directory -Path $tempBase -Force)

    # 1. Default formatted marker lifecycle and expiry logging.
    $root = New-TestRoot 'default'
    Check (-not (Test-SUMonitorSuspended)) 'no marker means not suspended'
    $markerPath = Join-Path $root 'monitor.suspended'
    [void](Set-SUMonitorSuspendMarker -RootPath $root)
    $content = [IO.File]::ReadAllText($markerPath, $utf8)
    Check ($content -match '(?m)^format=1\s*$' -and $content -match '(?m)^maxHours=168\s*$' -and
        $content -match '(?m)^suspendedAtUtc=.+Z\s*$' -and $content -match '(?m)^expiresAtUtc=.+Z\s*$') 'new marker has format, timestamps and maxHours'
    $info = Get-SUMonitorSuspendMarkerInfo -Path $markerPath -RootPath $root
    Check ($info.Exists -and $info.Suspended -and -not $info.Expired -and $info.FormatVersion -eq 1) 'fresh marker is suspended'
    Check ($null -ne $info.ExpiresAtUtc -and
        $info.ExpiresAtUtc -gt [DateTime]::UtcNow.AddHours(167.5) -and
        $info.ExpiresAtUtc -lt [DateTime]::UtcNow.AddHours(168.5)) 'default expiry is 168 hours'
    Check (Test-SUMonitorSuspended) 'Test-SUMonitorSuspended uses the new expiry-aware logic'
    [IO.File]::Delete($markerPath)

    $expiredText = "format=1`r`nsuspendedAtUtc=$([DateTime]::UtcNow.AddDays(-2).ToString('o'))`r`nexpiresAtUtc=$([DateTime]::UtcNow.AddDays(-1).ToString('o'))`r`nmaxHours=24`r`n"
    Write-MarkerText -Path $markerPath -Text $expiredText
    Check (-not (Test-SUMonitorSuspended)) 'expired formatted marker is treated as resumed'
    Check (-not [IO.File]::Exists($markerPath)) 'expired marker is deleted on detection'
    $logPath = Join-Path $root 'logs\silentupdate.log'
    $logText = if ([IO.File]::Exists($logPath)) { [IO.File]::ReadAllText($logPath, $utf8) } else { '' }
    Check ($logText.Contains('monitor_suspend_expired')) 'expiry recovery is logged'

    # 2. Legacy zero-byte and timestamp markers remain valid until the default window passes.
    Write-MarkerText -Path $markerPath -Text ''
    Check (Test-SUMonitorSuspended) 'legacy zero-byte marker is still recognized as suspended'
    [IO.File]::SetLastWriteTimeUtc($markerPath, [DateTime]::UtcNow.AddHours(-169))
    Check (-not (Test-SUMonitorSuspended)) 'stale legacy zero-byte marker expires'
    Check (-not [IO.File]::Exists($markerPath)) 'stale legacy marker is deleted'
    Write-MarkerText -Path $markerPath -Text ([DateTime]::UtcNow.ToString('o'))
    Check (Test-SUMonitorSuspended) 'legacy timestamp-content marker is still recognized as suspended'
    [IO.File]::Delete($markerPath)

    # 3. Configurable suspendMaxHours, including 0 = never expire.
    $neverRoot = New-TestRoot 'never'
    Set-SuspendMaxHours -Root $neverRoot -Hours 0
    Initialize-SUEnvironment -RootPath $neverRoot
    $neverMarker = Join-Path $neverRoot 'monitor.suspended'
    [void](Set-SUMonitorSuspendMarker -RootPath $neverRoot)
    $neverContent = [IO.File]::ReadAllText($neverMarker, $utf8)
    Check ($neverContent -match '(?m)^expiresAtUtc=never\s*$' -and $neverContent -match '(?m)^maxHours=0\s*$') 'suspendMaxHours=0 writes never-expiring marker'
    [IO.File]::SetLastWriteTimeUtc($neverMarker, [DateTime]::UtcNow.AddDays(-30))
    $neverInfo = Get-SUMonitorSuspendMarkerInfo -Path $neverMarker -RootPath $neverRoot
    Check ($neverInfo.Suspended -and $neverInfo.NeverExpires -and -not $neverInfo.Expired) 'never-expiring marker stays suspended'
    Check (Test-SUMonitorSuspended) 'never-expiring marker recognized by Test-SUMonitorSuspended'
    [IO.File]::Delete($neverMarker)

    $shortRoot = New-TestRoot 'short'
    Set-SuspendMaxHours -Root $shortRoot -Hours 2
    Initialize-SUEnvironment -RootPath $shortRoot
    $shortMarker = Join-Path $shortRoot 'monitor.suspended'
    [void](Set-SUMonitorSuspendMarker -RootPath $shortRoot)
    $shortInfo = Get-SUMonitorSuspendMarkerInfo -Path $shortMarker -RootPath $shortRoot
    Check ((Test-SUMonitorSuspended) -and $shortInfo.MaxHours -eq 2 -and
        $shortInfo.ExpiresAtUtc -lt [DateTime]::UtcNow.AddHours(2.5)) 'configured suspendMaxHours=2 applies to new marker'
    [IO.File]::Delete($shortMarker)
    Write-MarkerText -Path $shortMarker -Text '' -AgeHours 3
    Check (-not (Test-SUMonitorSuspended)) 'configured suspendMaxHours applies to legacy marker'

    # 4. set-monitor.ps1, start-hidden.vbs and monitor.ps1 share the same marker semantics.
    $runtime = Join-Path $tempBase 'runtime'
    [void](New-Item -ItemType Directory -Path $runtime -Force)
    Copy-Item -LiteralPath (Join-Path $projectRoot 'src') -Destination (Join-Path $runtime 'src') -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $projectRoot 'scripts') -Destination (Join-Path $runtime 'scripts') -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $projectRoot 'resources') -Destination (Join-Path $runtime 'resources') -Recurse -Force
    Initialize-SUEnvironment -RootPath $runtime
    Initialize-SUDirectories
    Write-SUDefaultConfigIfMissing
    $setMonitor = Join-Path $runtime 'scripts\set-monitor.ps1'
    & $ps -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $setMonitor suspend
    Check ($LASTEXITCODE -eq 0) 'set-monitor suspend succeeds'
    $runtimeMarker = Join-Path $runtime 'monitor.suspended'
    $runtimeContent = [IO.File]::ReadAllText($runtimeMarker, $utf8)
    Check ([IO.File]::Exists($runtimeMarker) -and $runtimeContent -match '(?m)^format=1\s*$' -and $runtimeContent -match '(?m)^maxHours=168\s*$') 'set-monitor writes expiring marker format'

    $vbs = Join-Path $runtime 'scripts\start-hidden.vbs'
    $launchedPath = Join-Path $runtime 'vbs-launched.txt'
    $realMonitor = Join-Path $runtime 'scripts\monitor.ps1'
    $realMonitorText = [IO.File]::ReadAllText($realMonitor, $utf8)
    $stub = @'
$marker = Join-Path (Split-Path -Parent $PSScriptRoot) 'vbs-launched.txt'
Add-Content -Path $marker -Value 'launched'
exit 0
'@
    [IO.File]::WriteAllText($realMonitor, $stub, $utf8)
    try {
        if ([IO.File]::Exists($launchedPath)) { [IO.File]::Delete($launchedPath) }
        & $cscript //nologo $vbs | Out-Null
        Check ($LASTEXITCODE -eq 0 -and [IO.File]::Exists($launchedPath)) 'start-hidden defers marker checks to monitor while formatted marker is active'

        $expiredRuntime = "format=1`r`nsuspendedAtUtc=$([DateTime]::UtcNow.AddHours(-3).ToString('o'))`r`nexpiresAtUtc=$([DateTime]::UtcNow.AddHours(-1).ToString('o'))`r`nmaxHours=2`r`n"
        Write-MarkerText -Path $runtimeMarker -Text $expiredRuntime -AgeHours 2
        if ([IO.File]::Exists($launchedPath)) { [IO.File]::Delete($launchedPath) }
        & $cscript //nologo $vbs | Out-Null
        Check ($LASTEXITCODE -eq 0 -and [IO.File]::Exists($launchedPath)) 'start-hidden launches monitor after marker expires'

        $neverRuntime = "format=1`r`nsuspendedAtUtc=$([DateTime]::UtcNow.AddDays(-10).ToString('o'))`r`nexpiresAtUtc=never`r`nmaxHours=0`r`n"
        Write-MarkerText -Path $runtimeMarker -Text $neverRuntime -AgeHours 240
        if ([IO.File]::Exists($launchedPath)) { [IO.File]::Delete($launchedPath) }
        & $cscript //nologo $vbs | Out-Null
        Check ($LASTEXITCODE -eq 0 -and [IO.File]::Exists($launchedPath)) 'start-hidden defers never-expiring marker handling to monitor'

        Write-MarkerText -Path $runtimeMarker -Text '' -AgeHours 200
        if ([IO.File]::Exists($launchedPath)) { [IO.File]::Delete($launchedPath) }
        & $cscript //nologo $vbs | Out-Null
        Check ($LASTEXITCODE -eq 0 -and [IO.File]::Exists($launchedPath)) 'start-hidden launches monitor for stale legacy marker'
    }
    finally {
        [IO.File]::WriteAllText($realMonitor, $realMonitorText, $utf8)
    }

    # 5. Expired marker makes the real monitor start and log recovery; active marker still suppresses it.
    $configPath = Join-Path $runtime 'config.json'
    $config = [IO.File]::ReadAllText($configPath, $utf8) | ConvertFrom-Json
    $config.monitor.idleThresholdMinutes = 10080
    $config.monitor.startupDelaySeconds = 0
    $config.monitor.intervalSeconds = 1
    $config.schedule.window.enabled = $false
    [IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Depth 12), $utf8)
    Initialize-SUEnvironment -RootPath $runtime

    Write-MarkerText -Path $runtimeMarker -Text $expiredRuntime -AgeHours 2
    $process = Start-Process -FilePath $ps -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $realMonitor + '"'), '-Once')
    $exited = $process.WaitForExit(45000)
    if (-not $exited) { try { $process.Kill() } catch { } }
    $exit = if ($exited) { $process.ExitCode } else { -1 }
    $replyLog = Join-Path $runtime 'logs\silentupdate.log'
    $replyLogText = if ([IO.File]::Exists($replyLog)) { [IO.File]::ReadAllText($replyLog, $utf8) } else { '' }
    Check ($exited -and $exit -eq 0) 'monitor -Once exits cleanly with expired marker'
    Check (-not [IO.File]::Exists($runtimeMarker)) 'monitor deletes expired marker and resumes'
    Check ($replyLogText.Contains('monitor_suspend_expired') -and $replyLogText.Contains('monitor_started')) 'monitor logs expiry recovery and start'

    [void](Set-SUMonitorSuspendMarker -RootPath $runtime)
    $beforeLength = if ([IO.File]::Exists($replyLog)) { (New-Object IO.FileInfo($replyLog)).Length } else { 0L }
    $p2 = Start-Process -FilePath $ps -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $realMonitor + '"'), '-Once')
    $exited2 = $p2.WaitForExit(30000)
    if (-not $exited2) { try { $p2.Kill() } catch { } }
    $exit2 = if ($exited2) { $p2.ExitCode } else { -1 }
    $afterLength = if ([IO.File]::Exists($replyLog)) { (New-Object IO.FileInfo($replyLog)).Length } else { 0L }
    Check ($exited2 -and $exit2 -eq 0 -and [IO.File]::Exists($runtimeMarker) -and $afterLength -eq $beforeLength) 'active marker still suppresses monitor startup'
}
catch {
    $failures.Add('exception: ' + $_.Exception.Message)
    Write-Host ('FAIL exception: ' + $_.Exception.Message)
}
finally {
    try { Initialize-SUEnvironment -RootPath $projectRoot } catch { }
    if (Test-Path -LiteralPath $tempBase) {
        $resolved = [IO.Path]::GetFullPath($tempBase)
        $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        if ($resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Host ("checks=$checks failures=$($failures.Count)")
if ($failures.Count -gt 0) {
    foreach ($failure in $failures) { Write-Host ("FAILED: " + $failure) }
    exit 1
}
exit 0
