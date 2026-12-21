$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force
$script:Module = Get-Module SilentUpdate
$script:Powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $script:Powershell -PathType Leaf)) {
    $script:Powershell = (Get-Command powershell.exe -ErrorAction Stop).Source
}

$tempBase = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdateHardeningTests-" + $PID + "-" + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempBase -Force)
$script:RootCounter = 0
$script:Passed = 0
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Invoke-HardeningTest {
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

function Write-Utf8File {
    param([string]$Path, [AllowEmptyString()][string]$Text)
    $directory = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path -LiteralPath $directory)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }
    [IO.File]::WriteAllText($Path, $Text, $utf8NoBom)
}

function New-HardeningRoot {
    param([string]$Name = 'case')
    $script:RootCounter++
    $root = Join-Path $tempBase ("{0:D2}-{1}" -f $script:RootCounter, $Name)
    [void](New-Item -ItemType Directory -Path $root -Force)
    Copy-Item -LiteralPath (Join-Path $projectRoot 'resources') -Destination (Join-Path $root 'resources') -Recurse -Force
    Initialize-SUEnvironment -RootPath $root
    Initialize-SUDirectories
    return $root
}

function Write-RawJson {
    param([string]$Path, [string]$Text)
    Write-Utf8File -Path $Path -Text $Text
}

function Get-ErrorText {
    param([scriptblock]$Action)
    try {
        & $Action
    }
    catch {
        return [string]$_.Exception.Message
    }
    return ''
}

try {
    Invoke-HardeningTest 'module loader ignores unexpected private scripts and logs them' {
        $layout = Join-Path $tempBase 'module-extra'
        $moduleDir = Join-Path $layout 'modules\SilentUpdate'
        [void](New-Item -ItemType Directory -Path $moduleDir -Force)
        Copy-Item -LiteralPath (Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1') -Destination $moduleDir -Force
        Copy-Item -LiteralPath (Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psm1') -Destination $moduleDir -Force
        Copy-Item -LiteralPath (Join-Path $projectRoot 'src\SilentUpdate\Private') -Destination (Join-Path $moduleDir 'Private') -Recurse -Force
        Copy-Item -LiteralPath (Join-Path $projectRoot 'resources') -Destination (Join-Path $layout 'resources') -Recurse -Force
        $marker = Join-Path $layout 'injected.marker'
        $injectedPath = Join-Path $moduleDir 'Private\zzz-injected.ps1'
        Write-Utf8File -Path $injectedPath -Text ("Set-Content -LiteralPath '{0}' -Value 'pwned'" -f $marker)
        $child = Join-Path $layout 'run-import.ps1'
        Write-Utf8File -Path $child -Text @'
param([string]$ModulePath)
$ErrorActionPreference = 'Stop'
Import-Module -Name $ModulePath -Force -WarningAction SilentlyContinue
exit 0
'@
        $output = & $script:Powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $child -ModulePath (Join-Path $moduleDir 'SilentUpdate.psd1') 2>&1
        Assert-True ($LASTEXITCODE -eq 0) ("Importing module with an extra private script failed: " + ($output -join ' | '))
        Assert-True (-not (Test-Path -LiteralPath $marker)) 'Unexpected private script was executed during module import.'
        $logPath = Join-Path $layout 'logs\silentupdate.log'
        Assert-True (Test-Path -LiteralPath $logPath) 'Unexpected private script warning was not logged.'
        $logText = [IO.File]::ReadAllText($logPath, $utf8NoBom)
        Assert-True ($logText.Contains('module_unexpected_scripts')) 'Log does not contain the module_unexpected_scripts event.'
        Assert-True ($logText.Contains('zzz-injected.ps1')) 'Log does not name the ignored private script.'
    }

    Invoke-HardeningTest 'module loader fails closed when an allow-listed private script is missing' {
        $layout = Join-Path $tempBase 'module-missing'
        $moduleDir = Join-Path $layout 'modules\SilentUpdate'
        [void](New-Item -ItemType Directory -Path $moduleDir -Force)
        Copy-Item -LiteralPath (Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1') -Destination $moduleDir -Force
        Copy-Item -LiteralPath (Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psm1') -Destination $moduleDir -Force
        Copy-Item -LiteralPath (Join-Path $projectRoot 'src\SilentUpdate\Private') -Destination (Join-Path $moduleDir 'Private') -Recurse -Force
        Remove-Item -LiteralPath (Join-Path $moduleDir 'Private\Winget.ps1') -Force
        $child = Join-Path $layout 'run-import.ps1'
        Write-Utf8File -Path $child -Text @'
param([string]$ModulePath)
$ErrorActionPreference = 'Stop'
try {
    Import-Module -Name $ModulePath -Force -WarningAction SilentlyContinue
    exit 0
}
catch {
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'import-error.txt'), [string]$_.Exception.Message)
    exit 3
}
'@
        & $script:Powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $child -ModulePath (Join-Path $moduleDir 'SilentUpdate.psd1') 2>&1 | Out-Null
        Assert-True ($LASTEXITCODE -ne 0) 'Importing a module with a missing allow-listed script should fail.'
        $errorPath = Join-Path $layout 'import-error.txt'
        Assert-True (Test-Path -LiteralPath $errorPath) 'Missing script error message was not captured.'
        $errorText = [IO.File]::ReadAllText($errorPath, $utf8NoBom)
        Assert-True ($errorText -match 'missing') ("Missing script error is not clear: " + $errorText)
    }

    Invoke-HardeningTest 'JSON parser rejects NaN and Infinity with field paths' {
        $root = New-HardeningRoot 'json-nonfinite'
        $configPath = Join-Path $root 'config.json'
        Write-RawJson -Path $configPath -Text '{"safety":{"cpu":{"thresholdPercent":NaN}}}'
        $message = Get-ErrorText { Read-SUConfig }
        Assert-True ($message -ne '') 'Config with NaN was accepted.'
        Assert-True ($message -match 'non-finite') ("NaN config error did not mention non-finite: " + $message)
        Assert-True ($message -match 'safety\.cpu\.thresholdPercent') ("NaN config error did not name the field: " + $message)
        Write-RawJson -Path $configPath -Text '{"safety":{"network":{"timeoutSeconds":Infinity}}}'
        $message = Get-ErrorText { Read-SUConfig }
        Assert-True ($message -match 'safety\.network\.timeoutSeconds') ("Infinity config error did not name the field: " + $message)
        $rawPath = Join-Path $root 'raw.json'
        Write-RawJson -Path $rawPath -Text '{"outer":{"inner":[-Infinity]}}'
        $message = Get-ErrorText { Read-SUJsonFile -Path $rawPath }
        Assert-True ($message -match 'non-finite' -and $message -match 'outer\.inner\[0\]') ("Nested -Infinity error mismatch: " + $message)
    }

    Invoke-HardeningTest 'config validators reject non-finite numbers and invalid types' {
        $config = Get-SUDefaultConfig
        $config.safety.cpu.thresholdPercent = [double]::NaN
        $message = Get-ErrorText { Test-SUConfig -Config $config }
        Assert-True ($message -match 'safety\.cpu\.thresholdPercent must be a finite number') ("NaN field error mismatch: " + $message)
        $config = Get-SUDefaultConfig
        $config.safety.network.timeoutSeconds = [double]::PositiveInfinity
        $message = Get-ErrorText { Test-SUConfig -Config $config }
        Assert-True ($message -match 'safety\.network\.timeoutSeconds must be a finite number') ("Infinity field error mismatch: " + $message)
        Assert-True (-not (Test-SUConfigNumberValue -Value ([double]::NaN))) 'Test-SUConfigNumberValue accepted NaN.'
        Assert-True (-not (Test-SUConfigNumberValue -Value ([double]::NegativeInfinity))) 'Test-SUConfigNumberValue accepted -Infinity.'
        $writePath = Join-Path $tempBase 'nonfinite-write.json'
        $message = Get-ErrorText { Write-SUJsonAtomic -Path $writePath -Object ([pscustomobject]@{ value = [double]::NaN }) }
        Assert-True ($message -match 'non-finite') 'Write-SUJsonAtomic did not reject NaN.'
        Assert-True (-not (Test-Path -LiteralPath $writePath)) 'Write-SUJsonAtomic left a file after rejecting NaN.'
    }

    Invoke-HardeningTest 'config rejects invalid UTF-8 files explicitly' {
        $root = New-HardeningRoot 'utf8-invalid'
        $path = Join-Path $root 'bad.json'
        [IO.File]::WriteAllBytes($path, [byte[]](0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xC4, 0xE3, 0x22, 0x7D))
        $message = Get-ErrorText { Read-SUJsonFile -Path $path }
        Assert-True ($message -match 'not valid UTF-8') ("Invalid UTF-8 error mismatch: " + $message)
    }

    Invoke-HardeningTest 'config rejects unsafe source names and enforces trust settings' {
        $badSources = @('--evil', 'evil source', "evil`nsource", 'bad"source')
        foreach ($sourceName in $badSources) {
            $config = Get-SUDefaultConfig
            $config.winget.sources = @($sourceName)
            $message = Get-ErrorText { Test-SUConfig -Config $config }
            Assert-True ($message -match 'winget\.sources\[0\]') ("Unsafe source was accepted ({0}): {1}" -f $sourceName, $message)
        }
        $config = Get-SUDefaultConfig
        $config.winget.excludedSources = @('-bad')
        $message = Get-ErrorText { Test-SUConfig -Config $config }
        Assert-True ($message -match 'winget\.excludedSources\[0\]') 'Unsafe excluded source was accepted.'
        $config = Get-SUDefaultConfig
        Assert-True ($config.winget.allowUntrustedPath -is [bool] -and -not $config.winget.allowUntrustedPath) 'allowUntrustedPath must default to false.'
        Assert-True (@($config.winget.trustedPaths).Count -eq 0) 'trustedPaths must default to empty.'
        $config.winget.allowUntrustedPath = 'false'
        $message = Get-ErrorText { Test-SUConfig -Config $config }
        Assert-True ($message -match 'winget\.allowUntrustedPath') 'String allowUntrustedPath was accepted.'
        $config = Get-SUDefaultConfig
        $config.winget.trustedPaths = @('relative\winget.exe')
        $message = Get-ErrorText { Test-SUConfig -Config $config }
        Assert-True ($message -match 'winget\.trustedPaths\[0\] must be an absolute file path') ("Relative trusted path was accepted: " + $message)
    }

    Invoke-HardeningTest 'log writes escape control characters and forged lines' {
        $root = New-HardeningRoot 'log-injection'
        $payload = "bad`r`n2026-01-01 00:00:00 [ERROR] [forged_event] forged entry"
        $escapePayload = "x" + [char]0x1B + "[31mred"
        Write-SULog -Event 'test_event' -Level 'INFO' -Message 'hello' -Data @{ source = $payload; esc = $escapePayload }
        $logPath = Join-Path $root 'logs\silentupdate.log'
        Assert-True (Test-Path -LiteralPath $logPath) 'Log file was not created.'
        $raw = [IO.File]::ReadAllText($logPath, $utf8NoBom)
        $lines = @($raw -split "`r`n" | Where-Object { $_ -ne '' })
        Assert-True ($lines.Count -eq 1) ("Log injection produced multiple lines: " + $lines.Count)
        Assert-True ($lines[0].Contains('\r\n')) 'Newline was not escaped in the log line.'
        Assert-True (-not $raw.Contains([string][char]0x1B)) 'ESC control character was not removed from the log.'
        $tail = Get-SULogTail -Lines 5
        Assert-True (@($tail).Count -eq 1 -and @($tail)[0].Contains('test_event')) 'Get-SULogTail did not return the sanitized line.'
    }

    Invoke-HardeningTest 'log tail ignores overflowing rotation names and rotation bounds are clamped' {
        $root = New-HardeningRoot 'log-rotation'
        $logDir = Join-Path $root 'logs'
        Write-Utf8File -Path (Join-Path $logDir 'silentupdate.log') -Text ("active-line`r`n")
        Write-Utf8File -Path (Join-Path $logDir 'silentupdate.log.1') -Text ("rotated-one`r`n")
        Write-Utf8File -Path (Join-Path $logDir 'silentupdate.log.99999999999') -Text ("overflow-line`r`n")
        $tail = Get-SULogTail -Lines 10
        $joined = (@($tail) -join "`n")
        Assert-True ($joined.Contains('active-line') -and $joined.Contains('rotated-one')) 'Get-SULogTail missed valid log files.'
        Assert-True (-not $joined.Contains('overflow-line')) 'Get-SULogTail included an invalid rotation suffix.'
        $config = Get-SUDefaultConfig
        $config.logging.maxFiles = 2147483647
        $message = Get-ErrorText { Test-SUConfig -Config $config }
        Assert-True ($message -match 'logging\.maxFiles must be <= 100') ("Unbounded maxFiles was accepted: " + $message)
        $config = Get-SUDefaultConfig
        $config.logging.maxFileBytes = 2147483647
        $message = Get-ErrorText { Test-SUConfig -Config $config }
        Assert-True ($message -match 'logging\.maxFileBytes must be <= 67108864') ("Unbounded maxFileBytes was accepted: " + $message)
        $badConfig = [pscustomobject]@{ logging = [pscustomobject]@{ maxFileBytes = 'huge'; maxFiles = 'false' } }
        $logConfig = Get-SULogConfig -Config $badConfig
        Assert-True ([int]$logConfig.maxFiles -eq 5 -and [long]$logConfig.maxFileBytes -eq 2097152) 'Get-SULogConfig did not fall back to safe defaults for invalid types.'
    }

    Invoke-HardeningTest 'winget resolver rejects PATH-hijacked executables by default' {
        $root = New-HardeningRoot 'winget-hijack'
        $fakeDir = Join-Path $root 'fakebin'
        [void](New-Item -ItemType Directory -Path $fakeDir -Force)
        $fakePath = Join-Path $fakeDir 'winget.exe'
        $sourceExe = Join-Path $env:SystemRoot 'System32\whoami.exe'
        Copy-Item -LiteralPath $sourceExe -Destination $fakePath -Force
        $originalPath = [string]$env:PATH
        try {
            $env:PATH = $fakeDir + ';' + $originalPath
            $message = Get-ErrorText { Get-SUWingetExecutable }
            Assert-True ($message -ne '') 'PATH-hijacked winget.exe was accepted.'
            Assert-True ($message -match 'outside the trusted WindowsApps') ("Hijack error did not explain untrusted location: " + $message)
            Assert-True ($message -match 'allowUntrustedPath') 'Hijack error did not mention the opt-in setting.'

            $config = Get-SUDefaultConfig
            $config.winget.allowUntrustedPath = $true
            $config.winget.trustedPaths = @($fakePath)
            Write-SUJsonAtomic -Path (Join-Path $root 'config.json') -Object $config -Depth 12
            try {
                $resolved = Get-SUWingetExecutable
                Assert-True ($resolved.Equals($fakePath, [StringComparison]::OrdinalIgnoreCase)) ("Explicit whitelist did not resolve to the configured path: " + $resolved)
            }
            catch {
                throw ("Explicit whitelist was rejected: " + $_.Exception.Message)
            }
        }
        finally {
            $env:PATH = $originalPath
        }
    }

    Invoke-HardeningTest 'winget resolver still finds the normal WindowsApps alias' {
        $root = New-HardeningRoot 'winget-normal'
        $localAppData = [Environment]::GetFolderPath('LocalApplicationData')
        if ([string]::IsNullOrWhiteSpace($localAppData)) { $localAppData = [string]$env:LOCALAPPDATA }
        $canonical = Join-Path $localAppData 'Microsoft\WindowsApps\winget.exe'
        if (-not (Test-Path -LiteralPath $canonical)) {
            Write-Host '[SKIP] winget AppExecutionAlias is not present on this machine.'
            return
        }
        $resolved = Get-SUWingetExecutable
        Assert-True ($resolved.Equals($canonical, [StringComparison]::OrdinalIgnoreCase)) ("Normal winget resolution changed: " + $resolved)
        $decision = Get-SUWingetExecutableTrustDecision -CandidatePath $canonical -Config (Get-SUDefaultConfig)
        Assert-True ($decision.Trusted -and $decision.Kind -eq 'app_execution_alias') 'Canonical winget alias trust decision was not app_execution_alias.'
    }

    Invoke-HardeningTest 'history reader rejects string entries and invalid maxEntries types' {
        $root = New-HardeningRoot 'history-types'
        $historyPath = Join-Path $root 'history.json'
        Write-RawJson -Path $historyPath -Text '{"schemaVersion":1,"entries":"false"}'
        $history = Read-SUHistory
        Assert-True ($null -ne $history -and (@($history.entries).Count -eq 0)) 'String history entries were treated as a collection.'
        Write-RawJson -Path $historyPath -Text '{"schemaVersion":1,"entries":["bad",{"Status":"success","PackageId":"Good.App"}]}'
        $history = Read-SUHistory
        Assert-True (@($history.entries).Count -eq 1) 'Non-object history entries were not discarded.'
        $badConfig = [pscustomobject]@{ history = [pscustomobject]@{ maxEntries = 'false' } }
        Add-SUHistoryEntry -Entry ([pscustomobject]@{ Status = 'success'; PackageId = 'Good.App' }) -Config $badConfig
        $history = Read-SUHistory
        Assert-True (@($history.entries).Count -eq 2) 'Add-SUHistoryEntry did not fall back to the default maxEntries bound.'
    }

    Invoke-HardeningTest 'transaction log tail keeps the newest lines across rotations' {
        $root = New-HardeningRoot 'transaction-tail'
        $txnDir = Get-SUTransactionLogDirectory
        if (-not (Test-Path -LiteralPath $txnDir)) { [void](New-Item -ItemType Directory -Path $txnDir -Force) }
        $resetTxnDir = {
            if (Test-Path -LiteralPath $txnDir) {
                Get-ChildItem -LiteralPath $txnDir -Force | Remove-Item -Force -Recurse -ErrorAction SilentlyContinue
            }
            [void](New-Item -ItemType Directory -Path $txnDir -Force)
        }
        $makeLines = {
            param([string]$Prefix, [int]$Count)
            $items = New-Object 'System.Collections.Generic.List[string]'
            for ($i = 1; $i -le $Count; $i++) { $items.Add(("{0}-{1:D2}" -f $Prefix, $i)) }
            return (($items.ToArray() -join "`r`n") + "`r`n")
        }
        $setTime = {
            param([string]$Path, [int]$Minute)
            $stamp = [DateTime]::SpecifyKind((New-Object DateTime(2026, 1, 1, 10, $Minute, 0)), [DateTimeKind]::Utc)
            [IO.File]::SetLastWriteTimeUtc($Path, $stamp)
        }

        & $resetTxnDir
        $singlePath = Join-Path $txnDir '20260101-100000-000-single.log'
        Write-Utf8File -Path $singlePath -Text (& $makeLines 'single' 5)
        $tail = @(Get-SUTransactionLogTail -Lines 10)
        Assert-True ($tail.Count -eq 5) ("Single transaction tail count mismatch: " + $tail.Count)
        Assert-True ((($tail -join "`n") -match 'single-01' -and ($tail -join "`n") -match 'single-05')) 'Single transaction tail missed lines.'

        & $resetTxnDir
        $oldPath = Join-Path $txnDir '20260101-100000-000-old.log'
        $newPath = Join-Path $txnDir '20260101-100100-000-new.log'
        Write-Utf8File -Path $oldPath -Text (& $makeLines 'old' 5)
        Write-Utf8File -Path $newPath -Text (& $makeLines 'new' 20)
        & $setTime $oldPath 0
        & $setTime $newPath 1
        $tail = @(Get-SUTransactionLogTail -Lines 10)
        $joined = ($tail -join "`n")
        Assert-True ($tail.Count -eq 10) ("Small -n tail count mismatch: " + $tail.Count)
        Assert-True (-not $joined.Contains('old-')) 'Small -n tail included older transaction lines instead of newest lines.'
        Assert-True ($joined.Contains('new-11') -and $joined.Contains('new-20')) 'Small -n tail did not keep the newest lines of the latest transaction.'

        & $resetTxnDir
        $oldPath = Join-Path $txnDir '20260101-100000-000-old.log'
        $newPath = Join-Path $txnDir '20260101-100100-000-new.log'
        Write-Utf8File -Path $oldPath -Text (& $makeLines 'old' 20)
        Write-Utf8File -Path $newPath -Text (& $makeLines 'new' 3)
        & $setTime $oldPath 0
        & $setTime $newPath 1
        $tail = @(Get-SUTransactionLogTail -Lines 10)
        $joined = ($tail -join "`n")
        Assert-True ($tail.Count -eq 10) ("Large -n tail count mismatch: " + $tail.Count)
        Assert-True ($joined.Contains('new-01') -and $joined.Contains('new-03')) 'Large -n tail dropped the complete latest transaction.'
        Assert-True ($joined.Contains('old-14') -and -not $joined.Contains('old-01')) 'Large -n tail did not keep the newest older lines.'

        & $resetTxnDir
        $firstPath = Join-Path $txnDir '20260101-100200-000-first.log'
        $secondPath = Join-Path $txnDir '20260101-100200-001-second.log'
        Write-Utf8File -Path $firstPath -Text (& $makeLines 'first' 2)
        Write-Utf8File -Path $secondPath -Text (& $makeLines 'second' 2)
        $sameStamp = [DateTime]::SpecifyKind((New-Object DateTime(2026, 1, 1, 10, 2, 0)), [DateTimeKind]::Utc)
        [IO.File]::SetLastWriteTimeUtc($firstPath, $sameStamp)
        [IO.File]::SetLastWriteTimeUtc($secondPath, $sameStamp)
        $tail = @(Get-SUTransactionLogTail -Lines 10)
        Assert-True ($tail.Count -eq 4) ("Same-millisecond tail count mismatch: " + $tail.Count)
        $joined = ($tail -join "`n")
        Assert-True ($joined.IndexOf('first-01') -ge 0 -and $joined.IndexOf('second-02') -gt $joined.IndexOf('first-01')) 'Same-millisecond transaction order was not stable.'
    }

    Write-Host ("Hardening test suite passed. Tests: " + $script:Passed)
}
finally {
    try {
        if ([string]::IsNullOrWhiteSpace($script:SURoot)) {
            Initialize-SUEnvironment -RootPath $projectRoot
        }
        else {
            Initialize-SUEnvironment -RootPath $projectRoot
        }
    }
    catch { }
    if (Test-Path -LiteralPath $tempBase) {
        Remove-Item -LiteralPath $tempBase -Recurse -Force -ErrorAction SilentlyContinue
    }
}
