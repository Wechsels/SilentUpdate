$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force
Initialize-SUEnvironment -RootPath $projectRoot
$script:Module = Get-Module SilentUpdate

# Safety net: this suite must never register or modify a real scheduled task.
& $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'Register-ScheduledTask' {
    throw 'Unexpected real Register-ScheduledTask call during isolated Test-Upgrade.'
}

$expectedVersion = [string]$script:Module.Version

$tempBase = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdateUpgradeTests-$PID-" + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempBase -Force)
$script:Junctions = New-Object 'System.Collections.Generic.List[string]'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Throws {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Action,
        [string]$Pattern,
        [Parameter(Mandatory = $true)][string]$Message
    )
    $threw = $false
    $actual = $null
    try {
        & $Action | Out-Null
    }
    catch {
        $threw = $true
        $actual = $_.Exception.Message
    }
    if (-not $threw) { throw $Message }
    if (-not [string]::IsNullOrWhiteSpace($Pattern) -and $actual -notmatch $Pattern) {
        throw ("$Message (actual error: $actual)")
    }
    return $actual
}

function Get-UpgradeModuleFunctionBody {
    param([string]$Name)
    return (& $script:Module { param($n) (Get-Item ("function:" + $n)).ScriptBlock } $Name)
}

function Set-UpgradeModuleFunction {
    param([string]$Name, [scriptblock]$Body)
    & $script:Module { param($n, $b) Set-Item -Path ("function:" + $n) -Value $b } $Name $Body
}

function Read-JsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    return ([IO.File]::ReadAllText($Path, (New-Object Text.UTF8Encoding($false))) | ConvertFrom-Json)
}

function Write-JsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object]$Object,
        [int]$Depth = 20
    )
    $json = $Object | ConvertTo-Json -Depth $Depth
    [IO.File]::WriteAllText($Path, $json, (New-Object Text.UTF8Encoding($false)))
}

function Invoke-IsolatedInstall {
    param(
        [Parameter(Mandatory = $true)][string]$RuntimeRoot,
        [Parameter(Mandatory = $true)][string]$CommandDirectory
    )
    Initialize-SUEnvironment -RootPath $projectRoot
    return (Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $RuntimeRoot -CommandDirectory $CommandDirectory -TaskName '' -NoTask)
}

function Invoke-IsolatedUninstall {
    param([Parameter(Mandatory = $true)][string]$RuntimeRoot)
    Initialize-SUEnvironment -RootPath $projectRoot
    return (Remove-SUDeployment -RuntimeRoot $RuntimeRoot -TaskName '')
}

function New-TestJunction {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Target)
    [void](New-Item -ItemType Junction -Path $Path -Target $Target -ErrorAction Stop)
    $script:Junctions.Add($Path)
}

function Remove-TestJunctions {
    foreach ($junction in @($script:Junctions)) {
        if (Test-Path -LiteralPath $junction) {
            try { [IO.Directory]::Delete($junction, $false) }
            catch {
                try { & cmd.exe /c rmdir "`"$junction`"" | Out-Null } catch { }
            }
        }
    }
    $script:Junctions.Clear()
}

function Add-FixtureData {
    param(
        [Parameter(Mandatory = $true)][string]$RuntimeRoot,
        [Parameter(Mandatory = $true)][string]$Stamp,
        [bool]$StopRequested = $false
    )
    $configPath = Join-Path $RuntimeRoot 'config.json'
    $statePath = Join-Path $RuntimeRoot 'state.json'
    $historyPath = Join-Path $RuntimeRoot 'history.json'
    $controlPath = Join-Path $RuntimeRoot 'control.json'
    $pauseUntil = "2035-06-07T08:09:10.0000000Z"
    $pausedAt = "2035-06-01T01:02:03.0000000Z"

    $config = Read-JsonFile -Path $configPath
    $config.monitor.idleThresholdMinutes = 17
    $config.winget.packageTimeoutMinutes = 33
    $config | Add-Member -NotePropertyName userNote -NotePropertyValue ("keep-config-" + $Stamp) -Force
    Write-JsonFile -Path $configPath -Object $config

    $state = [pscustomobject]@{
        schemaVersion = 1
        phase = 'idle'
        queue = @(
            [pscustomobject]@{
                packageId = ('Vendor.Sample.' + $Stamp)
                name = 'Sample App'
                source = 'winget'
                status = 'pending'
                attempts = 2
                extra = [pscustomobject]@{ channel = 'stable'; keep = $Stamp }
            }
        )
        lastSkipped = @(
            [pscustomobject]@{ packageId = 'Vendor.Skip'; reasonCode = 'paused'; reason = 'keep' }
        )
        activePackage = [pscustomobject]@{ packageId = ('Vendor.Active.' + $Stamp); pid = 4242 }
    }
    Write-JsonFile -Path $statePath -Object $state

    $history = [pscustomobject]@{
        schemaVersion = 1
        entries = @(
            [pscustomobject]@{
                timestampUtc = '2034-01-01T00:00:00.0000000Z'
                runId = ('run-' + $Stamp)
                packageId = ('Vendor.History.' + $Stamp)
                status = 'success'
                note = ('keep-history-' + $Stamp)
            }
        )
    }
    Write-JsonFile -Path $historyPath -Object $history

    $control = Read-JsonFile -Path $controlPath
    $control | Add-Member -NotePropertyName manualPaused -NotePropertyValue $true -Force
    $control | Add-Member -NotePropertyName pausedAtUtc -NotePropertyValue $pausedAt -Force
    $control | Add-Member -NotePropertyName pauseReason -NotePropertyValue ('user_pause_' + $Stamp) -Force
    $control | Add-Member -NotePropertyName pauseUntilUtc -NotePropertyValue $pauseUntil -Force
    $control | Add-Member -NotePropertyName stopRequested -NotePropertyValue $StopRequested -Force
    if ($StopRequested) {
        $control | Add-Member -NotePropertyName stopRequestedAtUtc -NotePropertyValue '2035-05-01T00:00:00.0000000Z' -Force
    }
    else {
        $control | Add-Member -NotePropertyName stopRequestedAtUtc -NotePropertyValue $null -Force
    }
    Write-JsonFile -Path $controlPath -Object $control

    return [pscustomobject]@{
        PauseUntilUtc   = $pauseUntil
        PausedAtUtc     = $pausedAt
        PauseReason     = ('user_pause_' + $Stamp)
        ConfigRaw       = [IO.File]::ReadAllText($configPath)
        StateRaw        = [IO.File]::ReadAllText($statePath)
        HistoryRaw      = [IO.File]::ReadAllText($historyPath)
        ConfigPath      = $configPath
        StatePath       = $statePath
        HistoryPath     = $historyPath
        ControlPath     = $controlPath
    }
}

function Assert-ControlPreserved {
    param(
        [Parameter(Mandatory = $true)][string]$RuntimeRoot,
        [Parameter(Mandatory = $true)][object]$Fixture,
        [bool]$ExpectedStopRequested = $false
    )
    $control = Read-JsonFile -Path (Join-Path $RuntimeRoot 'control.json')
    Assert-True ([bool]$control.manualPaused -eq $true) 'manualPaused was not preserved.'
    Assert-True ([string]$control.pauseUntilUtc -eq $Fixture.PauseUntilUtc) 'pauseUntilUtc was not preserved.'
    Assert-True ([string]$control.pauseReason -eq $Fixture.PauseReason) 'pauseReason was not preserved.'
    Assert-True ([string]$control.pausedAtUtc -eq $Fixture.PausedAtUtc) 'pausedAtUtc was not preserved.'
    Assert-True ([bool]$control.stopRequested -eq $ExpectedStopRequested) "stopRequested expected $ExpectedStopRequested but was $($control.stopRequested)."
}

try {
    Write-Host 'Test 1: upgrade preserves settings, queue, history and pause state'

    $runtime1 = Join-Path $tempBase 'runtime-primary'
    $bin1 = Join-Path $tempBase 'bin-primary'
    $first = Invoke-IsolatedInstall -RuntimeRoot $runtime1 -CommandDirectory $bin1
    Assert-True ($first.RuntimeRoot -eq [IO.Path]::GetFullPath($runtime1)) 'Install returned unexpected runtime root.'
    Assert-True (Test-Path -LiteralPath $first.CommandPath -PathType Leaf) 'CLI shim was not created.'
    $metadata1 = Read-JsonFile -Path (Join-Path $runtime1 'install.json')
    Assert-True ([string]$metadata1.product -eq 'SilentUpdate') 'install.json product mismatch.'
    Assert-True ([string]$metadata1.runtimeRoot -eq [IO.Path]::GetFullPath($runtime1)) 'install.json runtimeRoot mismatch.'
    Assert-True ([string]$metadata1.version -eq $expectedVersion) "install.json version '$($metadata1.version)' does not match module version '$expectedVersion'."
    Assert-True ([string]$metadata1.runLevel -eq 'Limited' -and [bool]$metadata1.elevated -eq $false) 'install.json should record Limited runLevel and elevated=false by default.'
    Assert-True (Test-Path -LiteralPath (Join-Path $runtime1 'scripts\silentupdate.ps1')) 'CLI script missing after install.'
    $shimText1 = [IO.File]::ReadAllText($first.CommandPath)
    Assert-True ($shimText1 -match 'SilentUpdate CLI shim') 'Shim marker missing.'
    Assert-True ($shimText1.IndexOf([IO.Path]::GetFullPath($runtime1), [StringComparison]::OrdinalIgnoreCase) -ge 0) 'Shim does not reference runtime.'

    $fixture1 = Add-FixtureData -RuntimeRoot $runtime1 -Stamp 'A'
    $oldModuleMarker = Join-Path $runtime1 'modules\SilentUpdate\Private\Cli.ps1'
    [IO.File]::AppendAllText($oldModuleMarker, "`r`n# old-module-marker`r`n", (New-Object Text.UTF8Encoding($false)))

    $second = Invoke-IsolatedInstall -RuntimeRoot $runtime1 -CommandDirectory $bin1
    Assert-True ($second.CommandPath -eq $first.CommandPath) 'Upgrade changed CLI shim path.'
    Assert-True ([IO.File]::ReadAllText($oldModuleMarker) -notmatch 'old-module-marker') 'Upgrade did not replace runtime program files.'
    Assert-True ([IO.File]::ReadAllText($fixture1.ConfigPath) -eq $fixture1.ConfigRaw) 'Upgrade modified config.json.'
    Assert-True ([IO.File]::ReadAllText($fixture1.StatePath) -eq $fixture1.StateRaw) 'Upgrade modified state.json (queue).'
    Assert-True ([IO.File]::ReadAllText($fixture1.HistoryPath) -eq $fixture1.HistoryRaw) 'Upgrade modified history.json.'
    Assert-ControlPreserved -RuntimeRoot $runtime1 -Fixture $fixture1 -ExpectedStopRequested $false
    $metadata2 = Read-JsonFile -Path (Join-Path $runtime1 'install.json')
    Assert-True ([string]$metadata2.version -eq $expectedVersion) 'Upgrade changed metadata version unexpectedly.'
    $uninstalled1 = Invoke-IsolatedUninstall -RuntimeRoot $runtime1
    Assert-True ($uninstalled1.RuntimeRemoved -and -not (Test-Path -LiteralPath $runtime1)) 'Uninstall did not remove primary runtime.'
    Assert-True ($uninstalled1.ShimRemoved -and -not (Test-Path -LiteralPath $first.CommandPath)) 'Uninstall did not remove owned shim.'
    Write-Host '[PASS] upgrade preserves settings, queue, history and pause state'

    Write-Host 'Test 2: failed upgrade restores stop flag and keeps data and external target intact'

    $runtime2 = Join-Path $tempBase 'runtime-upgrade-fail'
    $bin2 = Join-Path $tempBase 'bin-upgrade-fail'
    $null = Invoke-IsolatedInstall -RuntimeRoot $runtime2 -CommandDirectory $bin2
    $fixture2 = Add-FixtureData -RuntimeRoot $runtime2 -Stamp 'B' -StopRequested $false
    $metadata2 = Join-Path $runtime2 'install.json'
    $metadata2Raw = [IO.File]::ReadAllText($metadata2)
    $decoy = Join-Path $tempBase 'decoy-target'
    [void](New-Item -ItemType Directory -Path $decoy -Force)
    $decoyKeep = Join-Path $decoy 'keep.txt'
    [IO.File]::WriteAllText($decoyKeep, 'do-not-delete', (New-Object Text.UTF8Encoding($false)))
    $moduleDir = Join-Path $runtime2 'modules\SilentUpdate'
    Remove-Item -LiteralPath $moduleDir -Recurse -Force
    New-TestJunction -Path $moduleDir -Target $decoy

    Assert-Throws -Action { Invoke-IsolatedInstall -RuntimeRoot $runtime2 -CommandDirectory $bin2 } -Pattern 'reparse' -Message 'Upgrade into reparse point should be refused.'
    Assert-True ((Test-Path -LiteralPath $decoyKeep -PathType Leaf) -and ([IO.File]::ReadAllText($decoyKeep) -eq 'do-not-delete')) 'Upgrade failure damaged external junction target.'
    Assert-True (@(Get-ChildItem -LiteralPath $decoy -Force).Count -eq 1) 'Upgrade wrote into external junction target.'
    Assert-True ([IO.File]::ReadAllText($metadata2) -eq $metadata2Raw) 'Upgrade failure changed install.json.'
    Assert-True ([IO.File]::ReadAllText($fixture2.ConfigPath) -eq $fixture2.ConfigRaw) 'Upgrade failure changed config.json.'
    Assert-True ([IO.File]::ReadAllText($fixture2.StatePath) -eq $fixture2.StateRaw) 'Upgrade failure changed state.json.'
    Assert-True ([IO.File]::ReadAllText($fixture2.HistoryPath) -eq $fixture2.HistoryRaw) 'Upgrade failure changed history.json.'
    Assert-True (Test-Path -LiteralPath (Join-Path $runtime2 'scripts\silentupdate.ps1')) 'Upgrade failure removed existing scripts.'
    Assert-True (Test-Path -LiteralPath (Join-Path $bin2 'silentupdate.cmd')) 'Upgrade failure removed existing shim.'
    Assert-ControlPreserved -RuntimeRoot $runtime2 -Fixture $fixture2 -ExpectedStopRequested $false

    Remove-TestJunctions
    $uninstalled2 = Invoke-IsolatedUninstall -RuntimeRoot $runtime2
    Assert-True ($uninstalled2.RuntimeRemoved) 'Runtime 2 was not removed after junction cleanup.'
    Write-Host '[PASS] failed upgrade restores stop flag and keeps data and external target intact'

    Write-Host 'Test 3: install refuses unowned, protected and conflicting targets'

    $userDir = Join-Path $tempBase 'user-owned-dir'
    [void](New-Item -ItemType Directory -Path (Join-Path $userDir 'scripts') -Force)
    $userScript = Join-Path $userDir 'scripts\keep.txt'
    $userData = Join-Path $userDir 'personal.dat'
    [IO.File]::WriteAllText($userScript, 'user-script', (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText($userData, 'user-data', (New-Object Text.UTF8Encoding($false)))
    Assert-Throws -Action { Invoke-IsolatedInstall -RuntimeRoot $userDir -CommandDirectory (Join-Path $tempBase 'bin-user-dir') } -Pattern 'non-empty|SilentUpdate' -Message 'Install must refuse unowned non-empty directory.'
    Assert-True ([IO.File]::ReadAllText($userScript) -eq 'user-script') 'Install touched foreign scripts directory.'
    Assert-True ([IO.File]::ReadAllText($userData) -eq 'user-data') 'Install touched foreign personal file.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $userDir 'install.json'))) 'Install wrote metadata into foreign directory.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $userDir 'config.json'))) 'Install wrote config into foreign directory.'

    Assert-Throws -Action { Assert-SUProtectedRuntimePath -RuntimeRoot ([Environment]::GetFolderPath('UserProfile')) } -Pattern 'protected' -Message 'User profile must be protected.'
    Assert-Throws -Action { Assert-SUProtectedRuntimePath -RuntimeRoot ([Environment]::GetFolderPath('CommonApplicationData')) } -Pattern 'protected' -Message 'ProgramData root must be protected.'
    Assert-Throws -Action { Assert-SUProtectedRuntimePath -RuntimeRoot ([IO.Path]::GetPathRoot($tempBase)) } -Pattern 'protected' -Message 'Drive root must be protected.'
    Assert-Throws -Action { Assert-SUProtectedRuntimePath -RuntimeRoot (Split-Path -Parent ([Environment]::GetFolderPath('UserProfile'))) } -Pattern 'protected' -Message 'Parent of user profile must be protected.'
    Assert-Throws -Action { Assert-SUProtectedRuntimePath -RuntimeRoot ([Environment]::GetFolderPath('Windows')) } -Pattern 'protected|Windows' -Message 'Windows directory must be protected.'

    $emptyRuntime = Join-Path $tempBase 'runtime-empty-existing'
    [void](New-Item -ItemType Directory -Path $emptyRuntime -Force)
    $emptyInstall = Invoke-IsolatedInstall -RuntimeRoot $emptyRuntime -CommandDirectory (Join-Path $tempBase 'bin-empty')
    Assert-True (Test-Path -LiteralPath (Join-Path $emptyRuntime 'install.json')) 'Install should allow an existing empty directory.'
    $emptyUninstall = Invoke-IsolatedUninstall -RuntimeRoot $emptyRuntime
    Assert-True ($emptyUninstall.RuntimeRemoved) 'Empty existing runtime was not uninstalled.'

    $foreignBin = Join-Path $tempBase 'bin-foreign-shim'
    [void](New-Item -ItemType Directory -Path $foreignBin -Force)
    $foreignShim = Join-Path $foreignBin 'silentupdate.cmd'
    [IO.File]::WriteAllText($foreignShim, '@echo off' + "`r`n" + 'echo foreign tool', (New-Object Text.UTF8Encoding($false)))
    $runtimeShimConflict = Join-Path $tempBase 'runtime-shim-conflict'
    Assert-Throws -Action { Invoke-IsolatedInstall -RuntimeRoot $runtimeShimConflict -CommandDirectory $foreignBin } -Pattern 'SilentUpdate|overwrite' -Message 'Install must refuse to overwrite a foreign command.'
    Assert-True ([IO.File]::ReadAllText($foreignShim) -match 'foreign tool') 'Install overwrote foreign shim.'
    Assert-True (-not (Test-Path -LiteralPath $runtimeShimConflict)) 'Install created runtime before rejecting foreign shim.'
    Write-Host '[PASS] install refuses unowned, protected and conflicting targets'

    Write-Host 'Test 4: uninstall protects unverified, reparse-point and foreign shim data'

    $foreignRuntime = Join-Path $tempBase 'runtime-foreign-product'
    [void](New-Item -ItemType Directory -Path (Join-Path $foreignRuntime 'scripts') -Force)
    $foreignFile = Join-Path $foreignRuntime 'scripts\personal.txt'
    [IO.File]::WriteAllText($foreignFile, 'personal', (New-Object Text.UTF8Encoding($false)))
    Write-JsonFile -Path (Join-Path $foreignRuntime 'install.json') -Object ([pscustomobject]@{
        product = 'OtherApp'; runtimeRoot = $foreignRuntime; taskName = ''; commandPath = ''
    })
    Assert-Throws -Action { Invoke-IsolatedUninstall -RuntimeRoot $foreignRuntime } -Pattern 'invalid' -Message 'Uninstall must refuse foreign product runtime.'
    Assert-True ([IO.File]::ReadAllText($foreignFile) -eq 'personal') 'Uninstall touched foreign product data.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $foreignRuntime 'control.json'))) 'Uninstall modified control.json of foreign product.'

    $mismatchRuntime = Join-Path $tempBase 'runtime-root-mismatch'
    [void](New-Item -ItemType Directory -Path $mismatchRuntime -Force)
    $mismatchFile = Join-Path $mismatchRuntime 'personal.txt'
    [IO.File]::WriteAllText($mismatchFile, 'mismatch-data', (New-Object Text.UTF8Encoding($false)))
    Write-JsonFile -Path (Join-Path $mismatchRuntime 'install.json') -Object ([pscustomobject]@{
        product = 'SilentUpdate'; runtimeRoot = (Join-Path $tempBase 'somewhere-else'); taskName = ''; commandPath = ''
    })
    Assert-Throws -Action { Invoke-IsolatedUninstall -RuntimeRoot $mismatchRuntime } -Pattern 'runtimeRoot|match' -Message 'Uninstall must refuse runtimeRoot mismatch.'
    Assert-True ([IO.File]::ReadAllText($mismatchFile) -eq 'mismatch-data') 'Uninstall touched mismatched runtime data.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $mismatchRuntime 'control.json'))) 'Uninstall modified control.json before validating metadata.'

    $noMetaRuntime = Join-Path $tempBase 'runtime-no-metadata'
    [void](New-Item -ItemType Directory -Path $noMetaRuntime -Force)
    $noMetaFile = Join-Path $noMetaRuntime 'personal.txt'
    [IO.File]::WriteAllText($noMetaFile, 'no-meta', (New-Object Text.UTF8Encoding($false)))
    Assert-Throws -Action { Invoke-IsolatedUninstall -RuntimeRoot $noMetaRuntime } -Pattern 'missing or invalid' -Message 'Uninstall must refuse directory without install.json.'
    Assert-True ([IO.File]::ReadAllText($noMetaFile) -eq 'no-meta') 'Uninstall touched directory without metadata.'

    $junctionTarget = Join-Path $tempBase 'junction-uninstall-target'
    [void](New-Item -ItemType Directory -Path (Join-Path $junctionTarget 'scripts') -Force)
    $junctionFile = Join-Path $junctionTarget 'scripts\personal.txt'
    [IO.File]::WriteAllText($junctionFile, 'junction-target-data', (New-Object Text.UTF8Encoding($false)))
    $junctionRuntime = Join-Path $tempBase 'runtime-junction'
    Write-JsonFile -Path (Join-Path $junctionTarget 'install.json') -Object ([pscustomobject]@{
        product = 'SilentUpdate'; runtimeRoot = $junctionRuntime; taskName = ''; commandPath = ''; stopWaitSeconds = 1
    })
    New-TestJunction -Path $junctionRuntime -Target $junctionTarget
    Assert-Throws -Action { Invoke-IsolatedUninstall -RuntimeRoot $junctionRuntime } -Pattern 'reparse' -Message 'Uninstall must refuse reparse point runtime.'
    Assert-True ([IO.File]::ReadAllText($junctionFile) -eq 'junction-target-data') 'Uninstall touched junction target data.'
    Assert-True (Test-Path -LiteralPath (Join-Path $junctionTarget 'install.json')) 'Uninstall touched junction target metadata.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $junctionTarget 'control.json'))) 'Uninstall modified control.json before reparse validation.'
    Remove-TestJunctions

    $runtime4 = Join-Path $tempBase 'runtime-foreign-shim-uninstall'
    $bin4 = Join-Path $tempBase 'bin-foreign-shim-uninstall'
    $null = Invoke-IsolatedInstall -RuntimeRoot $runtime4 -CommandDirectory $bin4
    $shim4 = Join-Path $bin4 'silentupdate.cmd'
    [IO.File]::WriteAllText($shim4, '@echo off' + "`r`n" + 'echo personal-shim', (New-Object Text.UTF8Encoding($false)))
    $shim4Raw = [IO.File]::ReadAllText($shim4)
    $sibling = Join-Path $tempBase 'sibling-data.txt'
    [IO.File]::WriteAllText($sibling, 'sibling', (New-Object Text.UTF8Encoding($false)))
    $uninstalled4 = Invoke-IsolatedUninstall -RuntimeRoot $runtime4
    Assert-True ($uninstalled4.RuntimeRemoved) 'Verified runtime was not removed.'
    Assert-True (-not $uninstalled4.ShimRemoved) 'Foreign shim should not be reported as removed.'
    Assert-True (Test-Path -LiteralPath $shim4 -PathType Leaf) 'Uninstall deleted foreign shim.'
    Assert-True ([IO.File]::ReadAllText($shim4) -eq $shim4Raw) 'Uninstall modified foreign shim.'
    Assert-True ([IO.File]::ReadAllText($sibling) -eq 'sibling') 'Uninstall touched sibling data.'
    Write-Host '[PASS] uninstall protects unverified, reparse-point and foreign shim data'

    Write-Host 'Test 5: failed uninstall (busy) preserves runtime, shim, settings and restores stop flag'

    $runtime5 = Join-Path $tempBase 'runtime-busy'
    $bin5 = Join-Path $tempBase 'bin-busy'
    $null = Invoke-IsolatedInstall -RuntimeRoot $runtime5 -CommandDirectory $bin5
    $fixture5 = Add-FixtureData -RuntimeRoot $runtime5 -Stamp 'C' -StopRequested $false
    $metadata5 = Join-Path $runtime5 'install.json'
    $metadata5Raw = [IO.File]::ReadAllText($metadata5)
    $shim5 = Join-Path $bin5 'silentupdate.cmd'
    $shim5Raw = [IO.File]::ReadAllText($shim5)

    $ready5 = Join-Path $tempBase 'busy-lock-ready.txt'
    $release5 = Join-Path $tempBase 'busy-lock-release.txt'
    $holder = Join-Path $PSScriptRoot 'LockHolder.ps1'
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $child = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -ArgumentList @(
        '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$holder`"",
        '-ModulePath', "`"$modulePath`"", '-RootPath', "`"$runtime5`"", '-ReadyFile', "`"$ready5`"", '-ReleaseFile', "`"$release5`""
    )
    try {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-Path -LiteralPath $ready5) -and $watch.Elapsed.TotalSeconds -lt 10) {
            if ($child.HasExited) { throw "Lock holder exited early with code $($child.ExitCode)." }
            Start-Sleep -Milliseconds 100
        }
        Assert-True (Test-Path -LiteralPath $ready5) 'Isolated lock holder did not acquire monitor lock.'
        Assert-Throws -Action { Remove-SUDeployment -RuntimeRoot $runtime5 -TaskName '' -WaitTimeoutSeconds 1 } -Pattern $null -Message 'Uninstall should fail while monitor lock is held.'
    }
    finally {
        if (-not (Test-Path -LiteralPath $release5)) {
            [IO.File]::WriteAllText($release5, 'go', (New-Object Text.UTF8Encoding($false)))
        }
        if (-not $child.HasExited) {
            try { [void]$child.WaitForExit(5000) } catch { }
        }
    }
    Assert-True (Test-Path -LiteralPath $metadata5 -PathType Leaf) 'Failed uninstall removed install.json.'
    Assert-True ([IO.File]::ReadAllText($metadata5) -eq $metadata5Raw) 'Failed uninstall modified install.json.'
    Assert-True (Test-Path -LiteralPath (Join-Path $runtime5 'scripts\silentupdate.ps1')) 'Failed uninstall removed scripts.'
    Assert-True (Test-Path -LiteralPath $shim5 -PathType Leaf) 'Failed uninstall removed shim.'
    Assert-True ([IO.File]::ReadAllText($shim5) -eq $shim5Raw) 'Failed uninstall modified shim.'
    Assert-True ([IO.File]::ReadAllText($fixture5.ConfigPath) -eq $fixture5.ConfigRaw) 'Failed uninstall modified config.json.'
    Assert-True ([IO.File]::ReadAllText($fixture5.StatePath) -eq $fixture5.StateRaw) 'Failed uninstall modified state.json.'
    Assert-True ([IO.File]::ReadAllText($fixture5.HistoryPath) -eq $fixture5.HistoryRaw) 'Failed uninstall modified history.json.'
    Assert-ControlPreserved -RuntimeRoot $runtime5 -Fixture $fixture5 -ExpectedStopRequested $false

    $uninstalled5 = Invoke-IsolatedUninstall -RuntimeRoot $runtime5
    Assert-True ($uninstalled5.RuntimeRemoved -and -not (Test-Path -LiteralPath $runtime5)) 'Runtime was not removed after lock release.'
    Assert-True ($uninstalled5.ShimRemoved -and -not (Test-Path -LiteralPath $shim5)) 'Shim was not removed after lock release.'
    Write-Host '[PASS] failed uninstall (busy) preserves runtime, shim, settings and restores stop flag'

    Write-Host 'Test 6: failed upgrade restores a pre-existing stop request without touching pause state'

    $runtime6 = Join-Path $tempBase 'runtime-stop-true'
    $bin6 = Join-Path $tempBase 'bin-stop-true'
    $null = Invoke-IsolatedInstall -RuntimeRoot $runtime6 -CommandDirectory $bin6
    $fixture6 = Add-FixtureData -RuntimeRoot $runtime6 -Stamp 'D' -StopRequested $true
    $decoy6 = Join-Path $tempBase 'decoy-6'
    [void](New-Item -ItemType Directory -Path $decoy6 -Force)
    $moduleDir6 = Join-Path $runtime6 'modules\SilentUpdate'
    Remove-Item -LiteralPath $moduleDir6 -Recurse -Force
    New-TestJunction -Path $moduleDir6 -Target $decoy6
    Assert-Throws -Action { Invoke-IsolatedInstall -RuntimeRoot $runtime6 -CommandDirectory $bin6 } -Pattern 'reparse' -Message 'Upgrade into reparse point should be refused.'
    Assert-ControlPreserved -RuntimeRoot $runtime6 -Fixture $fixture6 -ExpectedStopRequested $true
    $control6 = Read-JsonFile -Path $fixture6.ControlPath
    Assert-True ([string]$control6.stopRequestedAtUtc -eq '2035-05-01T00:00:00.0000000Z') 'Pre-existing stopRequestedAtUtc was not restored.'
    Remove-TestJunctions
    $uninstalled6 = Invoke-IsolatedUninstall -RuntimeRoot $runtime6
    Assert-True ($uninstalled6.RuntimeRemoved) 'Runtime 6 was not removed.'
    Write-Host '[PASS] failed upgrade restores a pre-existing stop request without touching pause state'

    Write-Host 'Test 7: elevation install guard rejects non-admin Highest registration before modification and metadata records mode'

    $runtime7 = Join-Path $tempBase 'runtime-elevation-guard'
    $bin7 = Join-Path $tempBase 'bin-elevation-guard'
    $null = Invoke-IsolatedInstall -RuntimeRoot $runtime7 -CommandDirectory $bin7
    Initialize-SUEnvironment -RootPath $runtime7
    $config7 = Read-SUConfig
    $config7.elevation.enabled = $true
    Write-SUJsonAtomic -Path (Get-SUPath 'config') -Object $config7
    $markerPath7 = Join-Path $runtime7 'elevation-marker.txt'
    [IO.File]::WriteAllText($markerPath7, 'keep-me', (New-Object Text.UTF8Encoding($false)))
    $configRaw7 = [IO.File]::ReadAllText((Join-Path $runtime7 'config.json'))
    $metadataRaw7 = [IO.File]::ReadAllText((Join-Path $runtime7 'install.json'))
    $originalElevated7 = Get-UpgradeModuleFunctionBody 'Test-SUElevated'
    $taskName7 = "SilentUpdate-ElevGuard-$PID"
    try {
        Set-UpgradeModuleFunction 'Test-SUElevated' { return $false }
        Initialize-SUEnvironment -RootPath $projectRoot
        $expectedGuardMessage = Get-SUText 'error.elevation_required_install'
        $actualGuardMessage = Assert-Throws -Action {
            Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $runtime7 -CommandDirectory (Join-Path $tempBase 'bin-elevation-guard-refused') -TaskName $taskName7 -SkipStart
        } -Pattern '' -Message 'Elevation enabled without admin rights must reject task registration.'
        Assert-True ($actualGuardMessage -eq $expectedGuardMessage) "Install guard should use localized elevation_required message, got: $actualGuardMessage"
        Assert-True (Test-Path -LiteralPath $markerPath7 -PathType Leaf) 'Install guard modified target before rejecting.'
        Assert-True ([IO.File]::ReadAllText($markerPath7) -eq 'keep-me') 'Install guard changed marker file.'
        Assert-True ([IO.File]::ReadAllText((Join-Path $runtime7 'config.json')) -eq $configRaw7) 'Install guard changed config.json.'
        Assert-True ([IO.File]::ReadAllText((Join-Path $runtime7 'install.json')) -eq $metadataRaw7) 'Install guard changed install.json.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $tempBase 'bin-elevation-guard-refused\silentupdate.cmd'))) 'Install guard created a CLI shim before rejecting.'
        Assert-True ($null -eq (Get-ScheduledTask -TaskName $taskName7 -ErrorAction SilentlyContinue)) 'Install guard created a scheduled task.'

        $noTask7 = Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $runtime7 -CommandDirectory (Join-Path $tempBase 'bin-elevation-guard-notask') -TaskName $taskName7 -NoTask
        $noTaskMetadata7 = Read-JsonFile -Path (Join-Path $runtime7 'install.json')
        Assert-True ([string]$noTaskMetadata7.runLevel -eq 'Highest' -and [bool]$noTaskMetadata7.elevated -eq $true) 'Elevation config should be recorded as runLevel=Highest and elevated=true.'
        Initialize-SUEnvironment -RootPath $runtime7
        Assert-True ([bool](Read-SUConfig).elevation.enabled -eq $true) 'Elevation config should be preserved across NoTask install.'
    }
    finally {
        Set-UpgradeModuleFunction 'Test-SUElevated' $originalElevated7
        Initialize-SUEnvironment -RootPath $projectRoot
        if (Test-Path -LiteralPath $runtime7) {
            try { $null = Invoke-IsolatedUninstall -RuntimeRoot $runtime7 } catch { }
        }
    }
    Write-Host '[PASS] elevation install guard rejects non-admin Highest registration before modifying target'

    Write-Host 'Test 8: scheduled task registration failure rolls back a fresh half-install'

    $runtime8 = Join-Path $tempBase 'runtime-register-fail'
    $bin8 = Join-Path $tempBase 'bin-register-fail'
    $taskName8 = "SilentUpdate-RegFail-$PID"
    & $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'Register-ScheduledTask' {
        [CmdletBinding()]
        param(
            [string]$TaskName, [string]$TaskPath, [object]$Action, [object[]]$Trigger,
            [object]$Settings, [object]$Principal, [string]$Description, [switch]$Force
        )
        throw 'Simulated access denied by Register-ScheduledTask'
    }
    try {
        Initialize-SUEnvironment -RootPath $projectRoot
        Assert-Throws -Action {
            Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $runtime8 -CommandDirectory $bin8 -TaskName $taskName8 -SkipStart
        } -Pattern 'Simulated access denied' -Message 'Task registration failure should surface the registration error.'
        Assert-True (-not (Test-Path -LiteralPath $runtime8)) 'Failed registration left a fresh runtime behind.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $bin8 'silentupdate.cmd'))) 'Failed registration left a CLI shim behind.'
        Assert-True ($null -eq (Get-ScheduledTask -TaskName $taskName8 -ErrorAction SilentlyContinue)) 'Failed registration left a scheduled task behind.'
    }
    finally {
        & $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'Register-ScheduledTask' {
            throw 'Unexpected real Register-ScheduledTask call during isolated Test-Upgrade.'
        }
        Initialize-SUEnvironment -RootPath $projectRoot
    }
    Write-Host '[PASS] scheduled task registration failure rolls back fresh half-install'

    $shimRoot = Join-Path $tempBase 'runtime with spaces'
    $shimInstall = Invoke-IsolatedInstall -RuntimeRoot $shimRoot -CommandDirectory (Join-Path $tempBase 'cli with spaces')
    & $shimInstall.CommandPath pause --minutes 0 | Out-Null
    Assert-True ($LASTEXITCODE -eq 2) 'Shim did not propagate the CLI usage error.'
    & $shimInstall.CommandPath uninstall | Out-Null
    Assert-True ($LASTEXITCODE -eq 0 -and -not (Test-Path $shimRoot) -and -not (Test-Path $shimInstall.CommandPath)) 'Self-removing shim lost the uninstall exit code.'
    Write-Host '[PASS] CLI preserves exit codes even when uninstall removes its own shim'
    Write-Host 'All isolated upgrade/install/uninstall tests passed.'
}
finally {
    try { & $script:Module { param($n) Remove-Item -Path ("function:script:" + $n) -ErrorAction SilentlyContinue } 'Register-ScheduledTask' } catch { }
    Remove-TestJunctions
    if (Test-Path -LiteralPath $tempBase) {
        $resolvedTemp = [IO.Path]::GetFullPath($tempBase)
        $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        if ($resolvedTemp.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $resolvedTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
