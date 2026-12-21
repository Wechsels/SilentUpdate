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

function Invoke-ProcessWithTimeout {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [int]$TimeoutMilliseconds
    )
    $quoted = @($Arguments | ForEach-Object { '"' + $_ + '"' })
    $started = Start-Process -FilePath $FilePath -ArgumentList $quoted -PassThru
    $exited = Wait-ProcessExit -Process $started -TimeoutMilliseconds $TimeoutMilliseconds
    $exitCode = $null
    if ($exited) {
        try { $started.Refresh(); $exitCode = $started.ExitCode } catch { }
    }
    if (-not $exited) {
        return [pscustomobject]@{ Exited = $false; ExitCode = $null; Process = $started }
    }
    return [pscustomobject]@{ Exited = $true; ExitCode = $exitCode; Process = $started }
}

try {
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
    Add-Result 'small executable' ($exeItem.Length -lt 500KB -and $exeItem.Length -gt 50KB) "size=$($exeItem.Length)"
    Add-Result 'release archive and checksums' ((Test-Path -LiteralPath $zip) -and (Test-Path -LiteralPath $checksums)) "zip=$([math]::Round((Get-Item -LiteralPath $zip).Length / 1KB))KB"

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

        $exitSignal = Invoke-ProcessWithTimeout -FilePath $exe -Arguments @('--exit', '--test-root', $trayRoot, '--test-task', $trayTask) -TimeoutMilliseconds 10000
        $firstExited = Wait-ProcessExit -Process $first -TimeoutMilliseconds 15000
        Add-Result 'graceful tray exit signal' ($exitSignal.Exited -and $exitSignal.ExitCode -eq 0 -and $firstExited) "signalExit=$($exitSignal.ExitCode) firstExited=$firstExited"
    }
    finally {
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
