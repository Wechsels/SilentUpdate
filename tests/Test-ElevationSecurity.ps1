$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force
$script:Module = Get-Module SilentUpdate

$script:Passed = 0
$script:Failed = 0
$script:Failures = New-Object 'System.Collections.Generic.List[string]'
$tempBase = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdateElevationSecurity-{0}-{1}" -f $PID, [Guid]::NewGuid().ToString('N'))

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Message)
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    if (-not $threw) { throw $Message }
}

function Invoke-SecurityTest {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Passed++
        Write-Host ("[PASS] " + $Name)
    }
    catch {
        $script:Failed++
        $line = "[FAIL] " + $Name + " :: " + $_.Exception.Message
        $script:Failures.Add($line)
        Write-Host $line
        Write-Host $_.ScriptStackTrace
    }
}

function Get-ModuleFunctionBody {
    param([string]$Name)
    return (& $script:Module { param($n) (Get-Item ("function:" + $n)).ScriptBlock } $Name)
}

function Set-ModuleFunction {
    param([string]$Name, [scriptblock]$Body)
    & $script:Module { param($n, $b) Set-Item -Path ("function:" + $n) -Value $b } $Name $Body
}

function New-TestRoot {
    param([string]$Name)
    $root = Join-Path $tempBase $Name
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

function Invoke-SingleArrayArg {
    param([object]$Method, [string[]]$Values)
    $plain = New-Object 'System.Collections.Generic.List[string]'
    foreach ($value in @($Values)) { $plain.Add([string]$value) }
    $argsArray = New-Object object[] 1
    $argsArray[0] = $plain.ToArray()
    return $Method.Invoke($null, $argsArray)
}

function New-InvocationArgs {
    param([string[]]$Values)
    $plain = New-Object 'System.Collections.Generic.List[string]'
    foreach ($value in @($Values)) { $plain.Add([string]$value) }
    $argsArray = New-Object object[] 4
    $argsArray[0] = $plain.ToArray()
    $argsArray[1] = ''
    $argsArray[2] = [long]0
    $argsArray[3] = ''
    return ,$argsArray
}

function Remove-TestTree {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        $resolved = [IO.Path]::GetFullPath($Path)
        $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        if (-not $resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) { return }
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
    catch { }
}

$originalElevated = Get-ModuleFunctionBody 'Test-SUElevated'
$originalStart = Get-ModuleFunctionBody 'Invoke-SUStartProcess'
$originalAdminSid = Get-ModuleFunctionBody 'Get-SUAdministratorsSid'
$originalRuntimeAllowed = Get-ModuleFunctionBody 'Test-SUElevationRuntimeAllowed'
$originalCancelFile = $env:SILENTUPDATE_ELEVATION_CANCEL_FILE
$originalCancelTtl = $env:SILENTUPDATE_ELEVATION_CANCEL_TTL_SECONDS
$originalChildTimeout = $env:SILENTUPDATE_CLI_ELEVATION_TIMEOUT_SECONDS
$originalTestTask = $env:SILENTUPDATE_TEST_TASK

try {
    [void](New-Item -ItemType Directory -Path $tempBase -Force)
    $env:SILENTUPDATE_ELEVATION_CANCEL_FILE = Join-Path $tempBase 'cancel-cache.json'
    Remove-Item Env:\SILENTUPDATE_TEST_TASK -ErrorAction SilentlyContinue

    $root = New-TestRoot 'elevation'
    $config = Read-SUConfig
    $config.elevation.enabled = $true
    Write-SUJsonAtomic -Path (Get-SUPath 'config') -Object $config
    $fakeScript = Join-Path $root 'fake-cli.ps1'
    [IO.File]::WriteAllText($fakeScript, "param([string]`$Command='',[Parameter(ValueFromRemainingArguments=`$true)][string[]]`$Rest=@())`r`nWrite-Host ('CHILD:' + `$Command)`r`nexit 0`r`n", (New-Object Text.UTF8Encoding($false)))

    Invoke-SecurityTest 'Unprotected user-writable runtime is never allowed to self-elevate' {
        Assert-True (-not (Test-SUElevationRuntimeAllowed -RuntimeRoot $root -ScriptPath $fakeScript)) 'User-writable temp runtime was accepted for self-elevation.'
    }

    Set-ModuleFunction 'Test-SUElevationRuntimeAllowed' { param([string]$RuntimeRoot, [string]$ScriptPath) return $true }
    Set-ModuleFunction 'Test-SUElevated' { return $false }
    $global:SUSecMock = @{ Calls = 0; LastArgumentList = ''; Tampers = 0; ThrowCancel = $false; SleepMs = 0 }

    Invoke-SecurityTest 'Elevation wrapper is passed via EncodedCommand without writing a script file' {
        Set-ModuleFunction 'Invoke-SUStartProcess' {
            param([string]$FilePath, [string]$ArgumentList, [string]$Verb, [switch]$Wait, [switch]$PassThru)
            $global:SUSecMock.Calls++
            $global:SUSecMock.LastArgumentList = $ArgumentList
            return (Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WindowStyle Hidden -PassThru)
        }
        $result = Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', 'Vendor.App') -ScriptPath $fakeScript -InformationAction SilentlyContinue
        Assert-True ($result -eq 0) "Expected exit 0, got $result."
        Assert-True ($global:SUSecMock.LastArgumentList -match '-EncodedCommand\s+[A-Za-z0-9+/=]+') 'Elevation did not use -EncodedCommand.'
        Assert-True ($global:SUSecMock.LastArgumentList -notmatch '(?i)-File\b') 'Elevation still passes -File.'
        Assert-True ($global:SUSecMock.LastArgumentList -notmatch '(?i)run-elevated\.ps1') 'Elevation still references run-elevated.ps1.'
        $leftovers = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'SilentUpdate-elevate-*' -ErrorAction SilentlyContinue)
        Assert-True ($leftovers.Count -eq 0) 'Elevation temp directory was not cleaned up.'
    }

    Invoke-SecurityTest 'Tampered output result is rejected by nonce and hash validation' {
        Remove-Item -LiteralPath $env:SILENTUPDATE_ELEVATION_CANCEL_FILE -ErrorAction SilentlyContinue
        Set-ModuleFunction 'Invoke-SUStartProcess' {
            param([string]$FilePath, [string]$ArgumentList, [string]$Verb, [switch]$Wait, [switch]$PassThru)
            $global:SUSecMock.Calls++
            $process = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WindowStyle Hidden -PassThru
            try { [void]$process.WaitForExit(30000) } catch { }
            $dirs = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'SilentUpdate-elevate-*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)
            if ($dirs.Count -gt 0) {
                $output = Join-Path $dirs[0].FullName 'output.txt'
                try { [IO.File]::WriteAllText($output, 'FORGED-SUCCESS', (New-Object Text.UTF8Encoding($false))); $global:SUSecMock.Tampers++ } catch { }
            }
            return $process
        }
        $oldTamper = $global:SUSecMock.Tampers
        $result = Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', 'Tamper.App') -ScriptPath $fakeScript -InformationAction SilentlyContinue
        Assert-True ($result -eq 1) "Tampered output must fail with exit 1, got $result."
        Assert-True ($global:SUSecMock.Tampers -gt $oldTamper) 'Tamper hook did not run.'
    }

    Invoke-SecurityTest 'Cancellation cache is persisted across CLI processes' {
        Remove-Item -LiteralPath $env:SILENTUPDATE_ELEVATION_CANCEL_FILE -ErrorAction SilentlyContinue
        Set-ModuleFunction 'Invoke-SUStartProcess' {
            param([string]$FilePath, [string]$ArgumentList, [string]$Verb, [switch]$Wait, [switch]$PassThru)
            $global:SUSecMock.Calls++
            throw (New-Object System.ComponentModel.Win32Exception(1223))
        }
        $before = $global:SUSecMock.Calls
        $first = Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', 'Cancel.App') -ScriptPath $fakeScript -InformationAction SilentlyContinue
        Assert-True ($first -eq 2) "First cancellation should return 2, got $first."
        & $script:Module { $script:SUElevationCancelledRequests = @{} }
        $second = Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', 'Cancel.App') -ScriptPath $fakeScript -InformationAction SilentlyContinue
        Assert-True ($second -eq 2) "Cached cancellation should return 2, got $second."
        Assert-True (($global:SUSecMock.Calls - $before) -eq 1) 'Cached cancellation prompted UAC again in a new CLI process.'
        $env:SILENTUPDATE_ELEVATION_CANCEL_TTL_SECONDS = '1'
        $third = Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', 'Cancel.App') -ScriptPath $fakeScript -InformationAction SilentlyContinue
        Assert-True ($third -eq 2) "Cached cancellation should still return 2, got $third."
        Assert-True (($global:SUSecMock.Calls - $before) -eq 1) 'Cancel TTL should not affect unexpired entry.'
    }

    Invoke-SecurityTest 'Elevated CLI child times out and is terminated' {
        Remove-Item -LiteralPath $env:SILENTUPDATE_ELEVATION_CANCEL_FILE -ErrorAction SilentlyContinue
        $slowScript = Join-Path $root 'slow-cli.ps1'
        $slowMarker = Join-Path $root 'slow-marker.txt'
        $slowLines = @(
            'param([string]$Command = "", [Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest = @())'
            'Start-Sleep -Seconds 10'
            "[IO.File]::WriteAllText('" + $slowMarker.Replace("'", "''") + "', 'done')"
            'exit 0'
        )
        [IO.File]::WriteAllText($slowScript, ($slowLines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($true)))
        $env:SILENTUPDATE_CLI_ELEVATION_TIMEOUT_SECONDS = '1'
        Set-ModuleFunction 'Invoke-SUStartProcess' {
            param([string]$FilePath, [string]$ArgumentList, [string]$Verb, [switch]$Wait, [switch]$PassThru)
            $global:SUSecMock.Calls++
            return (Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WindowStyle Hidden -PassThru)
        }
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $result = Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', 'Slow.App') -ScriptPath $slowScript -InformationAction SilentlyContinue
        $watch.Stop()
        Assert-True ($result -eq 1) "Timed out elevated child should return 1, got $result."
        Assert-True ($watch.Elapsed.TotalSeconds -lt 8) ("Timeout took too long: " + $watch.Elapsed.TotalSeconds)
        Start-Sleep -Milliseconds 300
        Assert-True (-not (Test-Path -LiteralPath $slowMarker)) 'Timed out child continued running and wrote its marker.'
        Remove-Item Env:\SILENTUPDATE_CLI_ELEVATION_TIMEOUT_SECONDS -ErrorAction SilentlyContinue
    }

    Invoke-SecurityTest 'Highest task registration rejects a user-writable runtime directory' {
        $unsafeRoot = Join-Path $tempBase 'unsafe-root'
        [void](New-Item -ItemType Directory -Path (Join-Path $unsafeRoot 'scripts') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $unsafeRoot 'modules\SilentUpdate') -Force)
        [IO.File]::WriteAllText((Join-Path $unsafeRoot 'scripts\start-hidden.vbs'), 'x', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $unsafeRoot 'modules\SilentUpdate\a.ps1'), 'x', (New-Object Text.UTF8Encoding($false)))
        Assert-True (-not (Test-SUAdminProtectedRuntimeForHighestTask -RuntimeRoot $unsafeRoot)) 'User-writable runtime was accepted as ACL protected.'
        Assert-Throws { Assert-SUAdminProtectedRuntimeForHighestTask -RuntimeRoot $unsafeRoot } 'Highest task ACL assertion did not throw for user-writable runtime.'
    }

    Invoke-SecurityTest 'Simulated admin ACL protects code paths while data files stay writable' {
        $simRoot = Join-Path $tempBase 'sim-root'
        [void](New-Item -ItemType Directory -Path (Join-Path $simRoot 'scripts') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $simRoot 'modules\SilentUpdate\Private') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $simRoot 'resources') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $simRoot 'logs') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $simRoot 'tmp') -Force)
        [IO.File]::WriteAllText((Join-Path $simRoot 'scripts\start-hidden.vbs'), 'x', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $simRoot 'modules\SilentUpdate\Private\a.ps1'), 'x', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $simRoot 'resources\messages.json'), '{}', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $simRoot 'config.json'), '{}', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $simRoot 'install.json'), '{"product":"SilentUpdate"}', (New-Object Text.UTF8Encoding($false)))
        Set-ModuleFunction 'Get-SUAdministratorsSid' { return [Security.Principal.WindowsIdentity]::GetCurrent().User }
        try {
            Set-SUAdminProtectedRuntimeAcl -RuntimeRoot $simRoot
            Assert-True (Test-SUAdminProtectedRuntimeForHighestTask -RuntimeRoot $simRoot) 'Simulated protected runtime failed verification.'
            $scriptAcl = Get-Acl -LiteralPath (Join-Path $simRoot 'scripts\start-hidden.vbs')
            Assert-True $scriptAcl.AreAccessRulesProtected 'Script ACL inheritance was not disabled.'
            Initialize-SUEnvironment -RootPath $simRoot
            Write-SUJsonAtomic -Path (Join-Path $simRoot 'config.json') -Object ([pscustomobject]@{ test = 1 })
            Write-SUJsonAtomic -Path (Join-Path $simRoot 'state.json') -Object ([pscustomobject]@{ test = 2 })
            Assert-True (([IO.File]::ReadAllText((Join-Path $simRoot 'config.json'))) -match 'test') 'Config data file was locked out.'
            Assert-True (([IO.File]::ReadAllText((Join-Path $simRoot 'scripts\start-hidden.vbs'))) -eq 'x') 'Script file was not readable.'
            $usersSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinUsersSid, $null)
            $badAcl = Get-Acl -LiteralPath (Join-Path $simRoot 'scripts\start-hidden.vbs')
            $badAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, [System.Security.AccessControl.FileSystemRights]::Modify, [System.Security.AccessControl.InheritanceFlags]::None, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
            $scriptItem = New-Object IO.FileInfo((Join-Path $simRoot 'scripts\start-hidden.vbs'))
            $scriptItem.SetAccessControl($badAcl)
            Assert-True (-not (Test-SUAdminProtectedRuntimeForHighestTask -RuntimeRoot $simRoot)) 'ACL verification did not detect a Users write ACE.'
        }
        finally {
            try { Remove-Item -LiteralPath $simRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
            Set-ModuleFunction 'Get-SUAdministratorsSid' $originalAdminSid
        }
    }

    Invoke-SecurityTest 'Staged code tree stays protected when reinstalling with admin mode off' {
        $srcRoot = Join-Path $tempBase 'protect-src'
        $runtimeRoot = Join-Path $tempBase 'protect-runtime'
        [void](New-Item -ItemType Directory -Path (Join-Path $srcRoot 'src\SilentUpdate\Private') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $srcRoot 'scripts') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $srcRoot 'resources') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $runtimeRoot 'scripts') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $runtimeRoot 'modules') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $runtimeRoot 'resources') -Force)
        [IO.File]::WriteAllText((Join-Path $srcRoot 'src\SilentUpdate\Private\Cli.ps1'), 'x', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $srcRoot 'scripts\start-hidden.vbs'), 'x', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $srcRoot 'resources\messages.json'), '{}', (New-Object Text.UTF8Encoding($false)))
        Set-ModuleFunction 'Get-SUAdministratorsSid' { return [Security.Principal.WindowsIdentity]::GetCurrent().User }
        try {
            Set-SUAdminProtectedRuntimeAcl -RuntimeRoot $runtimeRoot
            Copy-SURuntimeFiles -SourceRoot $srcRoot -RuntimeRoot $runtimeRoot -ProtectCodeTree
            Assert-True (Test-SUPathTreeAclPolicy -Root (Join-Path $runtimeRoot 'modules\SilentUpdate') -Mode 'Code') 'Reinstalled modules tree lost code ACL protection.'
            Assert-True (Test-SUPathTreeAclPolicy -Root (Join-Path $runtimeRoot 'scripts') -Mode 'Code') 'Reinstalled scripts tree lost code ACL protection.'
            Assert-True (Test-SUPathTreeAclPolicy -Root (Join-Path $runtimeRoot 'resources') -Mode 'Code') 'Reinstalled resources tree lost code ACL protection.'
            Assert-True (Test-SUAdminProtectedRuntimeForHighestTask -RuntimeRoot $runtimeRoot) 'Protected runtime failed verification after reinstall.'
        }
        finally {
            Set-ModuleFunction 'Get-SUAdministratorsSid' $originalAdminSid
        }
    }

    Invoke-SecurityTest 'BackendService compiles with C# 5 and enforces elevation guards' {
        $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
        if (-not (Test-Path -LiteralPath $csc -PathType Leaf)) {
            $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
        }
        Assert-True (Test-Path -LiteralPath $csc -PathType Leaf) 'Framework csc.exe was not found.'
        $frameworkDir = Split-Path -Parent $csc
        $dll = Join-Path $tempBase 'BackendServiceSecurityTest.dll'
        $compilerArgs = @('/nologo', '/codepage:65001', '/target:library', '/platform:anycpu', '/optimize+', '/debug-', ("/out:" + $dll))
        foreach ($reference in @('mscorlib.dll', 'System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'System.Web.Extensions.dll', 'System.IO.Compression.dll', 'System.IO.Compression.FileSystem.dll')) {
            $compilerArgs += ("/reference:" + (Join-Path $frameworkDir $reference))
        }
        $compilerArgs += @(
            (Join-Path $projectRoot 'app\SilentUpdate.Tray\JsonUtil.cs'),
            (Join-Path $projectRoot 'app\SilentUpdate.Tray\AppEnvironment.cs'),
            (Join-Path $projectRoot 'app\SilentUpdate.Tray\NativeMethods.cs'),
            (Join-Path $projectRoot 'app\SilentUpdate.Tray\BackendService.cs')
        )
        $compileOutput = @(& $csc @compilerArgs 2>&1 | ForEach-Object { [string]$_ })
        Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $dll -PathType Leaf)) ("BackendService compilation failed: " + ($compileOutput -join ' | '))
        Add-Type -AssemblyName System.Web.Extensions
        $assembly = [Reflection.Assembly]::LoadFrom($dll)
        $helperType = $assembly.GetType('SilentUpdateTray.ElevationHelper', $true)
        $backendType = $assembly.GetType('SilentUpdateTray.BackendService', $true)
        $aclType = $assembly.GetType('SilentUpdateTray.PathAclGuard', $true)
        $flags = [Reflection.BindingFlags]::Static -bor [Reflection.BindingFlags]::NonPublic -bor [Reflection.BindingFlags]::Public

        $forbidden = $helperType.GetMethod('HasForbiddenTestSurface', $flags)
        Assert-True ($null -ne $forbidden) 'HasForbiddenTestSurface not found.'
        Assert-True ([bool](Invoke-SingleArrayArg -Method $forbidden -Values @('--elevated-apply', '--test-root', 'x'))) 'Test root arg was not rejected.'
        Assert-True (-not [bool](Invoke-SingleArrayArg -Method $forbidden -Values @('--elevated-apply', '--elevation-token', ('a' * 32)))) 'Clean helper args were rejected.'
        $env:SILENTUPDATE_TEST_TASK = 'Injected-Task'
        try {
            Assert-True ([bool](Invoke-SingleArrayArg -Method $forbidden -Values @('--elevated-apply', '--elevation-token', ('a' * 32)))) 'SILENTUPDATE_TEST_TASK was not rejected.'
        }
        finally { Remove-Item Env:\SILENTUPDATE_TEST_TASK -ErrorAction SilentlyContinue }

        $validInvocation = $helperType.GetMethod('IsValidInvocation', $flags)
        Assert-True ($null -ne $validInvocation) 'IsValidInvocation not found.'
        $token = '0123456789abcdef0123456789abcdef'
        $callArgs = New-InvocationArgs -Values @('--elevated-apply')
        $okNoToken = [bool]$validInvocation.Invoke($null, $callArgs)
        Assert-True (-not $okNoToken) 'Tokenless --elevated-apply was accepted.'
        $callArgs = New-InvocationArgs -Values @('--elevated-apply', '--elevation-token', $token)
        $okToken = [bool]$validInvocation.Invoke($null, $callArgs)
        Assert-True ($okToken -and [string]$callArgs[1] -eq $token) 'Valid token invocation was rejected.'
        $callArgs = New-InvocationArgs -Values @('--elevated-apply', '--test-root', 'C:\x')
        Assert-True (-not [bool]$validInvocation.Invoke($null, $callArgs)) 'Helper invocation accepted test-root.'
        $badResult = 'C:\Windows\Temp\result.json'
        $callArgs = New-InvocationArgs -Values @('--elevated-apply', '--elevation-token', $token, '--elevation-result', $badResult)
        Assert-True (-not [bool]$validInvocation.Invoke($null, $callArgs)) 'Helper invocation accepted an unsafe result path.'
        $secureDir = Join-Path ([IO.Path]::GetTempPath()) ('SilentUpdate-elev-' + [Guid]::NewGuid().ToString('N'))
        $secureResult = Join-Path $secureDir 'result.json'
        $callArgs = New-InvocationArgs -Values @('--elevated-apply', '--elevation-token', $token, '--elevation-result', $secureResult)
        Assert-True ([bool]$validInvocation.Invoke($null, $callArgs)) 'Helper invocation rejected a valid secure result path.'

        $fakeRuntime = Join-Path $tempBase 'csharp-acl-root'
        [void](New-Item -ItemType Directory -Path (Join-Path $fakeRuntime 'scripts') -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $fakeRuntime 'modules') -Force)
        [IO.File]::WriteAllText((Join-Path $fakeRuntime 'scripts\start-hidden.vbs'), 'x')
        $isProtected = $aclType.GetMethod('IsRuntimeAdminProtected', $flags)
        $isProtectedArgs = New-Object object[] 1
        $isProtectedArgs[0] = [string]$fakeRuntime
        Assert-True (-not [bool]$isProtected.Invoke($null, $isProtectedArgs)) 'User-owned runtime was reported as admin protected.'
        $tryCreate = $aclType.GetMethod('TryCreateProtectedDirectory', $flags)
        $createArgs = New-Object object[] 2
        $createArgs[0] = [string]$secureDir
        $createArgs[1] = ''
        $created = [bool]$tryCreate.Invoke($null, $createArgs)
        if ($created) { Remove-TestTree $secureDir }
        $currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        $isElevatedAdmin = $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if ($isElevatedAdmin) {
            Assert-True $created 'Protected report directory creation failed for an elevated administrator.'
        }
        else {
            Assert-True (-not $created) 'Protected report directory creation succeeded without administrator rights.'
        }

        $validate = $backendType.GetMethod('ValidateElevationReport', $flags, $null, [Type[]]@([string], [bool], [string], [int], [bool]), $null)
        Assert-True ($null -ne $validate) 'ValidateElevationReport overload not found.'
        $forgedDir = Join-Path $tempBase 'forged-result'
        [void](New-Item -ItemType Directory -Path $forgedDir -Force)
        $forgedPath = Join-Path $forgedDir 'result.json'
        $forged = [pscustomobject]@{ schemaVersion = 1; ok = $true; message = 'forged'; exitCode = 0; elevated = $true; enabled = $true; token = $token; testMode = $false }
        [IO.File]::WriteAllText($forgedPath, ($forged | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
        $validationArgs = New-Object object[] 5
        $validationArgs[0] = [string]$forgedPath
        $validationArgs[1] = $true
        $validationArgs[2] = [string]$token
        $validationArgs[3] = [int]0
        $validationArgs[4] = $true
        $validationResult = $validate.Invoke($null, $validationArgs)
        $successProp = $validationResult.GetType().GetProperty('Success')
        Assert-True (-not [bool]$successProp.GetValue($validationResult, $null)) 'Unprotected elevation report was accepted.'
        $run = $helperType.GetMethod('Run', $flags)
        Assert-True ((Invoke-SingleArrayArg -Method $run -Values @('--elevated-apply')) -eq 1) 'Tokenless Run did not exit 1.'
        $beforeEnv = $env:SILENTUPDATE_TEST_TASK
        try {
            $env:SILENTUPDATE_TEST_TASK = 'Injected-Task'
            Assert-True ((Invoke-SingleArrayArg -Method $run -Values @('--elevated-apply', '--elevation-token', $token)) -eq 1) 'Run accepted SILENTUPDATE_TEST_TASK.'
        }
        finally {
            if ($null -eq $beforeEnv) { Remove-Item Env:\SILENTUPDATE_TEST_TASK -ErrorAction SilentlyContinue }
            else { $env:SILENTUPDATE_TEST_TASK = $beforeEnv }
        }
    }
}
finally {
    Set-ModuleFunction 'Test-SUElevated' $originalElevated
    Set-ModuleFunction 'Invoke-SUStartProcess' $originalStart
    Set-ModuleFunction 'Get-SUAdministratorsSid' $originalAdminSid
    Set-ModuleFunction 'Test-SUElevationRuntimeAllowed' $originalRuntimeAllowed
    Remove-Variable -Name SUSecMock -Scope Global -ErrorAction SilentlyContinue
    if ($null -eq $originalCancelFile) { Remove-Item Env:\SILENTUPDATE_ELEVATION_CANCEL_FILE -ErrorAction SilentlyContinue }
    else { $env:SILENTUPDATE_ELEVATION_CANCEL_FILE = $originalCancelFile }
    if ($null -eq $originalCancelTtl) { Remove-Item Env:\SILENTUPDATE_ELEVATION_CANCEL_TTL_SECONDS -ErrorAction SilentlyContinue }
    else { $env:SILENTUPDATE_ELEVATION_CANCEL_TTL_SECONDS = $originalCancelTtl }
    if ($null -eq $originalChildTimeout) { Remove-Item Env:\SILENTUPDATE_CLI_ELEVATION_TIMEOUT_SECONDS -ErrorAction SilentlyContinue }
    else { $env:SILENTUPDATE_CLI_ELEVATION_TIMEOUT_SECONDS = $originalChildTimeout }
    if ($null -eq $originalTestTask) { Remove-Item Env:\SILENTUPDATE_TEST_TASK -ErrorAction SilentlyContinue }
    else { $env:SILENTUPDATE_TEST_TASK = $originalTestTask }
    try { Initialize-SUEnvironment -RootPath $projectRoot } catch { }
    Remove-TestTree $tempBase
}

Write-Host ("Elevation security tests passed: " + $script:Passed + "; failed: " + $script:Failed)
if ($script:Failed -gt 0) {
    $script:Failures | ForEach-Object { Write-Host $_ }
    exit 1
}
exit 0
