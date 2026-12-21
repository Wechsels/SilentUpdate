[CmdletBinding()]
param(
    [switch]$SkipBackendTests,
    [switch]$SkipLiveBackend,
    [switch]$CheckWindowPaint,
    [switch]$KeepArtifacts
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'build\Build-Common.ps1')
. (Join-Path $PSScriptRoot 'SourceEncodingGuard.ps1')
$runId = [Guid]::NewGuid().ToString('N')
$artifactBase = Join-Path (Join-Path $projectRoot 'tests\artifacts') ("release-$runId")
[void](New-Item -ItemType Directory -Path $artifactBase -Force)
$results = New-Object 'System.Collections.Generic.List[object]'
$failed = 0
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class SilentUpdateTestWindow {
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
}
'@

function Add-Result {
    param([string]$Name, [bool]$Ok, [string]$Detail)
    $script:results.Add([pscustomobject]@{ name = $Name; ok = $Ok; detail = $Detail })
    if ($Ok) { Write-Host "[PASS] $Name" }
    else { $script:failed++; Write-Host "[FAIL] $Name :: $Detail" }
}

function Wait-ProcessExit {
    param([Diagnostics.Process]$Process, [int]$TimeoutMilliseconds)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.ElapsedMilliseconds -lt $TimeoutMilliseconds) {
        if ($null -eq (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 150
    }
    return ($null -eq (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue))
}

function Test-ProcessAlive {
    param([Diagnostics.Process]$Process)
    return ($null -ne (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue))
}

function Read-TestJsonObject {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
    }
    catch {
        return $null
    }
}

function Wait-TestMonitorState {
    param([string]$RuntimeRoot, [bool]$Running, [int]$TimeoutSeconds = 15)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $state = Read-TestJsonObject (Join-Path $RuntimeRoot 'state.json')
        if ($null -ne $state -and $null -ne $state.monitor -and $null -ne $state.monitor.running -and [bool]$state.monitor.running -eq $Running) { return $true }
        Start-Sleep -Milliseconds 200
    }
    return $false
}

function ConvertTo-QuotedArgument {
    param([string]$Value)
    if ($null -eq $Value) { $Value = '' }
    $escaped = ($Value -replace '(\\*)"', '$1$1\"')
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Stop-ProcessForTest {
    param([Diagnostics.Process]$Process)
    if ($null -eq $Process) { return }
    $pidValue = 0
    try { $pidValue = [int]$Process.Id } catch { return }
    if ($pidValue -le 0) { return }
    try {
        if (-not $Process.HasExited) {
            $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
            if (Test-Path -LiteralPath $taskkill -PathType Leaf) {
                & $taskkill /PID $pidValue /T /F 2>&1 | Out-Null
            }
            try { $Process.Kill() } catch { }
        }
    }
    catch { }
    try { [void]$Process.WaitForExit(5000) } catch { }
}

function Invoke-ProcessWithTimeout {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [int]$TimeoutMilliseconds
    )
    $quoted = @($Arguments | ForEach-Object { ConvertTo-QuotedArgument ([string]$_) })
    $started = Start-Process -FilePath $FilePath -ArgumentList $quoted -PassThru
    $exited = Wait-ProcessExit -Process $started -TimeoutMilliseconds $TimeoutMilliseconds
    $exitCode = $null
    if ($exited) {
        try { $started.Refresh(); $exitCode = $started.ExitCode } catch { }
        return [pscustomobject]@{ Exited = $true; ExitCode = $exitCode; Process = $started; Detail = "pid $($started.Id)" }
    }
    $pidValue = 0
    try { $pidValue = [int]$started.Id } catch { }
    Stop-ProcessForTest -Process $started
    Write-Host "[timeout] pid $pidValue did not exit within $TimeoutMilliseconds ms and was terminated: $FilePath"
    return [pscustomobject]@{ Exited = $false; ExitCode = $null; Process = $started; Detail = "timed out after $TimeoutMilliseconds ms (pid $pidValue; killed)" }
}

try {
    $encodingViolations = @(Get-SUSourceEncodingViolations -RootPath $projectRoot)
    $encodingDetail = if ($encodingViolations.Count -eq 0) {
        'all .ps1/.psd1/.psm1/.vbs/.cs files are ASCII or UTF-8 with BOM'
    }
    else {
        'missing UTF-8 BOM with non-ASCII bytes: ' + ($encodingViolations -join ', ')
    }
    Add-Result 'source file encoding guard' ($encodingViolations.Count -eq 0) $encodingDetail

    Write-Host "Building release..."
    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'build\Build-Release.ps1')
    Add-Result 'release build' ($LASTEXITCODE -eq 0) "build exit code $LASTEXITCODE"

    Write-Host "Rebuilding release to verify repeatability..."
    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'build\Build-Release.ps1')
    Add-Result 'repeat build' ($LASTEXITCODE -eq 0) "second build exit code $LASTEXITCODE"

    $exe = Join-Path $projectRoot 'dist\SilentUpdate.exe'
    $version = (Get-Content -LiteralPath (Join-Path $projectRoot 'VERSION') -Raw).Trim()
    $zip = Join-Path $projectRoot "dist\SilentUpdate-v$version-win.zip"
    $checksums = Join-Path $projectRoot 'dist\SHA256SUMS.txt'
    $buildInfoPath = Join-Path $projectRoot 'dist\build-info.json'
    $buildInfo = Get-Content -LiteralPath $buildInfoPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Add-Result 'final artifacts have no MOTW' ((-not (Test-FileHasMotw -Path $exe)) -and (-not (Test-FileHasMotw -Path $zip))) 'dist EXE and release ZIP have no Zone.Identifier'
    $exeIntegrityRid = Get-FileIntegrityRid -Path $exe
    $zipIntegrityRid = Get-FileIntegrityRid -Path $zip
    $validIntegrity = { param($rid) ($null -ne $rid) -and ([int]$rid -eq 0 -or [int]$rid -ge 8192) }
    $buildInfoIntegrityOk = ($null -ne $buildInfo.integrity) -and (& $validIntegrity $buildInfo.integrity.exeRid) -and (& $validIntegrity $buildInfo.integrity.archiveRid) -and (& $validIntegrity $buildInfo.integrity.extractedExeRid)
    Add-Result 'release artifacts are not Low integrity' ((& $validIntegrity $exeIntegrityRid) -and (& $validIntegrity $zipIntegrityRid) -and $buildInfoIntegrityOk) "exeRid=$exeIntegrityRid archiveRid=$zipIntegrityRid buildInfoOk=$buildInfoIntegrityOk"

    $signature = Get-AuthenticodeSignature -LiteralPath $exe
    $signingConfigured = (-not [string]::IsNullOrWhiteSpace($env:SILENTUPDATE_SIGN_PFX)) -or (-not [string]::IsNullOrWhiteSpace($env:SILENTUPDATE_SIGN_CERT_THUMBPRINT))
    if ($signingConfigured) {
        $signatureOk = $signature.Status -eq 'Valid' -and $buildInfo.signature.signed -eq $true -and $buildInfo.signature.status -eq 'Valid'
    }
    else {
        $signatureOk = $signature.Status -eq 'NotSigned' -and $buildInfo.signature.signed -eq $false -and $buildInfo.signature.status -eq 'NotSigned'
    }
    Add-Result 'signature status explicitly reported' $signatureOk "authenticode=$($signature.Status), buildInfo=$($buildInfo.signature.status), configured=$signingConfigured"

    $forbiddenBuildPatterns = @('Set-MpPreference', 'Add-MpPreference', 'Set-ItemProperty', 'New-ItemProperty', 'reg\.exe.*(/add|add\b)', 'Zone\.Map\.Remote', 'Attachments\\SaveZoneInformation')
    $buildSources = @(
        (Get-Content -LiteralPath (Join-Path $projectRoot 'build\Build-Release.ps1') -Raw -Encoding UTF8),
        (Get-Content -LiteralPath (Join-Path $projectRoot 'build\Build-Common.ps1') -Raw -Encoding UTF8)
    ) -join "`n"
    $forbiddenMatches = @($forbiddenBuildPatterns | Where-Object { $buildSources -match $_ })
    Add-Result 'no global security policy changes in build scripts' ($forbiddenMatches.Count -eq 0) "forbiddenMatches=$($forbiddenMatches -join ',')"

    $motwScope = Join-Path $artifactBase 'motw-scope'
    [void](New-Item -ItemType Directory -Path $motwScope -Force)
    $motwTarget = Join-Path $motwScope 'trusted-target.exe'
    $motwOther = Join-Path $motwScope 'untouched-other.exe'
    Copy-Item -LiteralPath $exe -Destination $motwTarget
    Copy-Item -LiteralPath $exe -Destination $motwOther
    $zoneText = "[ZoneTransfer]`r`nZoneId=3`r`nHostUrl=https://example.invalid/motw-test`r`n"
    Set-Content -LiteralPath ($motwTarget + ':Zone.Identifier') -Value $zoneText -Encoding UTF8 -NoNewline
    Set-Content -LiteralPath ($motwOther + ':Zone.Identifier') -Value $zoneText -Encoding UTF8 -NoNewline
    $targetWasMarked = Test-FileHasMotw -Path $motwTarget
    $cleanup = Remove-TrustedMotw -Path $motwTarget -AllowedRoot $motwScope
    $targetIsClean = -not (Test-FileHasMotw -Path $motwTarget)
    $otherStillMarked = Test-FileHasMotw -Path $motwOther
    $outsideRejected = $false
    try { Remove-TrustedMotw -Path $exe -AllowedRoot $motwScope | Out-Null } catch { $outsideRejected = $true }
    Add-Result 'targeted MOTW cleanup only touches explicit target' ($targetWasMarked -and $cleanup.WasMarked -and $targetIsClean -and $otherStillMarked -and $outsideRejected) "targetClean=$targetIsClean otherStillMarked=$otherStillMarked outsideRejected=$outsideRejected"

    $exeItem = Get-Item -LiteralPath $exe
    # 500KB was the initial packaging guard. Reviewed security hardening added real code
    # across the private scripts, while release-only scripts\Publish-GitHub.ps1 is now
    # excluded from the payload. Baseline on 2026-12-22 is 519680 bytes (507.5KB), so
    # allow 600KB (~16% headroom) and keep the lower bound to catch packaging anomalies.
    Add-Result 'small executable' ($exeItem.Length -lt 600KB -and $exeItem.Length -gt 50KB) "size=$($exeItem.Length)"
    Add-Result 'release archive and checksums' ((Test-Path -LiteralPath $zip) -and (Test-Path -LiteralPath $checksums)) "zip=$([math]::Round((Get-Item -LiteralPath $zip).Length / 1KB))KB"

    # Embedded payload content: release tooling must stay out while runtime files remain.
    $payloadInspect = Join-Path $artifactBase 'payload-inspect.exe'
    Copy-Item -LiteralPath $exe -Destination $payloadInspect -Force
    $payloadEntries = @()
    $payloadStream = $null
    $payloadArchive = $null
    $payloadBuffer = $null
    try {
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $payloadAssembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($payloadInspect))
        $payloadStream = $payloadAssembly.GetManifestResourceStream('SilentUpdate.Payload.zip')
        $payloadBuffer = New-Object IO.MemoryStream
        $payloadStream.CopyTo($payloadBuffer)
        $payloadBuffer.Position = 0
        $payloadArchive = New-Object IO.Compression.ZipArchive($payloadBuffer, [IO.Compression.ZipArchiveMode]::Read)
        $payloadEntries = @($payloadArchive.Entries | ForEach-Object { $_.FullName.Replace('\', '/').TrimStart('/') })
    }
    finally {
        if ($null -ne $payloadArchive) { $payloadArchive.Dispose() }
        if ($null -ne $payloadStream) { $payloadStream.Dispose() }
        if ($null -ne $payloadBuffer) { $payloadBuffer.Dispose() }
    }
    $payloadRequired = @('install.ps1', 'uninstall.ps1', 'VERSION', 'scripts/silentupdate.ps1', 'scripts/monitor.ps1', 'scripts/set-monitor.ps1', 'scripts/validate-config.ps1', 'scripts/start-hidden.vbs', 'src/SilentUpdate/SilentUpdate.psd1', 'resources/messages.json')
    $payloadForbidden = @('scripts/Publish-GitHub.ps1')
    $missingPayload = @($payloadRequired | Where-Object { $_ -notin $payloadEntries })
    $leakedPayload = @($payloadForbidden | Where-Object { $_ -in $payloadEntries })
    Add-Result 'payload contents exclude release tooling' ($missingPayload.Count -eq 0 -and $leakedPayload.Count -eq 0) "entries=$($payloadEntries.Count) missing=$($missingPayload -join ',') leaked=$($leakedPayload -join ',')"

    $hashOk = $true
    $expectedNames = @('SilentUpdate.exe', (Split-Path $zip -Leaf))
    foreach ($line in (Get-Content -LiteralPath $checksums)) {
        if ($line -match '^([0-9a-f]{64})\s+(.+)$') {
            if ($Matches[2] -notin $expectedNames) { $hashOk = $false; break }
            $expectedNames = @($expectedNames | Where-Object { $_ -ne $Matches[2] })
            $actual = (Get-FileHash -LiteralPath (Join-Path (Split-Path -Parent $checksums) $Matches[2]) -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actual -ne $Matches[1]) { $hashOk = $false }
        }
    }
    Add-Result 'SHA256 verification' ($hashOk -and $expectedNames.Count -eq 0) 'EXE and ZIP match SHA256SUMS.txt'

    $extractDir = Join-Path ([IO.Path]::GetTempPath()) "SilentUpdate-ReleaseExtract-$runId"
    Expand-Archive -LiteralPath $zip -DestinationPath $extractDir -Force
    $extractedExe = Join-Path $extractDir 'SilentUpdate.exe'
    $missing = @('SilentUpdate.exe','LICENSE','README.md','README.zh-CN.md' | Where-Object { -not (Test-Path -LiteralPath (Join-Path $extractDir $_)) })
    Add-Result 'archive extraction' ($missing.Count -eq 0 -and (Get-FileHash $extractedExe).Hash -eq (Get-FileHash $exe).Hash) "archive contents and binary match; missing=$missing"
    Add-Result 'extracted EXE has no MOTW' (-not (Test-FileHasMotw -Path $extractedExe)) 'Zone.Identifier absent after release ZIP extraction'
    $extractedIntegrityRid = Get-FileIntegrityRid -Path $extractedExe
    Add-Result 'extracted EXE keeps at least Medium integrity' (($extractedIntegrityRid -ge 8192) -or ($extractedIntegrityRid -eq 0)) "extractedRid=$extractedIntegrityRid dir=$extractDir"

    $selfRoot = Join-Path $artifactBase 'self-test-root'
    $selfReport = Join-Path $artifactBase 'self-test-report.json'
    $selfRun = Invoke-ProcessWithTimeout -FilePath $extractedExe -Arguments @('--self-test', $selfReport, '--test-root', $selfRoot, '--test-task', "SilentUpdate-ReleaseSelf-$PID") -TimeoutMilliseconds 30000
    $selfOk = $false
    if ($selfRun.Exited -and (Test-Path -LiteralPath $selfReport)) {
        $report = Get-Content -LiteralPath $selfReport -Raw -Encoding UTF8 | ConvertFrom-Json
        $selfOk = $selfRun.ExitCode -eq 0 -and $report.ok -and $report.version -eq $version
    }
    Add-Result 'tray self-test' $selfOk "exit=$($selfRun.ExitCode)"

    $uiRoot = Join-Path $artifactBase 'ui-root'
    $uiOut = Join-Path $artifactBase 'ui-shots'
    [void](New-Item -ItemType Directory -Path $uiRoot, $uiOut -Force)
    $uiTask = "SilentUpdate-ReleaseSmoke-$PID"
    $uiArgs = @('--ui-smoke', $uiOut, '--test-root', $uiRoot, '--test-task', $uiTask)
    if ($CheckWindowPaint) { $uiArgs += '--check-window-paint' }
    $uiRun = Invoke-ProcessWithTimeout -FilePath $exe -Arguments $uiArgs -TimeoutMilliseconds 90000
    $uiReportPath = Join-Path $uiOut 'ui-smoke.json'
    $uiOk = $false
    $uiDetail = "exit=$($uiRun.ExitCode)"
    if ($uiRun.Exited -and (Test-Path -LiteralPath $uiReportPath)) {
        $uiReport = Get-Content -LiteralPath $uiReportPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $pngs = @(Get-ChildItem -LiteralPath $uiOut -Filter '*.png')
        $uiOk = $uiRun.ExitCode -eq 0 -and $uiReport.ok -and $uiReport.configSavePassed -and $uiReport.elevationSavePassed -and $uiReport.elevationRollbackPassed -and $pngs.Count -eq 10
        if ($CheckWindowPaint -and -not $uiReport.windowPaint) { $uiOk = $false }
        $uiDetail = "pages=$($pngs.Count), windowPaint=$($uiReport.windowPaint), scale=$($uiReport.scale), configSave=$($uiReport.configSavePassed), elevationSave=$($uiReport.elevationSavePassed), elevationRollback=$($uiReport.elevationRollbackPassed) $($uiReport.error)"
    }
    Add-Result 'settings UI smoke test' $uiOk $uiDetail

    $lowRoot = Join-Path $artifactBase 'low-integrity-root'
    $lowOut = Join-Path $artifactBase 'low-integrity-ui'
    $lowTask = "SilentUpdate-ReleaseLow-$PID"
    $previousIntegrityOverride = $env:SILENTUPDATE_TEST_INTEGRITY_RID
    try {
        $env:SILENTUPDATE_TEST_INTEGRITY_RID = '4096'
        $lowRun = Invoke-ProcessWithTimeout -FilePath $extractedExe -Arguments @('--ui-smoke', $lowOut, '--test-root', $lowRoot, '--test-task', $lowTask) -TimeoutMilliseconds 30000
    }
    finally {
        if ($null -eq $previousIntegrityOverride) { Remove-Item Env:\SILENTUPDATE_TEST_INTEGRITY_RID -ErrorAction SilentlyContinue }
        else { $env:SILENTUPDATE_TEST_INTEGRITY_RID = $previousIntegrityOverride }
    }
    $lowReportPath = Join-Path $lowOut 'ui-smoke.json'
    $lowOk = $false
    $lowDetail = "exit=$($lowRun.ExitCode)"
    if ($lowRun.Exited -and (Test-Path -LiteralPath $lowReportPath)) {
        $lowReport = Get-Content -LiteralPath $lowReportPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $lowOk = $lowRun.ExitCode -ne 0 -and (-not $lowReport.ok) -and ($lowReport.error -match '低完整性') -and ($lowReport.error -match '资源管理器') -and ($lowReport.error -notmatch '\.bootstrap-')
        $lowDetail = "exit=$($lowRun.ExitCode) hintMatched=$($lowReport.error -match '低完整性')"
    }
    Add-Result 'low integrity startup gives actionable diagnostic' $lowOk $lowDetail

    $blockedRoot = Join-Path $artifactBase 'blocked-temp-root'
    Set-Content -LiteralPath $blockedRoot -Value 'not a directory' -Encoding UTF8
    $blockedOut = Join-Path $artifactBase 'blocked-temp-ui'
    $blockedRun = Invoke-ProcessWithTimeout -FilePath $extractedExe -Arguments @('--ui-smoke', $blockedOut, '--test-root', $blockedRoot, '--test-task', "SilentUpdate-ReleaseTemp-$PID") -TimeoutMilliseconds 30000
    $blockedReportPath = Join-Path $blockedOut 'ui-smoke.json'
    $blockedOk = $false
    $blockedDetail = "exit=$($blockedRun.ExitCode)"
    if ($blockedRun.Exited -and (Test-Path -LiteralPath $blockedReportPath)) {
        $blockedReport = Get-Content -LiteralPath $blockedReportPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $blockedOk = $blockedRun.ExitCode -ne 0 -and (-not $blockedReport.ok) -and ($blockedReport.error -match '临时目录不可用或不可写')
        $blockedDetail = "exit=$($blockedRun.ExitCode) tempHintMatched=$($blockedReport.error -match '临时目录不可用或不可写')"
    }
    Add-Result 'unavailable temp directory gives actionable diagnostic' $blockedOk $blockedDetail

    Write-Host "Running tray bootstrap, single-instance and autostart integration..."
    $trayRoot = Join-Path ([IO.Path]::GetTempPath()) "SilentUpdate-Tray-$runId"
    $trayRuntime = Join-Path $trayRoot 'LocalAppData\SilentUpdate'
    $trayCommands = Join-Path $trayRoot 'LocalAppData\Microsoft\WindowsApps'
    $trayTask = "SilentUpdate-ReleaseTray-$PID"
    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'install.ps1') `
        -RuntimeRoot $trayRuntime -CommandDirectory $trayCommands -TaskName $trayTask -SkipStart
    $installOk = $LASTEXITCODE -eq 0
    $first = $null
    $reopened = $null
    try {
        if (-not $installOk) { throw 'Test deployment failed.' }
        # Even on a machine already idle for hours, the test monitor must never install real packages.
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $trayRuntime 'scripts\silentupdate.ps1') pause | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Failed to pause the isolated monitor.' }
        $first = Start-Process -FilePath $exe -ArgumentList @('--tray', '--test-root', "`"$trayRoot`"", '--test-task', $trayTask) -PassThru
        $watch = [Diagnostics.Stopwatch]::StartNew()
        do {
            Start-Sleep -Milliseconds 500
            $runValueFile = Join-Path $trayRoot 'autostart-run-value.txt'
            $runValue = if (Test-Path -LiteralPath $runValueFile) { Get-Content -LiteralPath $runValueFile -Raw -Encoding UTF8 } else { $null }
        } while ([string]::IsNullOrWhiteSpace([string]$runValue) -and $watch.Elapsed.TotalSeconds -lt 25 -and (Test-ProcessAlive -Process $first))
        $alive = Test-ProcessAlive -Process $first
        $task = Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue
        $stableExe = Join-Path $trayRoot 'LocalAppData\Programs\SilentUpdate\SilentUpdate.exe'
        $trayOk = $installOk -and $alive -and ($null -ne $task) -and (Test-Path -LiteralPath $stableExe) -and ($runValue -like "*$stableExe*--tray*")
        Add-Result 'tray background process and autostart' $trayOk "alive=$alive task=$($task.State) stableCopy=$(Test-Path -LiteralPath $stableExe) runValue=$runValue"

        $second = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--show', '--test-root', $trayRoot, '--test-task', $trayTask) -TimeoutMilliseconds 10000
        $stillSingle = (Test-ProcessAlive -Process $first) -and $second.Exited -and $second.ExitCode -eq 0
        Add-Result 'single instance show signal' $stillSingle "secondExit=$($second.ExitCode) firstAlive=$(Test-ProcessAlive -Process $first)"

        Start-Sleep -Seconds 1
        $firstProcess = Get-Process -Id $first.Id -ErrorAction SilentlyContinue
        $windowHandle = if ($null -ne $firstProcess) { $firstProcess.MainWindowHandle } else { [IntPtr]::Zero }
        $shownBeforeHide = $windowHandle -ne [IntPtr]::Zero -and [SilentUpdateTestWindow]::IsWindowVisible($windowHandle)
        if ($shownBeforeHide) {
            try { [void]$firstProcess.CloseMainWindow() } catch { }
            Start-Sleep -Seconds 1
        }
        $firstProcess = Get-Process -Id $first.Id -ErrorAction SilentlyContinue
        $hiddenAfterClose = $null -ne $firstProcess -and -not [SilentUpdateTestWindow]::IsWindowVisible($windowHandle)
        $secondShow = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--show', '--test-root', $trayRoot, '--test-task', $trayTask) -TimeoutMilliseconds 10000
        Start-Sleep -Seconds 1
        $firstProcess = Get-Process -Id $first.Id -ErrorAction SilentlyContinue
        $shownAgain = $null -ne $firstProcess -and [SilentUpdateTestWindow]::IsWindowVisible($windowHandle)
        Add-Result 'show again after window hide' ($shownBeforeHide -and $hiddenAfterClose -and $secondShow.Exited -and $shownAgain) "shown=$shownBeforeHide hidden=$hiddenAfterClose shownAgain=$shownAgain"

        $monitorWasRunning = Wait-TestMonitorState -RuntimeRoot $trayRuntime -Running $true
        $marker = Join-Path $trayRuntime 'monitor.suspended'
        $lockReady = Join-Path $trayRoot 'maintenance-ready'
        $lockRelease = Join-Path $trayRoot 'maintenance-release'
        $holderScript = Join-Path $PSScriptRoot 'LockHolder.ps1'
        $holderModule = Join-Path $trayRuntime 'modules\SilentUpdate\SilentUpdate.psd1'
        $holder = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$holderScript`"",
            '-ModulePath', "`"$holderModule`"", '-RootPath', "`"$trayRuntime`"", '-ReadyFile', "`"$lockReady`"",
            '-ReleaseFile', "`"$lockRelease`"", '-Kind', 'Maintenance', '-MaxSeconds', '35') -PassThru
        try {
            $watch.Restart()
            while (-not (Test-Path -LiteralPath $lockReady) -and (Test-ProcessAlive $holder) -and $watch.Elapsed.TotalSeconds -lt 8) {
                Start-Sleep -Milliseconds 100
            }
            $exitSignal = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--exit', '--test-root', $trayRoot, '--test-task', $trayTask) -TimeoutMilliseconds 10000
            $watch.Restart()
            while (-not (Test-Path -LiteralPath $marker) -and (Test-ProcessAlive $first) -and $watch.Elapsed.TotalSeconds -lt 8) {
                Start-Sleep -Milliseconds 100
            }
            $waitedForMaintenance = (Test-Path -LiteralPath $lockReady) -and (Test-Path -LiteralPath $marker) -and
                (Test-ProcessAlive $first) -and (Test-ProcessAlive $holder)
            Add-Result 'tray exit waits for ongoing maintenance' $waitedForMaintenance 'the exit marker appears while the maintenance lock is still held'
        }
        finally {
            [IO.File]::WriteAllText($lockRelease, '')
            [void](Wait-ProcessExit -Process $holder -TimeoutMilliseconds 5000)
        }

        $firstExited = Wait-ProcessExit -Process $first -TimeoutMilliseconds 25000
        $monitorStopped = $firstExited -and (Wait-TestMonitorState -RuntimeRoot $trayRuntime -Running $false)
        Add-Result 'tray exit shuts down the running monitor' ($exitSignal.Exited -and $exitSignal.ExitCode -eq 0 -and $monitorWasRunning -and $monitorStopped -and (Test-Path -LiteralPath $marker)) `
            "signalExit=$($exitSignal.ExitCode) trayExited=$firstExited monitorWasRunning=$monitorWasRunning monitorStopped=$monitorStopped"

        if ($monitorStopped -and (Test-Path -LiteralPath $marker)) {
            $monitorLog = Join-Path $trayRuntime 'logs\silentupdate.log'
            $beforeScheduledLaunch = (Get-Item -LiteralPath $monitorLog).Length
            $hiddenVbs = Join-Path $trayRuntime 'scripts\start-hidden.vbs'
            $scheduled = Invoke-ProcessWithTimeout -FilePath (Join-Path $env:SystemRoot 'System32\wscript.exe') -Arguments @('//B', '//Nologo', $hiddenVbs) -TimeoutMilliseconds 5000
            $startSuppressed = $scheduled.Exited -and $scheduled.ExitCode -eq 0 -and (Get-Item -LiteralPath $monitorLog).Length -eq $beforeScheduledLaunch
            Add-Result 'scheduled launcher stays stopped after tray exit' $startSuppressed "exit=$($scheduled.ExitCode)"

            $reopened = Start-Process -FilePath $exe -ArgumentList @('--tray', '--test-root', "`"$trayRoot`"", '--test-task', $trayTask) -PassThru
            $monitorRestarted = Wait-TestMonitorState -RuntimeRoot $trayRuntime -Running $true -TimeoutSeconds 25
            $control = Get-Content -LiteralPath (Join-Path $trayRuntime 'control.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            Add-Result 'reopening resumes monitoring and preserves manual pause' ($monitorRestarted -and $control.manualPaused -and -not (Test-Path -LiteralPath $marker)) `
                "monitorRestarted=$monitorRestarted manualPaused=$($control.manualPaused)"
        }
    }
    finally {
        if ($null -ne $reopened -and (Test-ProcessAlive -Process $reopened)) {
            [void](Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--exit', '--test-root', $trayRoot, '--test-task', $trayTask) -TimeoutMilliseconds 10000)
            [void](Wait-ProcessExit -Process $reopened -TimeoutMilliseconds 25000)
        }
        if ($null -ne $first -and (Test-ProcessAlive -Process $first)) {
            [void](Wait-ProcessExit -Process $first -TimeoutMilliseconds 5000)
        }
        $trayLog = Join-Path $trayRuntime 'tray.log'
        if (Test-Path -LiteralPath $trayLog) {
            Copy-Item -LiteralPath $trayLog -Destination (Join-Path $artifactBase 'tray-integration.log') -Force
        }
        $trayError = Join-Path $trayRuntime 'tray-error.log'
        if (Test-Path -LiteralPath $trayError) {
            Copy-Item -LiteralPath $trayError -Destination $artifactBase
            Add-Result 'tray UI exceptions' $false 'See tray-error.log'
        }
        if (Test-Path -LiteralPath (Join-Path $trayRuntime 'scripts\silentupdate.ps1')) {
            & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $trayRuntime 'scripts\silentupdate.ps1') uninstall | Out-Null
        }
        Remove-ItemProperty -Path 'HKCU:\Software\SilentUpdateTest' -Name 'SilentUpdate' -ErrorAction SilentlyContinue
        Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue | ForEach-Object {
            Unregister-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
        }
        if (-not $KeepArtifacts -and (Test-Path -LiteralPath $trayRoot)) {
            Remove-Item -LiteralPath $trayRoot -Recurse -Force
        }
    }

    Write-Host "Running legacy 2.2.0 Highest tray exit compatibility..."
    # An elevated CI runner would take the in-place upgrade path instead of the standard-user
    # "await admin repair" path this fixture exercises; force the safer path under isolation.
    $legacyStandardUserEnv = $env:SILENTUPDATE_TEST_STANDARD_USER
    $env:SILENTUPDATE_TEST_STANDARD_USER = '1'
    $legacyRoot = Join-Path ([IO.Path]::GetTempPath()) "SilentUpdate-LegacyTray-$runId"
    $legacyRuntime = Join-Path $legacyRoot 'LocalAppData\SilentUpdate'
    $legacyCommands = Join-Path $legacyRoot 'LocalAppData\Microsoft\WindowsApps'
    $legacyTask = "SilentUpdate-ReleaseLegacy-$PID"
    $legacyMarker = Join-Path $legacyRuntime 'monitor.suspended'
    $legacyTrayLog = Join-Path $legacyRuntime 'tray.log'
    $legacyTray = $null
    $legacyReopened = $null
    $legacyMonitor = $null
    $legacyMonitor2 = $null
    try {
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'install.ps1') `
            -RuntimeRoot $legacyRuntime -CommandDirectory $legacyCommands -TaskName $legacyTask -NoTask -SkipStart
        if ($LASTEXITCODE -ne 0) { throw 'Legacy fixture install failed.' }
        $legacyInstallPath = Join-Path $legacyRuntime 'install.json'
        $legacyInstall = Get-Content -LiteralPath $legacyInstallPath -Raw -Encoding UTF8
        $legacyInstall = $legacyInstall -replace '("version"\s*:\s*)"[^"]+"', '$1"2.2.0"'
        $legacyInstall = $legacyInstall -replace '("runLevel"\s*:\s*)"[^"]+"', '$1"Highest"'
        $legacyInstall = $legacyInstall -replace '("elevated"\s*:\s*)false', '${1}true'
        $legacyInstall = $legacyInstall -replace '("taskName"\s*:\s*)"[^"]+"', ('$1"' + $legacyTask + '"')
        Set-Content -LiteralPath $legacyInstallPath -Value $legacyInstall -Encoding UTF8
        $legacyConfigPath = Join-Path $legacyRuntime 'config.json'
        $legacyConfig = Get-Content -LiteralPath $legacyConfigPath -Raw -Encoding UTF8
        $legacyConfig = $legacyConfig -replace '("elevation"\s*:\s*\{\s*"enabled"\s*:\s*)false', '${1}true'
        Set-Content -LiteralPath $legacyConfigPath -Value $legacyConfig -Encoding UTF8
        $legacyControlPath = Join-Path $legacyRuntime 'control.json'
        $legacyControl = Get-Content -LiteralPath $legacyControlPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $legacyControl.manualPaused = $true
        $legacyControl.pausedAtUtc = [DateTime]::UtcNow.ToString('o')
        $legacyControl.pauseReason = 'manual'
        $legacyControl.pauseUntilUtc = $null
        $legacyControl.stopRequested = $false
        $legacyControl.stopRequestedAtUtc = $null
        $legacyControl | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $legacyControlPath -Encoding UTF8
        $legacySettings = [pscustomobject]@{ schemaVersion = 1; autoStart = $true; hideTray = $false }
        $legacySettings | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $legacyRuntime 'tray.json') -Encoding UTF8
        # Simulate the pre-2.2.1 runtime: no suspend/resume support and no monitor.suspended checks.
        Set-Content -LiteralPath (Join-Path $legacyRuntime 'scripts\set-monitor.ps1') -Encoding ASCII -Value @'
param([Parameter(Mandatory)][ValidateSet('enable','disable')][string]$Mode)
exit 0
'@
        Set-Content -LiteralPath (Join-Path $legacyRuntime 'modules\SilentUpdate\Private\Monitor.ps1') -Encoding ASCII `
            -Value '# 2.2.0 fixture: monitor.suspended is not supported'
        $legacyMonitorScript = Join-Path $legacyRuntime 'scripts\legacy-monitor-fixture.ps1'
        Set-Content -LiteralPath $legacyMonitorScript -Encoding UTF8 -Value @'
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module -Name (Join-Path $root 'modules\SilentUpdate\SilentUpdate.psd1') -Force
Initialize-SUEnvironment -RootPath $root
$lock = Enter-SUResourceLock -Kind 'Monitor' -RootPath $root -TimeoutMilliseconds 0
if ($null -eq $lock) { exit 0 }
try {
    [void](Update-SUState -Mutate { param($s) $s.monitor.running = $true; $s.monitor.processId = $PID; $s.phase = 'starting' })
    while ($true) {
        Start-Sleep -Milliseconds 200
        $control = Read-SUControl
        if ($control.stopRequested) { break }
    }
}
finally {
    try { [void](Update-SUState -Mutate { param($s) $s.monitor.running = $false; $s.phase = 'stopped' }) } catch { }
    Exit-SUResourceLock -Lock $lock
}
'@

        $legacyMonitorArgs = @('-NoLogo', '-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', "`"$legacyMonitorScript`"")
        $legacyMonitor = Start-Process -FilePath 'powershell.exe' -ArgumentList $legacyMonitorArgs -PassThru
        $legacyMonitorStarted = Wait-TestMonitorState -RuntimeRoot $legacyRuntime -Running $true -TimeoutSeconds 15
        $legacyTray = Start-Process -FilePath $exe -ArgumentList @('--tray', '--test-root', "`"$legacyRoot`"", '--test-task', $legacyTask) -PassThru
        $watch = [Diagnostics.Stopwatch]::StartNew()
        do {
            Start-Sleep -Milliseconds 250
            $legacyLogText = if (Test-Path -LiteralPath $legacyTrayLog) { Get-Content -LiteralPath $legacyTrayLog -Raw -Encoding UTF8 } else { '' }
        } while (($legacyLogText -notmatch 'bootstrap finish ok=False') -and $watch.Elapsed.TotalSeconds -lt 20 -and (Test-ProcessAlive -Process $legacyTray))
        $legacyExitSignal = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--exit', '--test-root', $legacyRoot, '--test-task', $legacyTask) -TimeoutMilliseconds 10000
        $legacyTrayExited = Wait-ProcessExit -Process $legacyTray -TimeoutMilliseconds 25000
        $legacyMonitorStopped = -not (Test-ProcessAlive -Process $legacyMonitor)
        $legacyControlAfterExit = Get-Content -LiteralPath $legacyControlPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $legacyStateAfterExit = Get-Content -LiteralPath (Join-Path $legacyRuntime 'state.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $legacyVersionAfterExit = (Get-Content -LiteralPath $legacyInstallPath -Raw -Encoding UTF8 | ConvertFrom-Json).version
        $legacyExitOk = $legacyMonitorStarted -and $legacyExitSignal.Exited -and $legacyExitSignal.ExitCode -eq 0 -and
            $legacyTrayExited -and $legacyMonitorStopped -and (Test-Path -LiteralPath $legacyMarker) -and
            $legacyControlAfterExit.stopRequested -and $legacyControlAfterExit.manualPaused -and
            (-not [bool]$legacyStateAfterExit.monitor.running) -and $legacyVersionAfterExit -eq '2.2.0'
        Add-Result 'legacy 2.2.0 Highest tray exit stops monitor before repair' $legacyExitOk `
            "monitorStarted=$legacyMonitorStarted signalExit=$($legacyExitSignal.ExitCode) trayExited=$legacyTrayExited monitorStopped=$legacyMonitorStopped marker=$(Test-Path -LiteralPath $legacyMarker) stopRequested=$($legacyControlAfterExit.stopRequested) manualPaused=$($legacyControlAfterExit.manualPaused) version=$legacyVersionAfterExit"

        $legacyFinishCount = @(Select-String -LiteralPath $legacyTrayLog -Pattern 'bootstrap finish ok=False' -ErrorAction SilentlyContinue).Count
        $legacyReopened = Start-Process -FilePath $exe -ArgumentList @('--tray', '--test-root', "`"$legacyRoot`"", '--test-task', $legacyTask) -PassThru
        $watch = [Diagnostics.Stopwatch]::StartNew()
        do {
            Start-Sleep -Milliseconds 250
            $legacyLogText = if (Test-Path -LiteralPath $legacyTrayLog) { Get-Content -LiteralPath $legacyTrayLog -Raw -Encoding UTF8 } else { '' }
            $legacyResumedCount = @(Select-String -LiteralPath $legacyTrayLog -Pattern 'bootstrap finish ok=False' -ErrorAction SilentlyContinue).Count
            $legacyControlResumed = Read-TestJsonObject $legacyControlPath
        } while ((($legacyResumedCount -le $legacyFinishCount) -or (Test-Path -LiteralPath $legacyMarker) -or ($null -eq $legacyControlResumed) -or $legacyControlResumed.stopRequested) -and
            $watch.Elapsed.TotalSeconds -lt 20 -and (Test-ProcessAlive -Process $legacyReopened))
        $legacyMonitor2 = Start-Process -FilePath 'powershell.exe' -ArgumentList $legacyMonitorArgs -PassThru
        $legacyMonitor2Started = Wait-TestMonitorState -RuntimeRoot $legacyRuntime -Running $true -TimeoutSeconds 15
        Start-Sleep -Milliseconds 700
        $legacyControlReopened = Get-Content -LiteralPath $legacyControlPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $legacyStateReopened = Get-Content -LiteralPath (Join-Path $legacyRuntime 'state.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $legacyReopenOk = (Test-ProcessAlive -Process $legacyReopened) -and (-not (Test-Path -LiteralPath $legacyMarker)) -and
            (-not $legacyControlReopened.stopRequested) -and $legacyControlReopened.manualPaused -and
            $legacyMonitor2Started -and (Test-ProcessAlive -Process $legacyMonitor2) -and [bool]$legacyStateReopened.monitor.running
        Add-Result 'reopening legacy 2.2.0 Highest clears suspension and allows monitor launch' $legacyReopenOk `
            "trayAlive=$(Test-ProcessAlive -Process $legacyReopened) marker=$(Test-Path -LiteralPath $legacyMarker) stopRequested=$($legacyControlReopened.stopRequested) manualPaused=$($legacyControlReopened.manualPaused) monitorRunning=$(Test-ProcessAlive -Process $legacyMonitor2)"

        # End the normal resumed tray/monitor, then let an external installer replace our stop timestamp.
        $legacyExit2 = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--exit', '--test-root', $legacyRoot, '--test-task', $legacyTask) -TimeoutMilliseconds 10000
        [void](Wait-ProcessExit -Process $legacyReopened -TimeoutMilliseconds 25000)
        if ($null -ne $legacyMonitor2) { [void](Wait-ProcessExit -Process $legacyMonitor2 -TimeoutMilliseconds 10000) }
        $legacyExternalStamp = [DateTime]::UtcNow.AddSeconds(9).ToString('o')
        $legacyModulePath = Join-Path $legacyRuntime 'modules\SilentUpdate\SilentUpdate.psd1'
        $legacyEscapedRoot = $legacyRuntime.Replace("'", "''")
        $legacyEscapedModule = $legacyModulePath.Replace("'", "''")
        $legacyControlScript = "Import-Module -Name '$legacyEscapedModule' -Force; Initialize-SUEnvironment -RootPath '$legacyEscapedRoot'; " +
            "Set-SUControlStopState -RuntimeRoot '$legacyEscapedRoot' -StopRequested `$true -StopRequestedAtUtc '$legacyExternalStamp'"
        $legacyControlEncoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($legacyControlScript))
        & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $legacyControlEncoded | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Failed to set external legacy stop request.' }
        $legacyFinishCount = @(Select-String -LiteralPath $legacyTrayLog -Pattern 'bootstrap finish ok=False' -ErrorAction SilentlyContinue).Count
        $legacyReopened = Start-Process -FilePath $exe -ArgumentList @('--tray', '--test-root', "`"$legacyRoot`"", '--test-task', $legacyTask) -PassThru
        $watch.Restart()
        do {
            Start-Sleep -Milliseconds 250
            $legacyResumedCount = @(Select-String -LiteralPath $legacyTrayLog -Pattern 'bootstrap finish ok=False' -ErrorAction SilentlyContinue).Count
        } while ((($legacyResumedCount -le $legacyFinishCount) -or (Test-Path -LiteralPath $legacyMarker)) -and
            $watch.Elapsed.TotalSeconds -lt 20 -and (Test-ProcessAlive -Process $legacyReopened))
        $legacyReplacedControl = Get-Content -LiteralPath $legacyControlPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $legacyReplacedOk = (Test-ProcessAlive -Process $legacyReopened) -and (-not (Test-Path -LiteralPath $legacyMarker)) -and
            $legacyReplacedControl.stopRequested -and ([string]$legacyReplacedControl.stopRequestedAtUtc -eq $legacyExternalStamp) -and
            $legacyReplacedControl.manualPaused
        Add-Result 'legacy resume preserves externally replaced stop request' $legacyReplacedOk `
            "trayAlive=$(Test-ProcessAlive -Process $legacyReopened) marker=$(Test-Path -LiteralPath $legacyMarker) stopRequested=$($legacyReplacedControl.stopRequested) timestampPreserved=$([string]$legacyReplacedControl.stopRequestedAtUtc -eq $legacyExternalStamp) manualPaused=$($legacyReplacedControl.manualPaused)"

        # With an external stop request already active before tray exit, suspend must not overwrite it.
        $legacyPreSignal = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--exit', '--test-root', $legacyRoot, '--test-task', $legacyTask) -TimeoutMilliseconds 10000
        $legacyPreExited = Wait-ProcessExit -Process $legacyReopened -TimeoutMilliseconds 25000
        $legacyPreControl = Get-Content -LiteralPath $legacyControlPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $legacyPreMarker = if (Test-Path -LiteralPath $legacyMarker) {
            $legacyPreMarkerRaw = Get-Content -LiteralPath $legacyMarker -Raw -Encoding UTF8
            if ($null -eq $legacyPreMarkerRaw) { '' } else { $legacyPreMarkerRaw.Trim() }
        } else { $null }
        $legacyPreSuspendOk = $legacyPreSignal.Exited -and $legacyPreSignal.ExitCode -eq 0 -and $legacyPreExited -and
            ($null -ne $legacyPreMarker) -and ($legacyPreMarker -eq '') -and $legacyPreControl.stopRequested -and
            ([string]$legacyPreControl.stopRequestedAtUtc -eq $legacyExternalStamp) -and $legacyPreControl.manualPaused
        Add-Result 'legacy suspend preserves pre-existing stop request' $legacyPreSuspendOk `
            "signalExit=$($legacyPreSignal.ExitCode) trayExited=$legacyPreExited markerContent='$legacyPreMarker' stopRequested=$($legacyPreControl.stopRequested) timestampPreserved=$([string]$legacyPreControl.stopRequestedAtUtc -eq $legacyExternalStamp)"

        $legacyFinishCount = @(Select-String -LiteralPath $legacyTrayLog -Pattern 'bootstrap finish ok=False' -ErrorAction SilentlyContinue).Count
        $legacyReopened = Start-Process -FilePath $exe -ArgumentList @('--tray', '--test-root', "`"$legacyRoot`"", '--test-task', $legacyTask) -PassThru
        $watch.Restart()
        do {
            Start-Sleep -Milliseconds 250
            $legacyResumedCount = @(Select-String -LiteralPath $legacyTrayLog -Pattern 'bootstrap finish ok=False' -ErrorAction SilentlyContinue).Count
        } while ((($legacyResumedCount -le $legacyFinishCount) -or (Test-Path -LiteralPath $legacyMarker)) -and
            $watch.Elapsed.TotalSeconds -lt 20 -and (Test-ProcessAlive -Process $legacyReopened))
        $legacyPreReopenControl = Get-Content -LiteralPath $legacyControlPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $legacyPreReopenOk = (Test-ProcessAlive -Process $legacyReopened) -and (-not (Test-Path -LiteralPath $legacyMarker)) -and
            $legacyPreReopenControl.stopRequested -and ([string]$legacyPreReopenControl.stopRequestedAtUtc -eq $legacyExternalStamp) -and
            $legacyPreReopenControl.manualPaused
        Add-Result 'legacy resume preserves pre-existing stop request' $legacyPreReopenOk `
            "trayAlive=$(Test-ProcessAlive -Process $legacyReopened) marker=$(Test-Path -LiteralPath $legacyMarker) stopRequested=$($legacyPreReopenControl.stopRequested) timestampPreserved=$([string]$legacyPreReopenControl.stopRequestedAtUtc -eq $legacyExternalStamp) manualPaused=$($legacyPreReopenControl.manualPaused)"
    }
    catch {
        Add-Result 'legacy 2.2.0 tray compatibility harness' $false $_.Exception.Message
    }
    finally {
        if ($null -ne $legacyReopened -and (Test-ProcessAlive -Process $legacyReopened)) {
            [void](Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--exit', '--test-root', $legacyRoot, '--test-task', $legacyTask) -TimeoutMilliseconds 10000)
            if (-not (Wait-ProcessExit -Process $legacyReopened -TimeoutMilliseconds 25000)) {
                try { Stop-Process -Id $legacyReopened.Id -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
        if ($null -ne $legacyTray -and (Test-ProcessAlive -Process $legacyTray)) {
            try { Stop-Process -Id $legacyTray.Id -Force -ErrorAction SilentlyContinue } catch { }
        }
        foreach ($fixtureMonitor in @($legacyMonitor, $legacyMonitor2)) {
            if ($null -ne $fixtureMonitor -and (Test-ProcessAlive -Process $fixtureMonitor)) {
                try { Stop-Process -Id $fixtureMonitor.Id -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
        Remove-ItemProperty -Path 'HKCU:\Software\SilentUpdateTest' -Name 'SilentUpdate' -ErrorAction SilentlyContinue
        if ($null -eq $legacyStandardUserEnv) { Remove-Item Env:\SILENTUPDATE_TEST_STANDARD_USER -ErrorAction SilentlyContinue }
        else { $env:SILENTUPDATE_TEST_STANDARD_USER = $legacyStandardUserEnv }
        if (Test-Path -LiteralPath $legacyRoot) {
            Remove-Item -LiteralPath $legacyRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host "Running tray start/exit race regression..."
    $raceRoot = Join-Path ([IO.Path]::GetTempPath()) "SilentUpdate-StartExitRace-$runId"
    $noInstanceRoot = Join-Path ([IO.Path]::GetTempPath()) "SilentUpdate-ExitNoInstance-$runId"
    $raceRuntime = Join-Path $raceRoot 'LocalAppData\SilentUpdate'
    $raceCommands = Join-Path $raceRoot 'LocalAppData\Microsoft\WindowsApps'
    $raceTask = "SilentUpdate-ReleaseRace-$PID"
    $raceTray = $null
    try {
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'install.ps1') `
            -RuntimeRoot $raceRuntime -CommandDirectory $raceCommands -TaskName $raceTask -SkipStart
        if ($LASTEXITCODE -ne 0) { throw 'Race fixture install failed.' }
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $raceRuntime 'scripts\silentupdate.ps1') pause | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Failed to pause the race fixture monitor.' }
        $noInstanceWatch = [Diagnostics.Stopwatch]::StartNew()
        $noInstanceSignal = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--exit', '--test-root', $noInstanceRoot, '--test-task', $raceTask) -TimeoutMilliseconds 10000
        $noInstanceWatch.Stop()
        $noInstanceOk = $noInstanceSignal.Exited -and $noInstanceSignal.ExitCode -eq 0 -and $noInstanceWatch.ElapsedMilliseconds -lt 8000
        Add-Result 'tray exit without instance is idempotent and bounded' $noInstanceOk `
            "signalExit=$($noInstanceSignal.ExitCode) elapsedMs=$($noInstanceWatch.ElapsedMilliseconds)"
        $raceTray = Start-Process -FilePath $exe -ArgumentList @('--tray', '--test-root', "`"$raceRoot`"", '--test-task', $raceTask) -PassThru
        $raceSignalWatch = [Diagnostics.Stopwatch]::StartNew()
        $raceSignal = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--exit', '--test-root', $raceRoot, '--test-task', $raceTask) -TimeoutMilliseconds 10000
        $raceSignalWatch.Stop()
        $raceExited = Wait-ProcessExit -Process $raceTray -TimeoutMilliseconds 30000
        $raceMarker = Join-Path $raceRuntime 'monitor.suspended'
        $raceControl = Get-Content -LiteralPath (Join-Path $raceRuntime 'control.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $raceState = Get-Content -LiteralPath (Join-Path $raceRuntime 'state.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $raceOk = $raceSignal.Exited -and $raceSignal.ExitCode -eq 0 -and $raceExited -and
            (Test-Path -LiteralPath $raceMarker) -and $raceControl.manualPaused -and (-not [bool]$raceState.monitor.running)
        Add-Result 'tray immediate exit during startup stops backend without bootstrap log wait' $raceOk `
            "signalMs=$($raceSignalWatch.ElapsedMilliseconds) signalExit=$($raceSignal.ExitCode) trayExited=$raceExited marker=$(Test-Path -LiteralPath $raceMarker) manualPaused=$($raceControl.manualPaused) monitorRunning=$([bool]$raceState.monitor.running)"
    }
    catch {
        Add-Result 'tray start/exit race harness' $false $_.Exception.Message
    }
    finally {
        if ($null -ne $raceTray -and (Test-ProcessAlive -Process $raceTray)) {
            try { Stop-Process -Id $raceTray.Id -Force -ErrorAction SilentlyContinue } catch { }
        }
        if (Test-Path -LiteralPath (Join-Path $raceRuntime 'scripts\silentupdate.ps1')) {
            & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $raceRuntime 'scripts\silentupdate.ps1') uninstall | Out-Null
        }
        Remove-ItemProperty -Path 'HKCU:\Software\SilentUpdateTest' -Name 'SilentUpdate' -ErrorAction SilentlyContinue
        Get-ScheduledTask -TaskName $raceTask -ErrorAction SilentlyContinue | ForEach-Object {
            Unregister-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $raceRoot) {
            Remove-Item -LiteralPath $raceRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $noInstanceRoot) {
            Remove-Item -LiteralPath $noInstanceRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host "Running suspend marker expiry regression..."
    try {
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Test-SuspendExpiry.ps1')
        Add-Result 'suspend marker expiry regression' ($LASTEXITCODE -eq 0) "exit code $LASTEXITCODE"
    }
    catch {
        Add-Result 'suspend marker expiry regression' $false $_.Exception.Message
    }

    if (-not $SkipBackendTests) {
        Write-Host "Running backend PowerShell test suite..."
        $backendArgs = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'Run-Tests.ps1'))
        if ($SkipLiveBackend) { $backendArgs += '-SkipLiveEnvironment' }
        & powershell.exe @backendArgs
        Add-Result 'backend test suite' ($LASTEXITCODE -eq 0) "exit code $LASTEXITCODE; liveEnvironment=$(-not $SkipLiveBackend)"
    }
}
catch {
    Add-Result 'release test harness' $false $_.Exception.Message
}

if ($extractDir -and (Test-Path -LiteralPath $extractDir)) {
    Remove-Item -LiteralPath $extractDir -Recurse -Force -ErrorAction SilentlyContinue
}

$passedCount = @($results | Where-Object { $_.ok }).Count
Write-Host ""
Write-Host "Release checks passed: $passedCount / $($results.Count); failed: $failed"
$results | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $artifactBase 'release-test-summary.json') -Encoding UTF8
Write-Host "Artifacts: $artifactBase"
if ($failed -gt 0) { exit 1 }
exit 0
