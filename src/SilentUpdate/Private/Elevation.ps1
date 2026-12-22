$script:SUElevationCancelledRequests = @{}
$script:SULastElevationCancelled = $false

if (-not ('SilentUpdateElevationLauncher' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.IO;
using System.Threading;
public static class SilentUpdateElevationLauncher {
    private sealed class StartState {
        public Process Process;
        public Exception Error;
        public bool Done;
        public bool TimedOut;
        public readonly object Gate = new object();
    }
    public static Process Start(ProcessStartInfo info, int timeoutMilliseconds) {
        StartState state = new StartState();
        Thread thread = new Thread(delegate() {
            try {
                Process started = Process.Start(info);
                lock (state.Gate) {
                    state.Process = started;
                    if (state.TimedOut && started != null) { KillTree(started); }
                }
            } catch (Exception ex) {
                lock (state.Gate) { state.Error = ex; }
            } finally {
                lock (state.Gate) {
                    state.Done = true;
                    Monitor.PulseAll(state.Gate);
                }
            }
        });
        thread.IsBackground = true;
        try { thread.SetApartmentState(ApartmentState.STA); } catch { }
        thread.Start();
        lock (state.Gate) {
            if (!state.Done && timeoutMilliseconds > 0) {
                Monitor.Wait(state.Gate, timeoutMilliseconds);
            }
            if (!state.Done) {
                state.TimedOut = true;
                throw new TimeoutException("Waiting for administrator authorization timed out.");
            }
            if (state.Error != null) { throw state.Error; }
            return state.Process;
        }
    }
    public static void KillTree(Process process) {
        if (process == null) { return; }
        try { if (process.HasExited) { return; } } catch { }
        try {
            string taskkill = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\taskkill.exe");
            ProcessStartInfo kill = new ProcessStartInfo(taskkill, "/PID " + process.Id + " /T /F");
            kill.UseShellExecute = false;
            kill.CreateNoWindow = true;
            kill.WindowStyle = ProcessWindowStyle.Hidden;
            using (Process killer = Process.Start(kill)) {
                if (killer != null) { killer.WaitForExit(5000); }
            }
        } catch { }
        try { if (!process.HasExited) { process.Kill(); } } catch { }
    }
}
'@
}

function Get-SUElevationRequestKey {
    param(
        [string]$Command,
        [string[]]$Arguments = @(),
        [string]$ScriptPath
    )
    $normalizedCommand = ([string]$Command).ToLowerInvariant()
    $normalizedScript = [IO.Path]::GetFullPath($ScriptPath)
    $argumentText = [string]::Join([string][char]1, @($Arguments | ForEach-Object { [string]$_ }))
    return ($normalizedCommand + "`n" + $normalizedScript + "`n" + $argumentText)
}

function Test-SUElevated {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch {
        return $false
    }
}

function Test-SUAdminModeEnabled {
    param([object]$Config)
    if ($null -eq $Config) { return $false }
    $elevationProperty = $Config.PSObject.Properties['elevation']
    if ($null -eq $elevationProperty -or $null -eq $elevationProperty.Value) { return $false }
    $enabledProperty = $elevationProperty.Value.PSObject.Properties['enabled']
    if ($null -eq $enabledProperty) { return $false }
    if (-not ($enabledProperty.Value -is [bool])) { return $false }
    return [bool]$enabledProperty.Value
}

function Get-SUMonitorTaskRunLevel {
    param([object]$Config)
    if (Test-SUAdminModeEnabled -Config $Config) { return 'Highest' }
    return 'Limited'
}

function Get-SUElevationTimeoutSeconds {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][int]$Default
    )
    $raw = [Environment]::GetEnvironmentVariable($Name)
    $parsed = 0
    if (-not [string]::IsNullOrWhiteSpace($raw) -and [int]::TryParse($raw.Trim(), [ref]$parsed) -and $parsed -gt 0) {
        return $parsed
    }
    return $Default
}

function Stop-SUProcessTree {
    param([object]$Process)
    if ($null -eq $Process) { return }
    try { [SilentUpdateElevationLauncher]::KillTree([System.Diagnostics.Process]$Process) } catch { }
}

function Invoke-SUStartProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$ArgumentList = '',
        [string]$Verb,
        [switch]$Wait,
        [switch]$PassThru
    )
    if ($Verb -eq 'RunAs') {
        $timeoutSeconds = Get-SUElevationTimeoutSeconds -Name 'SILENTUPDATE_UAC_TIMEOUT_SECONDS' -Default 120
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $FilePath
        $startInfo.Arguments = $ArgumentList
        $startInfo.Verb = $Verb
        $startInfo.UseShellExecute = $true
        $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
        $process = [SilentUpdateElevationLauncher]::Start($startInfo, ($timeoutSeconds * 1000))
        if ($PassThru) { return $process }
        if ($null -ne $process) { try { $process.Dispose() } catch { } }
        return
    }
    $parameters = @{ FilePath = $FilePath; ArgumentList = $ArgumentList }
    if (-not [string]::IsNullOrWhiteSpace($Verb)) { $parameters['Verb'] = $Verb }
    if ($Wait) { $parameters['Wait'] = $true }
    if ($PassThru) { $parameters['PassThru'] = $true }
    return (Start-Process @parameters)
}

function Test-SUElevationRuntimeAllowed {
    param(
        [string]$RuntimeRoot,
        [string]$ScriptPath
    )
    try {
        if ([string]::IsNullOrWhiteSpace($RuntimeRoot) -or [string]::IsNullOrWhiteSpace($ScriptPath)) { return $false }
        $root = Get-SUNormalizedPath -Path $RuntimeRoot
        $defaultRoot = Get-SUNormalizedPath -Path (Get-SUDefaultRoot)
        if (-not $root.Equals($defaultRoot, [StringComparison]::OrdinalIgnoreCase)) { return $false }
        $scriptsRoot = Join-Path $root 'scripts'
        $fullScript = Get-SUNormalizedPath -Path $ScriptPath
        if (-not (Test-SUPathSameOrChild -Parent $scriptsRoot -Child $fullScript)) { return $false }
        return (Test-SUAdminProtectedRuntimeForHighestTask -RuntimeRoot $root)
    }
    catch { return $false }
}

function Test-SUUninstallNeedsElevation {
    param(
        [object]$Config,
        [object]$Metadata
    )
    try {
        $rootPath = Get-SURootPath
        if ([string]::IsNullOrWhiteSpace($rootPath)) { return $false }
        $root = Get-SUNormalizedPath -Path $rootPath
        $defaultRoot = Get-SUNormalizedPath -Path (Get-SUDefaultRoot)
        if (-not $root.Equals($defaultRoot, [StringComparison]::OrdinalIgnoreCase)) { return $false }
        if (-not (Test-SUAdminProtectedRuntimeForHighestTask -RuntimeRoot $root)) { return $false }
    }
    catch { return $false }
    if ($null -ne $Metadata) {
        $runLevelProperty = $Metadata.PSObject.Properties['runLevel']
        if ($null -ne $runLevelProperty -and ([string]$runLevelProperty.Value).Equals('Highest', [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    try {
        $taskName = 'SilentUpdate-Monitor'
        if ($null -ne $Metadata) {
            $nameProperty = $Metadata.PSObject.Properties['taskName']
            if ($null -ne $nameProperty -and -not [string]::IsNullOrWhiteSpace([string]$nameProperty.Value)) {
                $taskName = [string]$nameProperty.Value
            }
        }
        if (-not [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($taskName)) {
            $status = Get-SUTaskStatus -TaskName $taskName
            if ($null -ne $status -and [bool]$status.Exists -and ([string]$status.RunLevel).Equals('Highest', [StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
    }
    catch { }
    # A protected machine-wide runtime may still need elevation if its metadata/task is stale.
    return $true
}

function Get-SUElevationCancelCachePath {
    $override = [Environment]::GetEnvironmentVariable('SILENTUPDATE_ELEVATION_CANCEL_FILE')
    if (-not [string]::IsNullOrWhiteSpace($override)) {
        return [IO.Path]::GetFullPath($override)
    }
    return (Join-Path ([IO.Path]::GetTempPath()) 'SilentUpdate-elevation-cancel.json')
}

function Get-SUElevationRequestHash {
    param([Parameter(Mandatory = $true)][string]$RequestKey)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($RequestKey)
        return (-join ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }))
    }
    finally { $sha.Dispose() }
}

function Get-SUElevationCancelEntries {
    param([string]$Path)
    $entries = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $entries }
    try {
        $nowTicks = [DateTime]::UtcNow.Ticks
        foreach ($line in [IO.File]::ReadAllLines($Path, (New-Object Text.UTF8Encoding($false)))) {
            $parts = ([string]$line).Split('|')
            if ($parts.Count -ne 2) { continue }
            $hash = [string]$parts[0]
            $expires = [long]0
            if ($hash.Length -ne 64) { continue }
            if (-not [long]::TryParse([string]$parts[1], [ref]$expires)) { continue }
            if ($expires -le $nowTicks) { continue }
            $entries[$hash] = $expires
        }
    }
    catch { }
    return $entries
}

function Save-SUElevationCancelEntries {
    param([string]$Path, [hashtable]$Entries)
    try {
        $directory = Split-Path -Parent $Path
        if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path -LiteralPath $directory)) {
            [void](New-Item -ItemType Directory -Path $directory -Force)
        }
        $lines = New-Object 'System.Collections.Generic.List[string]'
        foreach ($key in ($Entries.Keys | Sort-Object)) {
            $lines.Add([string]$key + '|' + [string]$Entries[$key])
        }
        [IO.File]::WriteAllLines($Path, $lines.ToArray(), (New-Object Text.UTF8Encoding($false)))
    }
    catch { }
}

function Test-SUElevationCancelledCached {
    param([string]$RequestKey)
    try {
        $path = Get-SUElevationCancelCachePath
        $entries = Get-SUElevationCancelEntries -Path $path
        $hash = Get-SUElevationRequestHash -RequestKey $RequestKey
        if ($entries.ContainsKey($hash)) { return $true }
    }
    catch { }
    return $false
}

function Add-SUElevationCancelledCache {
    param([string]$RequestKey)
    try {
        $path = Get-SUElevationCancelCachePath
        $entries = Get-SUElevationCancelEntries -Path $path
        $ttl = Get-SUElevationTimeoutSeconds -Name 'SILENTUPDATE_ELEVATION_CANCEL_TTL_SECONDS' -Default 120
        $hash = Get-SUElevationRequestHash -RequestKey $RequestKey
        $entries[$hash] = [DateTime]::UtcNow.AddSeconds($ttl).Ticks
        Save-SUElevationCancelEntries -Path $path -Entries $entries
    }
    catch { }
}

function Remove-SUElevationCancelledCache {
    param([string]$RequestKey)
    try {
        $path = Get-SUElevationCancelCachePath
        if (-not (Test-Path -LiteralPath $path)) { return }
        $entries = Get-SUElevationCancelEntries -Path $path
        $hash = Get-SUElevationRequestHash -RequestKey $RequestKey
        if ($entries.ContainsKey($hash)) {
            $entries.Remove($hash)
            Save-SUElevationCancelEntries -Path $path -Entries $entries
        }
    }
    catch { }
}

function Read-SUElevationProgressOutput {
    param(
        [AllowEmptyString()][string]$Path,
        [Parameter(Mandatory = $true)][object]$State,
        [switch]$Flush
    )
    if ([string]::IsNullOrEmpty($Path)) { return }
    try {
        $offset = [long]$State.Offset
        $chunk = Read-SUWingetProgressChunk -Path $Path -Offset $offset
        if ([long]$chunk.Offset -ne $offset) { $State.Offset = [long]$chunk.Offset }
        $text = [string]$State.Buffer
        if (-not [string]::IsNullOrEmpty([string]$chunk.Text)) { $text += [string]$chunk.Text }
        if ([string]::IsNullOrEmpty($text)) { return }
        $parts = [regex]::Split($text, "\r\n|\r|\n")
        $limit = $parts.Count - 1
        if ($Flush) { $limit = $parts.Count }
        for ($i = 0; $i -lt $limit; $i++) {
            $line = ([string]$parts[$i]).TrimEnd("`r")
            if ($line.StartsWith('SU-PROGRESS ', [StringComparison]::Ordinal)) {
                try {
                    [Console]::Error.WriteLine($line)
                    [Console]::Error.Flush()
                }
                catch { }
            }
        }
        if ($Flush) { $State.Buffer = '' }
        else { $State.Buffer = [string]$parts[$parts.Count - 1] }
    }
    catch { }
}

function Get-SUElevationFileHashHex {
    param([Parameter(Mandatory = $true)][string]$Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        if (Test-Path -LiteralPath $Path) {
            $bytes = [IO.File]::ReadAllBytes($Path)
        }
        else {
            $bytes = New-Object byte[] 0
        }
        return (-join ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }))
    }
    finally { $sha.Dispose() }
}

function Invoke-SUSelfElevate {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory = $true)][string]$ScriptPath
    )

    $script:SULastElevationCancelled = $false
    $progressRequested = $false
    if (([string]$Command).Trim() -ieq 'update') {
        foreach ($argument in @($Arguments)) {
            $argumentText = [string]$argument
            if ($argumentText -ieq '--progress' -or $argumentText -ieq '-progress') {
                $progressRequested = $true
                break
            }
        }
    }

    $nonce = [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N')
    $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('SilentUpdate-elevate-' + [Guid]::NewGuid().ToString('N'))
    $outputPath = Join-Path $tempRoot 'output.txt'
    $exitPath = Join-Path $tempRoot 'exit.txt'
    $progressPath = Join-Path $tempRoot 'progress.log'
    $resultPath = Join-Path $tempRoot 'result.txt'
    $childTimeoutSeconds = Get-SUElevationTimeoutSeconds -Name 'SILENTUPDATE_CLI_ELEVATION_TIMEOUT_SECONDS' -Default 86400
    $uacTimeoutSeconds = Get-SUElevationTimeoutSeconds -Name 'SILENTUPDATE_UAC_TIMEOUT_SECONDS' -Default 120
    $deadlineTicks = [DateTime]::UtcNow.AddSeconds($childTimeoutSeconds).Ticks
    $launchDeadlineTicks = [DateTime]::UtcNow.AddSeconds($uacTimeoutSeconds + 5).Ticks

    $quoteLiteral = {
        param([string]$Value)
        return ("'" + $Value.Replace("'", "''") + "'")
    }
    $scriptLiteral = & $quoteLiteral $ScriptPath
    $commandLiteral = & $quoteLiteral $Command
    $argumentLiterals = @($Arguments | ForEach-Object { & $quoteLiteral ([string]$_) })
    $argumentListLiteral = if ($argumentLiterals.Count -gt 0) { '@(' + ($argumentLiterals -join ', ') + ')' } else { '@()' }
    $tempRootLiteral = & $quoteLiteral $tempRoot
    $outputLiteral = & $quoteLiteral $outputPath
    $exitLiteral = & $quoteLiteral $exitPath
    $progressLiteral = & $quoteLiteral $progressPath
    $resultLiteral = & $quoteLiteral $resultPath

    $progressEnvLine = ''
    if ($progressRequested) {
        $progressEnvLine = "    `$env:SILENTUPDATE_PROGRESS_FILE = $progressLiteral"
    }

    $wrapperTemplate = @'
$ErrorActionPreference = 'Continue'
$env:SILENTUPDATE_ELEVATED_CHILD = '1'
$code = 1
$nonce = __NONCE__
$resultDir = __RESULT_DIR__
$outputPath = __OUTPUT_PATH__
$exitPath = __EXIT_PATH__
$progressPath = __PROGRESS_PATH__
$deadlineTicks = [long]__DEADLINE_TICKS__
$launchDeadlineTicks = [long]__LAUNCH_DEADLINE_TICKS__
$originalOut = [Console]::Out
$consoleWriter = New-Object System.IO.StringWriter
[Console]::SetOut($consoleWriter)
try {
    if ([DateTime]::UtcNow.Ticks -gt $launchDeadlineTicks) { throw 'elevation launch deadline exceeded' }
    if ([DateTime]::UtcNow.Ticks -gt $deadlineTicks) { throw 'elevation deadline exceeded' }
    $isElevated = $false
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        $isElevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch { }
    if ([IO.Directory]::Exists($resultDir) -or [IO.File]::Exists($resultDir)) { throw 'result directory already exists' }
    if ($isElevated) {
        $sec = New-Object System.Security.AccessControl.DirectorySecurity
        $sec.SetAccessRuleProtection($true, $false)
        $adminSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
        $systemSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
        $userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
        $none = [System.Security.AccessControl.PropagationFlags]::None
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $none, [System.Security.AccessControl.AccessControlType]::Allow)))
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($systemSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $none, [System.Security.AccessControl.AccessControlType]::Allow)))
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($userSid, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inherit, $none, [System.Security.AccessControl.AccessControlType]::Allow)))
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($userSid, [System.Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles, [System.Security.AccessControl.InheritanceFlags]::None, $none, [System.Security.AccessControl.AccessControlType]::Allow)))
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($userSid, [System.Security.AccessControl.FileSystemRights]::Delete, [System.Security.AccessControl.InheritanceFlags]::None, $none, [System.Security.AccessControl.AccessControlType]::Allow)))
        try { $sec.SetOwner($adminSid) } catch { }
        [void][IO.Directory]::CreateDirectory($resultDir, $sec)
        $verifyInfo = New-Object IO.DirectoryInfo($resultDir)
        $verify = $verifyInfo.GetAccessControl(([System.Security.AccessControl.AccessControlSections]::Access -bor [System.Security.AccessControl.AccessControlSections]::Owner))
        if (-not $verify.AreAccessRulesProtected) { throw 'result directory ACL is not protected' }
        $ownerSid = $verify.GetOwner([System.Security.Principal.SecurityIdentifier])
        if (-not $ownerSid.Equals($adminSid) -and -not $ownerSid.Equals($systemSid)) { throw 'result directory owner is not trusted' }
        $writeMask = [System.Security.AccessControl.FileSystemRights]::WriteData -bor [System.Security.AccessControl.FileSystemRights]::AppendData -bor [System.Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor [System.Security.AccessControl.FileSystemRights]::WriteAttributes -bor [System.Security.AccessControl.FileSystemRights]::Delete -bor [System.Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor [System.Security.AccessControl.FileSystemRights]::ChangePermissions -bor [System.Security.AccessControl.FileSystemRights]::TakeOwnership
        $contentMask = [System.Security.AccessControl.FileSystemRights]::WriteData -bor [System.Security.AccessControl.FileSystemRights]::AppendData -bor [System.Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor [System.Security.AccessControl.FileSystemRights]::WriteAttributes -bor [System.Security.AccessControl.FileSystemRights]::ChangePermissions -bor [System.Security.AccessControl.FileSystemRights]::TakeOwnership
        foreach ($rule in $verify.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
            $ruleSid = [System.Security.Principal.SecurityIdentifier]$rule.IdentityReference
            if (-not $ruleSid.Equals($adminSid) -and -not $ruleSid.Equals($systemSid) -and -not $ruleSid.Equals($userSid)) { throw 'result directory ACL contains an untrusted principal' }
            if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
            if (($rule.FileSystemRights -band $writeMask) -eq 0) { continue }
            if ($ruleSid.Equals($adminSid) -or $ruleSid.Equals($systemSid)) { continue }
            if ($ruleSid.Equals($userSid) -and (($rule.FileSystemRights -band $contentMask) -eq 0)) { continue }
            throw 'result directory grants write access to an untrusted principal'
        }
    }
    else {
        [void][IO.Directory]::CreateDirectory($resultDir)
    }
__PROGRESS_ENV__
    [IO.File]::WriteAllText($progressPath, '', (New-Object Text.UTF8Encoding($false)))
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $cliArguments = __ARGLIST__
    & __SCRIPT_LITERAL__ __COMMAND_LITERAL__ @cliArguments *>&1 | ForEach-Object { $lines.Add($_.ToString()) }
    $code = $LASTEXITCODE
    if ($null -eq $code) { $code = 0 }
    $consoleWriter.Flush()
    $consoleText = $consoleWriter.ToString()
    if (-not [string]::IsNullOrEmpty($consoleText)) { $lines.Add($consoleText.TrimEnd("`r", "`n")) }
    [IO.File]::WriteAllLines($outputPath, $lines.ToArray(), (New-Object Text.UTF8Encoding($false)))
}
catch {
    $code = 1
    try {
        [IO.File]::WriteAllText($outputPath, ($_ | Out-String), (New-Object Text.UTF8Encoding($false)))
    }
    catch { }
}
finally {
    try { [Console]::SetOut($originalOut) } catch { }
}
try {
    if ($null -eq $code) { $code = 1 }
    [IO.File]::WriteAllText($exitPath, ($nonce + ':' + [string][int]$code), (New-Object Text.UTF8Encoding($false)))
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $outHash = ''
        if ([IO.File]::Exists($outputPath)) {
            $outHash = (-join ($sha.ComputeHash([IO.File]::ReadAllBytes($outputPath)) | ForEach-Object { $_.ToString('x2') }))
        }
        $progHash = ''
        if ([IO.File]::Exists($progressPath)) {
            $progHash = (-join ($sha.ComputeHash([IO.File]::ReadAllBytes($progressPath)) | ForEach-Object { $_.ToString('x2') }))
        }
        $resultText = $nonce + "`n" + [string][int]$code + "`n" + $outHash + "`n" + $progHash
        [IO.File]::WriteAllText((Join-Path $resultDir 'result.txt'), $resultText, (New-Object Text.UTF8Encoding($false)))
    }
    finally { $sha.Dispose() }
}
catch { }
'@

    $wrapperText = $wrapperTemplate
    $wrapperText = $wrapperText.Replace('__RESULT_DIR__', $tempRootLiteral)
    $wrapperText = $wrapperText.Replace('__OUTPUT_PATH__', $outputLiteral)
    $wrapperText = $wrapperText.Replace('__EXIT_PATH__', $exitLiteral)
    $wrapperText = $wrapperText.Replace('__PROGRESS_PATH__', $progressLiteral)
    $wrapperText = $wrapperText.Replace('__DEADLINE_TICKS__', [string]$deadlineTicks)
    $wrapperText = $wrapperText.Replace('__LAUNCH_DEADLINE_TICKS__', [string]$launchDeadlineTicks)
    $wrapperText = $wrapperText.Replace('__PROGRESS_ENV__', $progressEnvLine)
    $wrapperText = $wrapperText.Replace('__ARGLIST__', $argumentListLiteral)
    $wrapperText = $wrapperText.Replace('__SCRIPT_LITERAL__', $scriptLiteral)
    $wrapperText = $wrapperText.Replace('__COMMAND_LITERAL__', $commandLiteral)
    $nonceLiteral = & $quoteLiteral $nonce
    $wrapperText = $wrapperText.Replace('__NONCE__', $nonceLiteral)
    $encodedWrapper = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wrapperText))
    if ($encodedWrapper.Length -gt 30000) {
        Write-Host (Get-SUText 'elevation.too_long')
        return 1
    }

    try {
    $powerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $powerShell)) {
        $powerShell = (Get-Command 'powershell.exe' -ErrorAction Stop).Source
    }
    $processArgument = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand ' + $encodedWrapper

    $process = $null
    $previousMarker = $env:SILENTUPDATE_ELEVATED_CHILD
    $env:SILENTUPDATE_ELEVATED_CHILD = '1'
    try {
        if ($progressRequested) {
            $process = Invoke-SUStartProcess -FilePath $powerShell -ArgumentList $processArgument -Verb 'RunAs' -PassThru
        }
        else {
            $process = Invoke-SUStartProcess -FilePath $powerShell -ArgumentList $processArgument -Verb 'RunAs' -Wait -PassThru
        }
    }
    catch {
        $cancelled = $false
        $timedOut = $false
        $currentException = $_.Exception
        while ($null -ne $currentException) {
            if ($currentException -is [System.ComponentModel.Win32Exception] -and $currentException.NativeErrorCode -eq 1223) { $cancelled = $true; break }
            if ($currentException -is [System.TimeoutException]) { $timedOut = $true; break }
            if (([string]$currentException.Message) -match '(?i)canceled|cancelled|1223') { $cancelled = $true; break }
            $currentException = $currentException.InnerException
        }
        if ($cancelled) {
            $script:SULastElevationCancelled = $true
            Write-Host (Get-SUText 'elevation.cancelled')
            return 2
        }
        if ($timedOut) {
            Write-Host (Get-SUText 'elevation.timeout' @($uacTimeoutSeconds))
            return 1
        }
        Write-Host (Get-SUText 'elevation.failed' @([string]$_.Exception.Message))
        return 1
    }
    finally {
        if ($null -eq $previousMarker) { Remove-Item Env:\SILENTUPDATE_ELEVATED_CHILD -ErrorAction SilentlyContinue }
        else { $env:SILENTUPDATE_ELEVATED_CHILD = $previousMarker }
    }

    $timedOutChild = $false
    try {
        if ($progressRequested) {
            $progressState = @{ Offset = [long]0; Buffer = '' }
            if ($null -ne $process) {
                while ($true) {
                    Read-SUElevationProgressOutput -Path $progressPath -State $progressState
                    try { [void]$process.Refresh() } catch { }
                    $exited = $true
                    try { $exited = [bool]$process.HasExited } catch { $exited = $true }
                    if ($exited) { break }
                    if ([DateTime]::UtcNow.Ticks -gt $deadlineTicks) {
                        $timedOutChild = $true
                        Stop-SUProcessTree -Process $process
                        break
                    }
                    Start-Sleep -Milliseconds 100
                }
                try { [void]$process.WaitForExit(5000) } catch { }
            }
            Read-SUElevationProgressOutput -Path $progressPath -State $progressState -Flush
        }
        elseif ($null -ne $process) {
            $remaining = [int][Math]::Max(0, ($deadlineTicks - [DateTime]::UtcNow.Ticks) / [TimeSpan]::TicksPerMillisecond)
            if ($remaining -le 0 -or -not $process.WaitForExit($remaining)) {
                $timedOutChild = $true
                Stop-SUProcessTree -Process $process
                try { [void]$process.WaitForExit(5000) } catch { }
            }
        }
    }
    finally {
        try {
            if ($null -ne $process) {
                $process.Refresh()
                if ($process.HasExited) { $process.Dispose() }
            }
        }
        catch { }
    }

    if ($timedOutChild) {
        Write-Host (Get-SUText 'elevation.timeout' @($childTimeoutSeconds))
        return 1
    }

    $exitCode = $null
    $verified = $false
    if (Test-Path -LiteralPath $resultPath) {
        try {
            $resultLines = [IO.File]::ReadAllLines($resultPath, (New-Object Text.UTF8Encoding($false)))
            if ($resultLines.Count -ge 4 -and [string]$resultLines[0] -eq $nonce) {
                $parsed = 0
                if ([int]::TryParse([string]$resultLines[1], [ref]$parsed)) {
                    $outputHash = Get-SUElevationFileHashHex -Path $outputPath
                    $progressHash = Get-SUElevationFileHashHex -Path $progressPath
                    if ($outputHash -eq ([string]$resultLines[2]).ToLowerInvariant() -and
                        $progressHash -eq ([string]$resultLines[3]).ToLowerInvariant()) {
                        $exitCode = $parsed
                        $verified = $true
                    }
                }
            }
        }
        catch { }
    }
    if (-not $verified) {
        Write-Host (Get-SUText 'elevation.result_invalid')
        return 1
    }
    if (Test-Path -LiteralPath $exitPath) {
        try {
            $exitText = ([IO.File]::ReadAllText($exitPath, (New-Object Text.UTF8Encoding($false)))).Trim()
            if ($exitText -ne ($nonce + ':' + [string][int]$exitCode)) {
                Write-Host (Get-SUText 'elevation.result_invalid')
                return 1
            }
        }
        catch {
            Write-Host (Get-SUText 'elevation.result_invalid')
            return 1
        }
    }
    else {
        Write-Host (Get-SUText 'elevation.result_invalid')
        return 1
    }

    $outputText = ''
    if (Test-Path -LiteralPath $outputPath) {
        $outputText = [IO.File]::ReadAllText($outputPath, (New-Object Text.UTF8Encoding($false)))
    }
    if (-not [string]::IsNullOrEmpty($outputText)) {
        Write-Host ($outputText.TrimEnd("`r", "`n"))
    }
    if ($exitCode -ne 0 -and [string]::IsNullOrEmpty($outputText)) {
        Write-Host (Get-SUText 'elevation.failed' @(('exit code ' + $exitCode)))
    }
    return [int]$exitCode
    }
    finally {
        if (Test-Path -LiteralPath $tempRoot) {
            try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

function Invoke-SUCommandElevation {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [string[]]$Arguments = @(),
        [string]$ScriptPath
    )
    if ($env:SILENTUPDATE_ELEVATED_CHILD -eq '1') { return $null }
    $normalizedCommand = ([string]$Command).ToLowerInvariant()
    if ($normalizedCommand -ne 'update' -and $normalizedCommand -ne 'uninstall') { return $null }

    $config = $null
    if ($normalizedCommand -ne 'uninstall') {
        try { $config = Read-SUConfig } catch { return $null }
    }
    if (Test-SUElevated) { return $null }

    if ($normalizedCommand -eq 'uninstall') {
        $metadata = $null
        try { $metadata = Get-SUInstalledMetadata } catch { }
        if (-not (Test-SUUninstallNeedsElevation -Config $config -Metadata $metadata)) { return $null }
    }
    elseif (-not (Test-SUAdminModeEnabled -Config $config)) {
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($ScriptPath)) { return $null }
    try {
        $runtimeRoot = Get-SUNormalizedPath -Path (Get-SURootPath)
        if (-not (Test-SUElevationRuntimeAllowed -RuntimeRoot $runtimeRoot -ScriptPath $ScriptPath)) {
            Write-Host (Get-SUText 'elevation.runtime_untrusted' @($runtimeRoot))
            return 1
        }
    }
    catch {
        Write-Host (Get-SUText 'elevation.runtime_untrusted' @($ScriptPath))
        return 1
    }
    $requestKey = Get-SUElevationRequestKey -Command $Command -Arguments $Arguments -ScriptPath $ScriptPath
    if ($script:SUElevationCancelledRequests.ContainsKey($requestKey) -or (Test-SUElevationCancelledCached -RequestKey $requestKey)) {
        Write-Host (Get-SUText 'elevation.cancelled')
        return 2
    }
    $script:SULastElevationCancelled = $false
    $result = Invoke-SUSelfElevate -Command $Command -Arguments $Arguments -ScriptPath $ScriptPath
    if ($script:SULastElevationCancelled) {
        $script:SUElevationCancelledRequests[$requestKey] = $true
        Add-SUElevationCancelledCache -RequestKey $requestKey
    }
    elseif ([int]$result -eq 0) {
        Remove-SUElevationCancelledCache -RequestKey $requestKey
    }
    return $result
}
