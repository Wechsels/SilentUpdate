[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$projectRoot = Split-Path -Parent $PSScriptRoot
$powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $powershell -PathType Leaf)) {
    $powershell = (Get-Command powershell.exe -ErrorAction Stop).Source
}
$tempBase = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdateValidatorTests-" + $PID + "-" + [Guid]::NewGuid().ToString('N'))

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-AsciiOnly {
    param([string]$Text, [string]$Label)
    if ($null -eq $Text) { $Text = '' }
    if ($Text -match '[^\x20-\x7E\r\n\t]') {
        throw "$Label contains non-ASCII output: $Text"
    }
}

function Assert-PathIndependent {
    param([string]$Text, [string]$Label)
    if ($null -eq $Text) { $Text = '' }
    if ($Text.IndexOf($tempBase, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        throw "$Label exposes the temporary directory: $Text"
    }
    if ($Text -match '[A-Za-z]:\\') {
        throw "$Label exposes a file system path: $Text"
    }
}

function Quote-Argument {
    param([string]$Value)
    return '"' + ($Value -replace '"', '\"') + '"'
}

function Write-Utf8File {
    param([string]$Path, [string]$Text)
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-FileHashHex {
    param([string]$Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [IO.File]::ReadAllBytes($Path)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '')
    }
    finally {
        $sha.Dispose()
    }
}

function Invoke-ValidationScript {
    param(
        [string]$ScriptPath,
        [string]$CandidatePath,
        [switch]$OmitCandidate
    )
    $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' + (Quote-Argument $ScriptPath)
    if (-not $OmitCandidate) {
        $arguments += ' -CandidatePath ' + (Quote-Argument $CandidatePath)
    }
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $powershell
    $startInfo.Arguments = $arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $startInfo.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    try {
        [void]$process.Start()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(60000)) {
            try { $process.Kill() } catch { }
            throw 'Validation script process timed out.'
        }
        $process.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut   = [string]$stdoutTask.Result
            StdErr   = [string]$stderrTask.Result
        }
    }
    finally {
        $process.Dispose()
    }
}

function Get-InnerException {
    param([Exception]$Exception)
    $current = $Exception
    while ($null -ne $current.InnerException -and (
            $current -is [System.Management.Automation.MethodInvocationException] -or
            $current -is [System.Reflection.TargetInvocationException])) {
        $current = $current.InnerException
    }
    return $current
}

try {
    [void](New-Item -ItemType Directory -Path $tempBase -Force)
    $sandbox = Join-Path $tempBase 'layout with spaces'
    $candidateDir = Join-Path $tempBase 'candidate files'
    [void](New-Item -ItemType Directory -Path (Join-Path $sandbox 'modules') -Force)
    [void](New-Item -ItemType Directory -Path (Join-Path $sandbox 'scripts') -Force)
    [void](New-Item -ItemType Directory -Path $candidateDir -Force)
    Copy-Item -LiteralPath (Join-Path $projectRoot 'src\SilentUpdate') -Destination (Join-Path $sandbox 'modules\SilentUpdate') -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $projectRoot 'resources') -Destination (Join-Path $sandbox 'resources') -Recurse -Force
    $deployedScript = Join-Path $sandbox 'scripts\validate-config.ps1'
    Copy-Item -LiteralPath (Join-Path $projectRoot 'scripts\validate-config.ps1') -Destination $deployedScript -Force

    $sentinelPath = Join-Path $sandbox 'config.json'
    Write-Utf8File -Path $sentinelPath -Text '{ broken sentinel'
    $sentinelHash = Get-FileHashHex -Path $sentinelPath

    Import-Module -Name (Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1') -Force
    Initialize-SUEnvironment -RootPath $projectRoot
    $defaultJson = (Get-SUDefaultConfig) | ConvertTo-Json -Depth 12

    $validPath = Join-Path $candidateDir 'valid default.json'
    $partialPath = Join-Path $candidateDir 'partial.json'
    $invalidPath = Join-Path $candidateDir 'invalid values.json'
    $badJsonPath = Join-Path $candidateDir 'bad json.json'
    $emptyPath = Join-Path $candidateDir 'empty.json'
    $arrayPath = Join-Path $candidateDir 'array root.json'
    $listPath = Join-Path $candidateDir 'list root.json'
    $nullPath = Join-Path $candidateDir 'null root.json'
    $stringPath = Join-Path $candidateDir 'string root.json'
    $emptyObjectPath = Join-Path $candidateDir 'empty object.json'
    $wrongTypePath = Join-Path $candidateDir 'wrong type.json'
    $msstorePath = Join-Path $candidateDir 'msstore enabled.json'
    $legacySourcesPath = Join-Path $candidateDir 'legacy sources only.json'
    $legacyNewFieldsPath = Join-Path $candidateDir 'legacy new fields.json'
    $newFieldsValidPath = Join-Path $candidateDir 'new fields valid.json'
    $newFieldsInvalidPath = Join-Path $candidateDir 'new fields invalid.json'
    $badSourcesPath = Join-Path $candidateDir 'blank source.json'
    $badExcludedPath = Join-Path $candidateDir 'bad excluded sources.json'
    Write-Utf8File -Path $validPath -Text $defaultJson
    Write-Utf8File -Path $partialPath -Text '{"monitor":{"intervalSeconds":120},"safety":{"cpu":{"thresholdPercent":50}}}'
    Write-Utf8File -Path $emptyObjectPath -Text '{}'
    Write-Utf8File -Path $invalidPath -Text '{"schemaVersion":1,"monitor":{"intervalSeconds":0},"logging":{"maxFiles":0}}'
    Write-Utf8File -Path $badJsonPath -Text '{ "schemaVersion": 1, '
    Write-Utf8File -Path $emptyPath -Text '   '
    Write-Utf8File -Path $arrayPath -Text '[]'
    Write-Utf8File -Path $listPath -Text '[1,2]'
    Write-Utf8File -Path $nullPath -Text 'null'
    Write-Utf8File -Path $stringPath -Text '"hello"'
    Write-Utf8File -Path $wrongTypePath -Text '{"schemaVersion":1,"monitor":{"intervalSeconds":"not-a-number"}}'
    Write-Utf8File -Path $msstorePath -Text '{"winget":{"sources":["winget","msstore"],"excludedSources":[]}}'
    Write-Utf8File -Path $legacySourcesPath -Text '{"winget":{"sources":["winget","msstore"]}}'
    Write-Utf8File -Path $legacyNewFieldsPath -Text '{"schemaVersion":1,"monitor":{"intervalSeconds":60},"safety":{"transfer":{"enabled":true,"processNames":["robocopy"]},"conflicts":{"enabled":true,"processNames":["msiexec"],"serviceNames":["msiexec","wuauserv"],"detectWingetCommandLine":true}}}'
    Write-Utf8File -Path $newFieldsValidPath -Text '{"schemaVersion":1,"monitor":{"maxDeferralHours":0},"safety":{"transfer":{"blockResidentSyncClients":true},"conflicts":{"wuauservRequiresActiveInstall":false}}}'
    Write-Utf8File -Path $newFieldsInvalidPath -Text '{"schemaVersion":1,"monitor":{"maxDeferralHours":-1},"safety":{"transfer":{"blockResidentSyncClients":"yes"},"conflicts":{"wuauservRequiresActiveInstall":1}}}'
    $badSourcesPath = Join-Path $candidateDir 'blank source.json'
    Write-Utf8File -Path $badSourcesPath -Text '{"winget":{"sources":["winget"," "]}}'
    Write-Utf8File -Path $badExcludedPath -Text '{"winget":{"excludedSources":"msstore"}}'
    $validHash = Get-FileHashHex -Path $validPath
    $invalidHash = Get-FileHashHex -Path $invalidPath

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $validPath
    Assert-True ($result.ExitCode -eq 0) "Default configuration should be valid. Exit=$($result.ExitCode) Err=$($result.StdErr)"
    Assert-True ($result.StdOut -match 'OK: configuration is valid') 'Valid output was not reported on stdout.'
    Assert-True ([string]::IsNullOrWhiteSpace($result.StdErr)) 'Valid configuration wrote to stderr.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'valid output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'valid output'
    Write-Host '[PASS] default configuration validates with exit code 0'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $partialPath
    Assert-True ($result.ExitCode -eq 0) "Partial configuration should merge defaults and validate. Exit=$($result.ExitCode) Err=$($result.StdErr)"
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'partial output'
    Write-Host '[PASS] partial configuration is merged with defaults'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $emptyObjectPath
    Assert-True ($result.ExitCode -eq 0) "Empty object should merge all defaults and validate. Exit=$($result.ExitCode) Err=$($result.StdErr)"
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'empty object output'
    Write-Host '[PASS] empty object is merged with all defaults'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $msstorePath
    Assert-True ($result.ExitCode -eq 0) "Enabling msstore should validate. Exit=$($result.ExitCode) Err=$($result.StdErr)"
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'msstore output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'msstore output'
    Write-Host '[PASS] explicit msstore source configuration validates'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $legacySourcesPath
    Assert-True ($result.ExitCode -eq 0) "Legacy sources-only configuration should validate. Exit=$($result.ExitCode) Err=$($result.StdErr)"
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'legacy sources output'
    Write-Host '[PASS] legacy sources-only configuration validates after default merge'

    $legacyNewFieldsHash = Get-FileHashHex -Path $legacyNewFieldsPath
    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $legacyNewFieldsPath
    Assert-True ($result.ExitCode -eq 0) "Legacy config without new safety fields should validate. Exit=$($result.ExitCode) Err=$($result.StdErr)"
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'legacy new fields output'
    Assert-True ((Get-FileHashHex -Path $legacyNewFieldsPath) -eq $legacyNewFieldsHash) 'Legacy new-fields candidate was modified by validation.'
    Write-Host '[PASS] legacy config without maxDeferralHours and safety fields validates after default merge'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $newFieldsValidPath
    Assert-True ($result.ExitCode -eq 0) "Explicit new field values should validate. Exit=$($result.ExitCode) Err=$($result.StdErr)"
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'new fields valid output'
    Write-Host '[PASS] explicit new monitor/safety field values validate'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $newFieldsInvalidPath
    Assert-True ($result.ExitCode -ne 0) 'Invalid new field values must fail validation.'
    Assert-True ($result.StdErr -match 'monitor\.maxDeferralHours must be >= 0') 'Negative maxDeferralHours should fail with range error.'
    Assert-True ($result.StdErr -match 'safety\.transfer\.blockResidentSyncClients has an invalid value or data type') 'Non-boolean blockResidentSyncClients should fail.'
    Assert-True ($result.StdErr -match 'safety\.conflicts\.wuauservRequiresActiveInstall has an invalid value or data type') 'Non-boolean wuauservRequiresActiveInstall should fail.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'new fields invalid output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'new fields invalid output'
    Write-Host '[PASS] invalid new monitor/safety field values fail with field-specific errors'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $badSourcesPath
    Assert-True ($result.ExitCode -ne 0) 'Blank source entry must fail validation.'
    Assert-True ($result.StdErr -match 'winget\.sources\[1\] must not be empty') 'Blank source error should name the field.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'blank source output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'blank source output'
    Write-Host '[PASS] blank winget source entries fail with field-specific errors'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $badExcludedPath
    Assert-True ($result.ExitCode -ne 0) 'Non-array excludedSources must fail validation.'
    Assert-True ($result.StdErr -match 'winget\.excludedSources has an invalid value or data type') 'Bad excludedSources error should name the field.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'bad excluded sources output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'bad excluded sources output'
    Write-Host '[PASS] non-array winget excludedSources fails with field-specific errors'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $invalidPath
    Assert-True ($result.ExitCode -ne 0) 'Invalid configuration must return a non-zero exit code.'
    Assert-True ($result.StdErr -match 'CONFIG_VALIDATION_FAILED: Invalid configuration:') 'Invalid configuration should report a useful failure on stderr.'
    Assert-True ($result.StdErr -match 'monitor\.intervalSeconds must be >= 1') 'Invalid report should name monitor.intervalSeconds.'
    Assert-True ($result.StdErr -match 'logging\.maxFiles must be >= 1') 'Invalid report should name logging.maxFiles.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'invalid output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'invalid output'
    Write-Host '[PASS] invalid values fail with useful ASCII-only errors'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $badJsonPath
    Assert-True ($result.ExitCode -ne 0) 'Malformed JSON must fail.'
    Assert-True ($result.StdErr -match 'not valid JSON') 'Malformed JSON should have a clear error.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'malformed JSON output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'malformed JSON output'
    Write-Host '[PASS] malformed JSON fails with ASCII-only path-independent error'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $emptyPath
    Assert-True ($result.ExitCode -ne 0) 'Empty configuration file must fail.'
    Assert-True ($result.StdErr -match 'empty') 'Empty file should have a clear error.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'empty output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'empty output'

    foreach ($rootCase in @($arrayPath, $listPath, $nullPath)) {
        $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $rootCase
        Assert-True ($result.ExitCode -ne 0) 'Non-object configuration root must fail.'
        Assert-True ($result.StdErr -match 'root must be a JSON object') 'Non-object root should have a clear error.'
        Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'root output'
        Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'root output'
    }
    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $stringPath
    Assert-True ($result.ExitCode -ne 0) 'Primitive JSON root must fail.'
    Assert-True ($result.StdErr -match 'not valid JSON|root must be a JSON object') 'Primitive root should have a clear error.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'string root output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'string root output'
    Write-Host '[PASS] empty and non-object configurations fail cleanly'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $wrongTypePath
    Assert-True ($result.ExitCode -ne 0) 'Wrong value type must fail.'
    Assert-True ($result.StdErr -match 'invalid value or data type') 'Wrong type should have a generic ASCII error.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'wrong type output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'wrong type output'
    Write-Host '[PASS] wrong value types fail with ASCII-only error'

    $missingPath = Join-Path $candidateDir 'does-not-exist.json'
    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath $missingPath
    Assert-True ($result.ExitCode -ne 0) 'Missing candidate file must fail.'
    Assert-True ($result.StdErr -match 'not found') 'Missing candidate should have a clear error.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'missing output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'missing output'

    $result = Invoke-ValidationScript -ScriptPath $deployedScript -CandidatePath '' -OmitCandidate
    Assert-True ($result.ExitCode -ne 0) 'Missing -CandidatePath must fail.'
    Assert-True ($result.StdErr -match 'candidate path is required') 'Missing parameter should have a clear error.'
    Assert-AsciiOnly -Text ($result.StdOut + $result.StdErr) -Label 'missing parameter output'
    Assert-PathIndependent -Text ($result.StdOut + $result.StdErr) -Label 'missing parameter output'
    Write-Host '[PASS] missing candidate path fails cleanly'

    Assert-True ((Get-FileHashHex -Path $sentinelPath) -eq $sentinelHash) 'Official config.json sentinel was modified by validation.'
    Assert-True ((Get-FileHashHex -Path $validPath) -eq $validHash) 'Valid candidate file was modified by validation.'
    Assert-True ((Get-FileHashHex -Path $invalidPath) -eq $invalidHash) 'Invalid candidate file was modified by validation.'
    $rootEntries = @(Get-ChildItem -LiteralPath $sandbox -Force | ForEach-Object { $_.Name } | Sort-Object)
    Assert-True (($rootEntries -join ',') -eq 'config.json,modules,resources,scripts') "Validation created unexpected runtime files: $($rootEntries -join ',')"
    Write-Host '[PASS] validation is read-only for candidate and official config'

    $result = Invoke-ValidationScript -ScriptPath (Join-Path $projectRoot 'scripts\validate-config.ps1') -CandidatePath $partialPath
    Assert-True ($result.ExitCode -eq 0) "Source-layout script should resolve module and validate. Exit=$($result.ExitCode) Err=$($result.StdErr)"
    Write-Host '[PASS] source layout resolves module and validates'

    $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $csc -PathType Leaf)) {
        $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
    }
    Assert-True (Test-Path -LiteralPath $csc -PathType Leaf) 'Framework csc.exe was not found.'
    $frameworkDir = Split-Path -Parent $csc
    $validatorDll = Join-Path $tempBase 'ConfigValidatorTest.dll'
    $compilerArgs = @(
        '/nologo',
        '/target:library',
        '/platform:anycpu',
        '/optimize+',
        '/debug-',
        "/out:$validatorDll"
    )
    foreach ($reference in @('mscorlib.dll', 'System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'System.Web.Extensions.dll', 'System.IO.Compression.dll', 'System.IO.Compression.FileSystem.dll')) {
        $compilerArgs += "/reference:$(Join-Path $frameworkDir $reference)"
    }
    $compilerArgs += @(
        (Join-Path $projectRoot 'app\SilentUpdate.Tray\ConfigValidator.cs'),
        (Join-Path $projectRoot 'app\SilentUpdate.Tray\JsonUtil.cs'),
        (Join-Path $projectRoot 'app\SilentUpdate.Tray\AppEnvironment.cs'),
        (Join-Path $projectRoot 'app\SilentUpdate.Tray\NativeMethods.cs'),
        (Join-Path $projectRoot 'app\SilentUpdate.Tray\BackendService.cs')
    )
    $compileOutput = @(& $csc @compilerArgs 2>&1 | ForEach-Object { [string]$_ })
    Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $validatorDll -PathType Leaf)) ("ConfigValidator compilation failed: " + ($compileOutput -join ' | '))
    Write-Host '[PASS] ConfigValidator.cs compiles with C# 5 csc'

    Add-Type -AssemblyName System.Web.Extensions
    $assembly = [Reflection.Assembly]::LoadFrom($validatorDll)
    $runtimeType = $assembly.GetType('SilentUpdateTray.RuntimeInfo', $true)
    $validatorType = $assembly.GetType('SilentUpdateTray.ConfigValidator', $true)
    $jsonUtilType = $assembly.GetType('SilentUpdateTray.JsonUtil', $true)
    $validateMethod = $validatorType.GetMethod('Validate', [Reflection.BindingFlags]::Public -bor [Reflection.BindingFlags]::Static)
    $parseMethod = $jsonUtilType.GetMethod('ParseObject', [Reflection.BindingFlags]::Public -bor [Reflection.BindingFlags]::Static)
    Assert-True ($null -ne $validateMethod) 'ConfigValidator.Validate(RuntimeInfo, Dictionary<string, object>) was not found.'

    $info = [Activator]::CreateInstance($runtimeType, $true)
    $runtimeType.GetField('RootPath').SetValue($info, $sandbox)

    function ConvertTo-CandidateDictionary {
        param([string]$Json)
        $dictionary = $parseMethod.Invoke($null, [object[]]@($Json))
        return ,$dictionary
    }

    function Assert-NoValidatorTempFiles {
        $leftovers = @(Get-ChildItem -LiteralPath $sandbox -Force -Filter '.validate-config.*' -ErrorAction SilentlyContinue)
        Assert-True ($leftovers.Count -eq 0) "ConfigValidator left temporary files behind: $($leftovers.Name -join ',')"
    }

    $candidate = ConvertTo-CandidateDictionary -Json '{"monitor":{"intervalSeconds":120}}'
    [void]$validateMethod.Invoke($null, [object[]]@($info, $candidate))
    Assert-NoValidatorTempFiles
    Assert-True ((Get-FileHashHex -Path $sentinelPath) -eq $sentinelHash) 'ConfigValidator modified official config.json.'
    Write-Host '[PASS] ConfigValidator accepts valid candidate and cleans temp file'

    $candidate = ConvertTo-CandidateDictionary -Json '{"winget":{"sources":["winget","msstore"],"excludedSources":[]}}'
    [void]$validateMethod.Invoke($null, [object[]]@($info, $candidate))
    Assert-NoValidatorTempFiles
    Assert-True ((Get-FileHashHex -Path $sentinelPath) -eq $sentinelHash) 'ConfigValidator modified official config.json for msstore candidate.'
    Write-Host '[PASS] ConfigValidator accepts msstore source candidate read-only'

    $candidate = ConvertTo-CandidateDictionary -Json '{"winget":{"sources":["winget",""]}}'
    $threw = $false
    $failureMessage = ''
    try {
        [void]$validateMethod.Invoke($null, [object[]]@($info, $candidate))
    }
    catch {
        $threw = $true
        $inner = Get-InnerException -Exception $_.Exception
        Assert-True ($inner -is [System.InvalidOperationException]) "Expected InvalidOperationException, got $($inner.GetType().FullName)"
        $failureMessage = [string]$inner.Message
    }
    Assert-True $threw 'ConfigValidator did not reject an empty winget source entry.'
    Assert-True ($failureMessage -match 'winget\.sources\[1\] must not be empty') 'ConfigValidator should expose the winget source detail.'
    Assert-AsciiOnly -Text $failureMessage -Label 'ConfigValidator source exception'
    Assert-PathIndependent -Text $failureMessage -Label 'ConfigValidator source exception'
    Assert-NoValidatorTempFiles
    Assert-True ((Get-FileHashHex -Path $sentinelPath) -eq $sentinelHash) 'ConfigValidator modified official config.json for invalid source candidate.'
    Write-Host '[PASS] ConfigValidator rejects invalid winget source candidate read-only'

    $candidate = ConvertTo-CandidateDictionary -Json '{"schemaVersion":1,"monitor":{"intervalSeconds":0}}'
    $threw = $false
    $failureMessage = ''
    try {
        [void]$validateMethod.Invoke($null, [object[]]@($info, $candidate))
    }
    catch {
        $threw = $true
        $inner = Get-InnerException -Exception $_.Exception
        Assert-True ($inner -is [System.InvalidOperationException]) "Expected InvalidOperationException, got $($inner.GetType().FullName)"
        $failureMessage = [string]$inner.Message
    }
    Assert-True $threw 'ConfigValidator did not throw for an invalid candidate.'
    Assert-True ($failureMessage -match 'Configuration validation failed') 'Exception should state validation failure.'
    Assert-True ($failureMessage -match 'monitor\.intervalSeconds must be >= 1') 'Exception should include validator details.'
    Assert-AsciiOnly -Text $failureMessage -Label 'ConfigValidator exception'
    Assert-PathIndependent -Text $failureMessage -Label 'ConfigValidator exception'
    Assert-NoValidatorTempFiles
    Write-Host '[PASS] ConfigValidator throws useful error and cleans temp file on failure'

    $threw = $false
    try {
        [void]$validateMethod.Invoke($null, [object[]]@($info, $null))
    }
    catch {
        $threw = $true
        $inner = Get-InnerException -Exception $_.Exception
        Assert-True ($inner -is [System.ArgumentNullException]) "Expected ArgumentNullException, got $($inner.GetType().FullName)"
    }
    Assert-True $threw 'ConfigValidator did not reject a null candidate.'
    Write-Host '[PASS] ConfigValidator rejects null candidate'

    Write-Host 'Validator test suite passed.'
}
finally {
    if (Test-Path -LiteralPath $tempBase) {
        Remove-Item -LiteralPath $tempBase -Recurse -Force -ErrorAction SilentlyContinue
    }
}
