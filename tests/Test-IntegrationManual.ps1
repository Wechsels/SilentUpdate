[CmdletBinding()]
param(
    [switch]$KeepTemporary
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force
$script:Module = Get-Module SilentUpdate

# Safety net: integration tests must never touch real scheduled tasks.
& $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'Register-ScheduledTask' {
    throw 'Unexpected real Register-ScheduledTask call during isolated integration tests.'
}
& $script:Module { param($n, $b) Set-Item -Path ("function:script:" + $n) -Value $b } 'Unregister-ScheduledTask' {
    throw 'Unexpected real Unregister-ScheduledTask call during isolated integration tests.'
}

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:Passed = 0
$script:Failed = 0
$script:Failures = New-Object 'System.Collections.Generic.List[string]'
$script:PowershellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $script:PowershellPath -PathType Leaf)) {
    $script:PowershellPath = (Get-Command powershell.exe -ErrorAction Stop).Source
}
$script:CscPath = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $script:CscPath -PathType Leaf)) {
    $script:CscPath = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
}

$tempBase = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdateManualTests-{0}-{1}" -f $PID, [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempBase -Force)

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Invoke-IsolatedTest {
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
        $line = "[FAIL] $Name :: $($_.Exception.Message)"
        $script:Failures.Add($line)
        Write-Host $line
    }
}

function Write-Utf8File {
    param([Parameter(Mandatory = $true)][string]$Path, [AllowEmptyString()][string]$Text)
    $directory = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path -LiteralPath $directory)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }
    [IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

function ConvertTo-ArgString {
    param([string[]]$Arguments = @())
    $quoted = New-Object 'System.Collections.Generic.List[string]'
    foreach ($argument in @($Arguments)) {
        $value = [string]$argument
        if ($value.Length -eq 0) {
            $quoted.Add('""')
            continue
        }
        if ($value -notmatch '[\s"]') {
            $quoted.Add($value)
            continue
        }
        $escaped = $value -replace '(\\*)"', '$1$1\"'
        $escaped = $escaped -replace '(\\+)$', '$1$1'
        $quoted.Add('"' + $escaped + '"')
    }
    return ($quoted.ToArray() -join ' ')
}

function Quote-Argument {
    param([string]$Value)
    if ($Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $escaped = $Value -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return ('"' + $escaped + '"')
}

$script:StubSource = @'
using System;
using System.IO;
using System.Text;
using System.Collections.Generic;

internal static class Program
{
    private static string RootDir;
    private static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);

    private static string SafeName(string value)
    {
        if (value == null) return "_";
        StringBuilder builder = new StringBuilder();
        foreach (char ch in value)
        {
            if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '.' || ch == '-' || ch == '_')
            {
                builder.Append(ch);
            }
            else
            {
                builder.Append('_');
            }
        }
        string result = builder.ToString().Replace("..", "__");
        if (result.Length == 0) return "_";
        return result;
    }

    private static string FindValue(string[] args, string name)
    {
        for (int i = 1; i < args.Length - 1; i++)
        {
            if (args[i].Equals(name, StringComparison.OrdinalIgnoreCase)) return args[i + 1];
        }
        return null;
    }

    private static int Emit(string outName, string errName, string exitName)
    {
        int code = 0;
        if (outName != null)
        {
            string outPath = Path.Combine(RootDir, outName);
            if (File.Exists(outPath)) Console.Out.Write(File.ReadAllText(outPath, Utf8));
        }
        if (errName != null)
        {
            string errPath = Path.Combine(RootDir, errName);
            if (File.Exists(errPath)) Console.Error.Write(File.ReadAllText(errPath, Utf8));
        }
        if (exitName != null)
        {
            string exitPath = Path.Combine(RootDir, exitName);
            if (File.Exists(exitPath))
            {
                string raw = File.ReadAllText(exitPath, Utf8).Trim();
                int parsed;
                if (int.TryParse(raw, out parsed)) code = parsed;
            }
        }
        return code;
    }

    private static int Main(string[] args)
    {
        RootDir = Environment.GetEnvironmentVariable("SILENTUPDATE_WINGET_STUB_DIR");
        if (String.IsNullOrEmpty(RootDir))
        {
            Console.Error.WriteLine("SILENTUPDATE_WINGET_STUB_DIR is not set.");
            return 99;
        }
        Directory.CreateDirectory(RootDir);
        string callLine = String.Join("|", args);
        try
        {
            using (FileStream stream = new FileStream(Path.Combine(RootDir, "calls.log"), FileMode.Append, FileAccess.Write, FileShare.ReadWrite))
            using (StreamWriter writer = new StreamWriter(stream, Utf8))
            {
                writer.WriteLine(callLine);
            }
        }
        catch { }

        if (args.Length == 0) return 0;
        string command = args[0].ToLowerInvariant();
        if (command == "upgrade")
        {
            string id = FindValue(args, "--id");
            if (id == null)
            {
                return Emit("discover.out", "discover.err", "discover.exit");
            }
            string safe = SafeName(id);
            int code = Emit("install." + safe + ".out", "install." + safe + ".err", "install." + safe + ".exit");
            if (code == 0)
            {
                string afterPath = Path.Combine(RootDir, "install." + safe + ".after");
                if (File.Exists(afterPath))
                {
                    string version = File.ReadAllText(afterPath, Utf8).Trim();
                    if (version.Length > 0)
                    {
                        File.WriteAllText(Path.Combine(RootDir, "installed." + safe + ".txt"), version, Utf8);
                    }
                }
            }
            return code;
        }
        if (command == "show")
        {
            string id = FindValue(args, "--id");
            if (id == null) return 1;
            string safe = SafeName(id);
            return Emit("show." + safe + ".out", "show." + safe + ".err", "show." + safe + ".exit");
        }
        if (command == "list")
        {
            string id = FindValue(args, "--id");
            if (id == null)
            {
                return Emit("list.out", "list.err", "list.exit");
            }
            string safe = SafeName(id);
            string installedPath = Path.Combine(RootDir, "installed." + safe + ".txt");
            if (File.Exists(installedPath))
            {
                string version = File.ReadAllText(installedPath, Utf8).Trim();
                if (version.Length > 0)
                {
                    Console.Out.WriteLine("Name                 Id                   Version");
                    Console.Out.WriteLine("----------------------------------------------------------");
                    Console.Out.WriteLine("Stub App             " + id + "  " + version);
                    return 0;
                }
            }
            string listOut = Path.Combine(RootDir, "list." + safe + ".out");
            if (File.Exists(listOut))
            {
                return Emit("list." + safe + ".out", "list." + safe + ".err", "list." + safe + ".exit");
            }
            return 1;
        }
        return 0;
    }
}
'@

function Initialize-StubExecutable {
    Assert-True (Test-Path -LiteralPath $script:CscPath -PathType Leaf) 'Framework csc.exe was not found.'
    $stubRoot = Join-Path $tempBase 'stub-compile'
    [void](New-Item -ItemType Directory -Path $stubRoot -Force)
    $sourcePath = Join-Path $stubRoot 'WingetStub.cs'
    $exePath = Join-Path $stubRoot 'winget.exe'
    Write-Utf8File -Path $sourcePath -Text $script:StubSource
    $output = @(& $script:CscPath /nologo /target:exe ("/out:" + $exePath) $sourcePath 2>&1 | ForEach-Object { [string]$_ })
    Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $exePath -PathType Leaf)) ("winget stub compilation failed: " + ($output -join ' | '))
    return $exePath
}

$script:StubExePath = $null

function New-StubDirectory {
    param([Parameter(Mandatory = $true)][string]$WorkspaceRoot)
    $stubDir = Join-Path $WorkspaceRoot 'winget-stub'
    [void](New-Item -ItemType Directory -Path $stubDir -Force)
    Copy-Item -LiteralPath $script:StubExePath -Destination (Join-Path $stubDir 'winget.exe') -Force
    return $stubDir
}

function Write-StubFile {
    param([Parameter(Mandatory = $true)]$Workspace, [Parameter(Mandatory = $true)][string]$Name, [AllowEmptyString()][string]$Text = '')
    Write-Utf8File -Path (Join-Path $Workspace.StubDir $Name) -Text $Text
}

function Get-StubDiscoverText {
    param([Parameter(Mandatory = $true)][object[]]$Packages)
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add('Name                 Id                   Version      Available    Source')
    $lines.Add('-------------------------------------------------------------------------------')
    foreach ($package in $Packages) {
        $name = [string]$package.Name
        $id = [string]$package.Id
        $version = [string]$package.Version
        $available = [string]$package.Available
        $source = [string]$package.Source
        if ([string]::IsNullOrWhiteSpace($source)) { $source = 'winget' }
        $lines.Add(('{0,-20} {1,-20} {2,-12} {3,-12} {4}' -f $name, $id, $version, $available, $source))
    }
    return (($lines.ToArray() -join "`r`n") + "`r`n")
}

function Set-StubDiscover {
    param([Parameter(Mandatory = $true)]$Workspace, [Parameter(Mandatory = $true)][object[]]$Packages)
    Write-StubFile -Workspace $Workspace -Name 'discover.out' -Text (Get-StubDiscoverText -Packages $Packages)
}

function Set-StubShow {
    param(
        [Parameter(Mandatory = $true)]$Workspace,
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Version,
        [string]$InstallerType = 'msi',
        [string]$Publisher = 'Stub Publisher'
    )
    $text = @(
        "Found $Name [$Id]",
        "Version: $Version",
        "Publisher: $Publisher",
        "Installer Type: $InstallerType",
        'Installer SHA256: 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
    ) -join "`r`n"
    Write-StubFile -Workspace $Workspace -Name ("show." + $Id + ".out") -Text ($text + "`r`n")
}

function Set-StubInstall {
    param(
        [Parameter(Mandatory = $true)]$Workspace,
        [Parameter(Mandatory = $true)][string]$Id,
        [int]$ExitCode = 0,
        [string]$AfterVersion = '',
        [string]$OutText = 'Successfully installed',
        [string]$ErrText = ''
    )
    Write-StubFile -Workspace $Workspace -Name ("install." + $Id + ".exit") -Text ([string]$ExitCode)
    Write-StubFile -Workspace $Workspace -Name ("install." + $Id + ".out") -Text $OutText
    if (-not [string]::IsNullOrWhiteSpace($ErrText)) {
        Write-StubFile -Workspace $Workspace -Name ("install." + $Id + ".err") -Text $ErrText
    }
    if (-not [string]::IsNullOrWhiteSpace($AfterVersion)) {
        Write-StubFile -Workspace $Workspace -Name ("install." + $Id + ".after") -Text $AfterVersion
    }
}

function Set-StubStandardScenario {
    param([Parameter(Mandatory = $true)]$Workspace)
    $packages = @(
        [pscustomobject]@{ Name = 'Stub App A'; Id = 'Vendor.Alpha'; Version = '1.0.0'; Available = '2.0.0'; Source = 'winget' },
        [pscustomobject]@{ Name = 'Stub App B'; Id = 'Vendor.Beta'; Version = '1.0.0'; Available = '2.0.5'; Source = 'winget' },
        [pscustomobject]@{ Name = 'Stub App C'; Id = 'Vendor.Gamma'; Version = '1.0.0'; Available = '3.0.0'; Source = 'winget' }
    )
    Set-StubDiscover -Workspace $Workspace -Packages $packages
    Set-StubShow -Workspace $Workspace -Id 'Vendor.Alpha' -Name 'Stub App A' -Version '2.0.0'
    Set-StubShow -Workspace $Workspace -Id 'Vendor.Beta' -Name 'Stub App B' -Version '2.0.5'
    Set-StubShow -Workspace $Workspace -Id 'Vendor.Gamma' -Name 'Stub App C' -Version '3.0.0'
    Set-StubInstall -Workspace $Workspace -Id 'Vendor.Alpha' -ExitCode 0 -AfterVersion '2.0.0'
    Set-StubInstall -Workspace $Workspace -Id 'Vendor.Beta' -ExitCode 0 -AfterVersion '2.0.5'
    Set-StubInstall -Workspace $Workspace -Id 'Vendor.Gamma' -ExitCode 0 -AfterVersion '3.0.0'
}

function New-QueueItem {
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$FromVersion = '1.0.0',
        [string]$ToVersion = '2.0.0',
        [string]$Status = 'pending',
        [int]$AttemptsToday = 0,
        [string]$Marker = ''
    )
    return [pscustomobject]@{
        Id                  = $Id
        Name                = $Name
        Source              = 'winget'
        FromVersion         = $FromVersion
        ToVersion           = $ToVersion
        Scope               = 'User'
        InstallerTypes      = @('msi')
        Status              = $Status
        AttemptsToday       = $AttemptsToday
        AttemptDate         = $null
        TotalAttempts       = 0
        NextEligibleAtUtc   = [DateTime]::UtcNow.AddMinutes(-1).ToString('o')
        LastAttemptAtUtc    = $null
        LastExitCode        = $null
        LastExitCodeHex     = $null
        LastErrorCode       = $null
        LastErrorText       = $null
        LastDurationSeconds = $null
        Marker              = $Marker
    }
}

function Read-JsonFileStrict {
    param([Parameter(Mandatory = $true)][string]$Path)
    return ([IO.File]::ReadAllText($Path, $script:Utf8NoBom) | ConvertFrom-Json)
}

function Set-StateQueue {
    param([Parameter(Mandatory = $true)]$Workspace, [AllowNull()][object[]]$Items = @())
    $state = Read-JsonFileStrict -Path $Workspace.StatePath
    $state.queue = @($Items | Where-Object { $null -ne $_ })
    Write-Utf8File -Path $Workspace.StatePath -Text ($state | ConvertTo-Json -Depth 20)
}

function Edit-RuntimeConfig {
    param([Parameter(Mandatory = $true)]$Workspace, [Parameter(Mandatory = $true)][scriptblock]$Mutate)
    $config = Read-JsonFileStrict -Path $Workspace.ConfigPath
    & $Mutate $config
    Write-Utf8File -Path $Workspace.ConfigPath -Text ($config | ConvertTo-Json -Depth 20)
}

function Disable-SafetyProbes {
    param([Parameter(Mandatory = $true)]$Workspace)
    Edit-RuntimeConfig -Workspace $Workspace -Mutate {
        param($c)
        $c.safety.requireAcPower = $false
        $c.safety.requireIdle = $false
        $c.safety.cpu.enabled = $false
        $c.safety.memory.enabled = $false
        $c.safety.disk.enabled = $false
        $c.safety.network.enabled = $false
        $c.safety.compute.enabled = $false
        $c.safety.transfer.enabled = $false
        $c.safety.conflicts.enabled = $false
    }
}

function Enable-RelaxedScopes {
    param([Parameter(Mandatory = $true)]$Workspace)
    Edit-RuntimeConfig -Workspace $Workspace -Mutate {
        param($c)
        $c.winget.onlyUserScope = $false
        $c.winget.skipUnknownScope = $false
    }
}

function New-IntegrationWorkspace {
    param([Parameter(Mandatory = $true)][string]$Name)
    $root = Join-Path $tempBase ("work-" + $Name)
    $bin = Join-Path $tempBase ("bin-" + $Name)
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
    if (Test-Path -LiteralPath $bin) { Remove-Item -LiteralPath $bin -Recurse -Force }
    Initialize-SUEnvironment -RootPath $projectRoot
    $install = Install-SUDeployment -SourceRoot $projectRoot -RuntimeRoot $root -CommandDirectory $bin -TaskName '' -NoTask
    $stubDir = New-StubDirectory -WorkspaceRoot $root
    $workspace = [pscustomobject]@{
        Root       = $root
        Bin        = $bin
        ScriptPath = (Join-Path $root 'scripts\silentupdate.ps1')
        ModulePath = (Join-Path $root 'modules\SilentUpdate\SilentUpdate.psd1')
        ConfigPath = (Join-Path $root 'config.json')
        StatePath  = (Join-Path $root 'state.json')
        ControlPath = (Join-Path $root 'control.json')
        StubDir    = $stubDir
        CommandPath = $install.CommandPath
    }
    $trustedStub = [IO.Path]::GetFullPath((Join-Path $stubDir 'winget.exe'))
    Assert-True (Test-Path -LiteralPath $trustedStub -PathType Leaf) 'Isolated winget stub executable is missing.'
    Edit-RuntimeConfig -Workspace $workspace -Mutate {
        param($c)
        $c.winget.allowUntrustedPath = $true
        $c.winget.trustedPaths = @($trustedStub)
    }
    & $script:Module {
        param($cfg)
        Test-SUConfig -Config $cfg
    } (Read-JsonFileStrict -Path $workspace.ConfigPath)
    return $workspace
}

function New-SafeChildEnvironment {
    param([Parameter(Mandatory = $true)]$Workspace, [string]$ScriptPath, [string]$ForcedNonElevatedWrapper = '')
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $script:PowershellPath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.WorkingDirectory = $Workspace.Root
    $startInfo.StandardOutputEncoding = $script:Utf8NoBom
    $startInfo.StandardErrorEncoding = $script:Utf8NoBom
    $startInfo.EnvironmentVariables['SILENTUPDATE_UTF8'] = '1'
    $startInfo.EnvironmentVariables['SILENTUPDATE_WINGET_STUB_DIR'] = $Workspace.StubDir
    $existingPath = [string]$env:PATH
    $startInfo.EnvironmentVariables['PATH'] = $Workspace.StubDir + ';' + $existingPath
    $moduleBase = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules'
    $programFilesModules = Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules'
    $startInfo.EnvironmentVariables['PSModulePath'] = $moduleBase + ';' + $programFilesModules
    $startInfo.EnvironmentVariables['SILENTUPDATE_ELEVATED_CHILD'] = ''
    if (-not [string]::IsNullOrWhiteSpace($ForcedNonElevatedWrapper)) {
        $startInfo.EnvironmentVariables['SILENTUPDATE_ELEVATED_CHILD'] = '1'
    }
    return $startInfo
}

function Invoke-IntegrationProcess {
    param(
        [Parameter(Mandatory = $true)]$Workspace,
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [string[]]$Arguments = @(),
        [string]$ForcedNonElevatedWrapper = ''
    )
    $startInfo = New-SafeChildEnvironment -Workspace $Workspace -ScriptPath $ScriptPath -ForcedNonElevatedWrapper $ForcedNonElevatedWrapper
    $argParts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($prefix in @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File')) {
        $argParts.Add($prefix)
    }
    $argParts.Add((Quote-Argument $ScriptPath))
    if (-not [string]::IsNullOrWhiteSpace($ForcedNonElevatedWrapper)) {
        foreach ($wrapperArg in @('-ModulePath', (Quote-Argument $Workspace.ModulePath), '-RootPath', (Quote-Argument $Workspace.Root), '-ArgumentsPath', (Quote-Argument $ForcedNonElevatedWrapper))) {
            $argParts.Add($wrapperArg)
        }
    }
    foreach ($argument in @($Arguments)) {
        $argParts.Add((Quote-Argument ([string]$argument)))
    }
    $startInfo.Arguments = ($argParts.ToArray() -join ' ')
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

function Invoke-Cli {
    param([Parameter(Mandatory = $true)]$Workspace, [string[]]$Arguments = @())
    return (Invoke-IntegrationProcess -Workspace $Workspace -ScriptPath $Workspace.ScriptPath -Arguments $Arguments)
}

function Invoke-ForcedNonElevatedCli {
    param([Parameter(Mandatory = $true)]$Workspace, [string[]]$Arguments = @())
    $wrapperPath = Join-Path $tempBase 'forced-non-elevated-wrapper.ps1'
    if (-not (Test-Path -LiteralPath $wrapperPath)) {
        $content = @'
param(
    [Parameter(Mandatory = $true)][string]$ModulePath,
    [Parameter(Mandatory = $true)][string]$RootPath,
    [Parameter(Mandatory = $true)][string]$ArgumentsPath
)
$ErrorActionPreference = 'Stop'
Import-Module -Name $ModulePath -Force
Initialize-SUEnvironment -RootPath $RootPath
& (Get-Module SilentUpdate) {
    param($n, $b)
    Set-Item -Path ("function:" + $n) -Value $b
} 'Test-SUElevated' { return $false }
$cliArguments = @()
$rawArguments = [IO.File]::ReadAllText($ArgumentsPath, (New-Object System.Text.UTF8Encoding($false)))
if (-not [string]::IsNullOrWhiteSpace($rawArguments)) {
    $parsed = $rawArguments | ConvertFrom-Json
    $cliArguments = @($parsed | ForEach-Object { [string]$_ })
}
$exitCode = Invoke-SUCommand -Name 'update' -Arguments $cliArguments
exit ([int]$exitCode)
'@
        Write-Utf8File -Path $wrapperPath -Text $content
    }
    $argsPath = Join-Path $tempBase ("forced-non-elevated-args-" + [Guid]::NewGuid().ToString('N') + ".json")
    Write-Utf8File -Path $argsPath -Text (@($Arguments) | ConvertTo-Json -Compress)
    try {
        return (Invoke-IntegrationProcess -Workspace $Workspace -ScriptPath $wrapperPath -Arguments @() -ForcedNonElevatedWrapper $argsPath)
    }
    finally {
        if (Test-Path -LiteralPath $argsPath) { Remove-Item -LiteralPath $argsPath -Force -ErrorAction SilentlyContinue }
    }
}

function ConvertFrom-BareJsonResult {
    param([Parameter(Mandatory = $true)]$Result, [string]$Label = 'update --json')
    $trimmed = ([string]$Result.StdOut).Trim()
    Assert-True ($trimmed.StartsWith('{') -or $trimmed.StartsWith('[')) "$Label did not return bare JSON. StdOut=[$trimmed] StdErr=[$($Result.StdErr)]"
    try { return ($trimmed | ConvertFrom-Json) }
    catch { throw "$Label returned invalid JSON: $($_.Exception.Message); output=[$trimmed]" }
}

function Get-StubCalls {
    param([Parameter(Mandatory = $true)]$Workspace)
    $path = Join-Path $Workspace.StubDir 'calls.log'
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    return @([IO.File]::ReadAllLines($path, $script:Utf8NoBom) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

function Clear-StubCalls {
    param([Parameter(Mandatory = $true)]$Workspace)
    $path = Join-Path $Workspace.StubDir 'calls.log'
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
}

function Get-StubUpgradeLines {
    param([Parameter(Mandatory = $true)]$Workspace)
    return @(Get-StubCalls -Workspace $Workspace | Where-Object { ([string]$_).StartsWith('upgrade|', [StringComparison]::OrdinalIgnoreCase) })
}

function Get-StubInstallCalls {
    param([Parameter(Mandatory = $true)]$Workspace)
    $result = New-Object 'System.Collections.Generic.List[object]'
    foreach ($line in @(Get-StubUpgradeLines -Workspace $Workspace)) {
        $tokens = @(([string]$line) -split '\|')
        $id = $null
        for ($i = 0; $i -lt ($tokens.Count - 1); $i++) {
            if ($tokens[$i].Equals('--id', [StringComparison]::OrdinalIgnoreCase)) {
                $id = $tokens[$i + 1]
                break
            }
        }
        if ($null -ne $id) {
            $result.Add([pscustomobject]@{ Id = $id; Tokens = $tokens; Line = [string]$line })
        }
    }
    return @($result.ToArray())
}

function Get-StubDiscoveryCalls {
    param([Parameter(Mandatory = $true)]$Workspace)
    return @(Get-StubUpgradeLines -Workspace $Workspace | Where-Object {
        $tokens = @(([string]$_) -split '\|')
        return (-not ($tokens -contains '--id'))
    })
}

function Get-FieldValue {
    param([object]$Object, [string]$Name, [object]$Default = $null)
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Get-QueueById {
    param([Parameter(Mandatory = $true)]$Workspace, [Parameter(Mandatory = $true)][string]$Id)
    $state = Read-JsonFileStrict -Path $Workspace.StatePath
    $items = @($state.queue | Where-Object { $null -ne $_ })
    return @($items | Where-Object { [string](Get-FieldValue -Object $_ -Name 'Id' -Default '') -ieq $Id })
}

function Get-QueueItems {
    param([Parameter(Mandatory = $true)]$Workspace)
    $state = Read-JsonFileStrict -Path $Workspace.StatePath
    return @($state.queue | Where-Object { $null -ne $_ })
}

try {
    $script:StubExePath = Initialize-StubExecutable

    Invoke-IsolatedTest 'selected update succeeds with JSON, correct winget arguments and preserved unselected queue' {
        $ws = New-IntegrationWorkspace -Name 'success'
        Set-StubStandardScenario -Workspace $ws
        Disable-SafetyProbes -Workspace $ws
        Enable-RelaxedScopes -Workspace $ws
        $beta = New-QueueItem -Id 'Vendor.Beta' -Name 'Stub App B' -FromVersion '1.0.0' -ToVersion '2.0.5' -Status 'failed' -AttemptsToday 2 -Marker 'keep-beta'
        $beta.LastErrorCode = 'prior_error'
        $beta.LastErrorText = 'kept for retry'
        $gamma = New-QueueItem -Id 'Vendor.Gamma' -Name 'Stub App C' -FromVersion '1.0.0' -ToVersion '3.0.0' -Marker 'keep-gamma'
        Set-StateQueue -Workspace $ws -Items @($beta, $gamma)

        $result = Invoke-Cli -Workspace $ws -Arguments @('update', '--id', 'Vendor.Alpha', '--json')
        Assert-True ($result.ExitCode -eq 0) "selected update should exit 0, got $($result.ExitCode); stdout=[$($result.StdOut)] stderr=[$($result.StdErr)]"
        $json = ConvertFrom-BareJsonResult -Result $result
        Assert-True ([string]$json.Action -eq 'update' -and [bool]$json.Success -eq $true) 'JSON response action/success mismatch.'
        Assert-True ([string]$json.Outcome -eq 'completed') "Expected outcome completed, got [$($json.Outcome)]."
        Assert-True ([int]$json.Processed -eq 1 -and [int]$json.Succeeded -eq 1 -and [int]$json.Failed -eq 0 -and [int]$json.Pending -eq 2) "Unexpected counts: processed=$($json.Processed) succeeded=$($json.Succeeded) failed=$($json.Failed) pending=$($json.Pending)."
        Assert-True (@($json.RequestedIds) -contains 'Vendor.Alpha' -and @($json.SelectedIds) -contains 'Vendor.Alpha') 'Requested/selected IDs missing Vendor.Alpha.'
        Assert-True (@($json.Skipped).Count -eq 0) 'Successful single selection should not report skipped entries.'
        $items = @($json.Results)
        Assert-True ($items.Count -eq 1 -and [string]$items[0].PackageId -eq 'Vendor.Alpha' -and [string]$items[0].Status -eq 'success' -and [string]$items[0].AfterVersion -eq '2.0.0') 'Result item mismatch for Vendor.Alpha.'

        $queue = @(Get-QueueItems -Workspace $ws)
        Assert-True ($queue.Count -eq 2) "Queue should contain 2 unselected items, got $($queue.Count)."
        $betaAfter = @(Get-QueueById -Workspace $ws -Id 'Vendor.Beta')
        $gammaAfter = @(Get-QueueById -Workspace $ws -Id 'Vendor.Gamma')
        Assert-True ($betaAfter.Count -eq 1 -and $gammaAfter.Count -eq 1) 'Unselected queue items were not preserved.'
        Assert-True ([string]$betaAfter[0].Status -eq 'failed' -and [int]$betaAfter[0].AttemptsToday -eq 2 -and [string]$betaAfter[0].Marker -eq 'keep-beta' -and [string]$betaAfter[0].LastErrorCode -eq 'prior_error') 'Unselected failed item fields changed.'
        Assert-True ([string]$gammaAfter[0].Status -eq 'pending' -and [int]$gammaAfter[0].AttemptsToday -eq 0 -and [string]$gammaAfter[0].Marker -eq 'keep-gamma') 'Unselected pending item fields changed.'
        Assert-True (@(Get-QueueById -Workspace $ws -Id 'Vendor.Alpha').Count -eq 0) 'Successfully updated item remained in queue.'

        $installs = @(Get-StubInstallCalls -Workspace $ws)
        Assert-True ($installs.Count -eq 1 -and [string]$installs[0].Id -eq 'Vendor.Alpha') 'Only Vendor.Alpha should be installed once.'
        Assert-True (@(Get-StubDiscoveryCalls -Workspace $ws).Count -eq 1) 'Selection should perform exactly one discovery scan.'
        $tokens = @($installs[0].Tokens)
        Assert-True ($tokens -contains '--exact' -and $tokens -contains '--silent' -and $tokens -contains '--disable-interactivity') 'Install command lost safety switches.'
        $versionIndex = [Array]::IndexOf($tokens, '--version')
        Assert-True ($versionIndex -ge 0 -and ($versionIndex + 1) -lt $tokens.Count -and $tokens[$versionIndex + 1] -eq '2.0.0') 'Install command did not pin the target version.'
        $listCalls = @(Get-StubCalls -Workspace $ws | Where-Object { ([string]$_).StartsWith('list|', [StringComparison]::OrdinalIgnoreCase) })
        Assert-True ($listCalls.Count -ge 1) 'Post-update version verification did not query installed version.'
    }

    Invoke-IsolatedTest 'partial failure returns partial_success and keeps failed plus unselected queue items' {
        $ws = New-IntegrationWorkspace -Name 'partial'
        Set-StubStandardScenario -Workspace $ws
        Disable-SafetyProbes -Workspace $ws
        Enable-RelaxedScopes -Workspace $ws
        Set-StubInstall -Workspace $ws -Id 'Vendor.Beta' -ExitCode 1 -ErrText 'Simulated Beta failure'
        $gamma = New-QueueItem -Id 'Vendor.Gamma' -Name 'Stub App C' -FromVersion '1.0.0' -ToVersion '3.0.0' -Marker 'keep-gamma'
        Set-StateQueue -Workspace $ws -Items @($gamma)

        $result = Invoke-Cli -Workspace $ws -Arguments @('update', '--id', 'Vendor.Alpha', '--id', 'Vendor.Beta', '--json')
        Assert-True ($result.ExitCode -eq 1) "Partial failure should exit 1, got $($result.ExitCode); stdout=[$($result.StdOut)] stderr=[$($result.StdErr)]"
        $json = ConvertFrom-BareJsonResult -Result $result
        Assert-True ([string]$json.Outcome -eq 'partial_success' -and [bool]$json.Success -eq $false) "Expected partial_success/false, got $($json.Outcome)/$($json.Success)."
        Assert-True ([int]$json.Processed -eq 2 -and [int]$json.Succeeded -eq 1 -and [int]$json.Failed -eq 1 -and [int]$json.Pending -eq 2) "Unexpected counts: processed=$($json.Processed) succeeded=$($json.Succeeded) failed=$($json.Failed) pending=$($json.Pending)."
        $items = @($json.Results)
        $alpha = @($items | Where-Object { [string]$_.PackageId -eq 'Vendor.Alpha' })
        $beta = @($items | Where-Object { [string]$_.PackageId -eq 'Vendor.Beta' })
        Assert-True ($alpha.Count -eq 1 -and [string]$alpha[0].Status -eq 'success') 'Vendor.Alpha should succeed in partial run.'
        Assert-True ($beta.Count -eq 1 -and [string]$beta[0].Status -eq 'failed' -and [string]$beta[0].ReasonCode -eq 'winget_failed') 'Vendor.Beta should fail with winget_failed.'
        Assert-True (([string]$beta[0].ErrorText) -match 'Simulated Beta failure') "Failed result should include error summary, got [$($beta[0].ErrorText)]."

        Assert-True (@(Get-QueueById -Workspace $ws -Id 'Vendor.Alpha').Count -eq 0) 'Successful item remained in queue after partial run.'
        $betaQueue = @(Get-QueueById -Workspace $ws -Id 'Vendor.Beta')
        $gammaQueue = @(Get-QueueById -Workspace $ws -Id 'Vendor.Gamma')
        Assert-True ($betaQueue.Count -eq 1) 'Failed item was not retained in queue.'
        Assert-True ([string]$betaQueue[0].Status -eq 'failed' -and [int]$betaQueue[0].AttemptsToday -eq 1 -and [string]$betaQueue[0].LastErrorCode -eq 'winget_failed') 'Failed queue item retry metadata is wrong.'
        Assert-True ($gammaQueue.Count -eq 1 -and [string]$gammaQueue[0].Marker -eq 'keep-gamma' -and [string]$gammaQueue[0].Status -eq 'pending') 'Unselected item was lost or modified during partial failure.'
        Assert-True (@(Get-QueueItems -Workspace $ws).Count -eq 2) 'Queue should contain failed Beta and unselected Gamma exactly once.'

        $installIds = @(Get-StubInstallCalls -Workspace $ws | ForEach-Object { [string]$_.Id })
        Assert-True (@($installIds | Where-Object { $_ -eq 'Vendor.Alpha' }).Count -eq 1) 'Vendor.Alpha install count mismatch.'
        Assert-True (@($installIds | Where-Object { $_ -eq 'Vendor.Beta' }).Count -eq 1) 'Vendor.Beta install count mismatch.'
        Assert-True (@($installIds | Where-Object { $_ -eq 'Vendor.Gamma' }).Count -eq 0) 'Unselected Vendor.Gamma must not be installed.'
    }

    Invoke-IsolatedTest 'unknown, duplicate-argument and malicious IDs are rejected without winget installs or state changes' {
        $ws = New-IntegrationWorkspace -Name 'invalid'
        Set-StubStandardScenario -Workspace $ws
        Disable-SafetyProbes -Workspace $ws
        Enable-RelaxedScopes -Workspace $ws
        $gamma = New-QueueItem -Id 'Vendor.Gamma' -Name 'Stub App C' -FromVersion '1.0.0' -ToVersion '3.0.0' -Marker 'keep-gamma'
        Set-StateQueue -Workspace $ws -Items @($gamma)
        $stateHashBefore = (Get-FileHash -LiteralPath $ws.StatePath -Algorithm SHA256).Hash

        $unknown = Invoke-Cli -Workspace $ws -Arguments @('update', '--id', 'Vendor.Missing', '--json')
        Assert-True ($unknown.ExitCode -eq 1) "Unknown ID should exit 1, got $($unknown.ExitCode); stdout=[$($unknown.StdOut)]"
        $unknownJson = ConvertFrom-BareJsonResult -Result $unknown -Label 'unknown id json'
        Assert-True ([string]$unknownJson.Outcome -eq 'failed' -and @($unknownJson.SelectedIds).Count -eq 0 -and @($unknownJson.Results).Count -eq 0) 'Unknown ID response should fail with no selected/result items.'
        $skipped = @($unknownJson.Skipped)
        Assert-True ($skipped.Count -eq 1 -and [string]$skipped[0].Id -eq 'Vendor.Missing' -and [string]$skipped[0].ReasonCode -eq 'unknown_id') 'Unknown ID should be reported as skipped with unknown_id.'
        Assert-True (@(Get-StubInstallCalls -Workspace $ws).Count -eq 0) 'Unknown ID must not invoke winget upgrade --id.'
        Assert-True ((Get-FileHash -LiteralPath $ws.StatePath -Algorithm SHA256).Hash -eq $stateHashBefore) 'Unknown ID changed state.json.'
        Assert-True (@((Get-QueueById -Workspace $ws -Id 'Vendor.Gamma')).Count -eq 1 -and [string](Get-QueueById -Workspace $ws -Id 'Vendor.Gamma')[0].Marker -eq 'keep-gamma') 'Unknown ID changed existing queue.'

        $callsBeforeMalicious = @(Get-StubCalls -Workspace $ws).Count
        $maliciousIds = @(
            'Vendor.Alpha;calc.exe',
            '../Vendor.Alpha',
            'Vendor.Alpha*',
            '-eVendor.Alpha',
            'Vendor.Alpha|whoami',
            'Vendor.Alpha&whoami',
            'Vendor.Alpha$(whoami)',
            'Vendor.Alpha Vendor.Beta',
            'Vendor.Alpha`nVendor.Beta',
            ''
        )
        foreach ($malicious in $maliciousIds) {
            $bad = Invoke-Cli -Workspace $ws -Arguments @('update', '--id', $malicious, '--json')
            Assert-True ($bad.ExitCode -eq 2) "Malicious ID [$malicious] should exit 2, got $($bad.ExitCode); stdout=[$($bad.StdOut)]"
            Assert-True (-not [string]::IsNullOrWhiteSpace([string]$bad.StdOut + [string]$bad.StdErr)) "Malicious ID [$malicious] produced no diagnostic output."
        }
        $missingValue = Invoke-Cli -Workspace $ws -Arguments @('update', '--id')
        Assert-True ($missingValue.ExitCode -eq 2) "Missing --id value should exit 2, got $($missingValue.ExitCode)."
        $unknownOption = Invoke-Cli -Workspace $ws -Arguments @('update', '--all', '--json')
        Assert-True ($unknownOption.ExitCode -eq 2) "Unknown update option should exit 2, got $($unknownOption.ExitCode)."
        $tooMany = @('update', '--json')
        for ($i = 0; $i -lt 201; $i++) { $tooMany += @('--id', ("Vendor.Id{0}" -f $i)) }
        $tooManyResult = Invoke-Cli -Workspace $ws -Arguments $tooMany
        Assert-True ($tooManyResult.ExitCode -eq 2) "More than 200 IDs should exit 2, got $($tooManyResult.ExitCode)."

        Assert-True (@(Get-StubCalls -Workspace $ws).Count -eq $callsBeforeMalicious) 'Rejected malicious/usage-invalid IDs must not invoke winget at all.'
        Assert-True ((Get-FileHash -LiteralPath $ws.StatePath -Algorithm SHA256).Hash -eq $stateHashBefore) 'Rejected requests changed state.json.'
    }

    Invoke-IsolatedTest 'selected update still enforces scope, policy and silent-installer protections' {
        $ws = New-IntegrationWorkspace -Name 'guards'
        Set-StubStandardScenario -Workspace $ws
        Disable-SafetyProbes -Workspace $ws
        $gamma = New-QueueItem -Id 'Vendor.Gamma' -Name 'Stub App C' -FromVersion '1.0.0' -ToVersion '3.0.0' -Marker 'keep-gamma'
        Set-StateQueue -Workspace $ws -Items @($gamma)

        $scopeResult = Invoke-Cli -Workspace $ws -Arguments @('update', '--id', 'Vendor.Alpha', '--json')
        Assert-True ($scopeResult.ExitCode -eq 1) "Unknown-scope selection should exit 1, got $($scopeResult.ExitCode); stdout=[$($scopeResult.StdOut)]"
        $scopeJson = ConvertFrom-BareJsonResult -Result $scopeResult -Label 'scope guard json'
        $scopeSkipped = @($scopeJson.Skipped)
        Assert-True ([string]$scopeJson.Outcome -eq 'failed' -and $scopeSkipped.Count -eq 1 -and [string]$scopeSkipped[0].Id -eq 'Vendor.Alpha' -and [string]$scopeSkipped[0].ReasonCode -eq 'scope_unknown') 'Default scope guard did not reject selected unknown-scope package.'
        Assert-True (@(Get-StubInstallCalls -Workspace $ws).Count -eq 0) 'Scope-rejected package must not invoke winget upgrade --id.'

        Enable-RelaxedScopes -Workspace $ws
        Edit-RuntimeConfig -Workspace $ws -Mutate {
            param($c)
            $c.winget.excludeIds = @('Vendor.Beta')
        }
        Clear-StubCalls -Workspace $ws
        $policyResult = Invoke-Cli -Workspace $ws -Arguments @('update', '--id', 'Vendor.Beta', '--json')
        Assert-True ($policyResult.ExitCode -eq 1) "Excluded selection should exit 1, got $($policyResult.ExitCode); stdout=[$($policyResult.StdOut)]"
        $policyJson = ConvertFrom-BareJsonResult -Result $policyResult -Label 'policy guard json'
        $policySkipped = @($policyJson.Skipped)
        Assert-True ($policySkipped.Count -eq 1 -and [string]$policySkipped[0].Id -eq 'Vendor.Beta' -and [string]$policySkipped[0].ReasonCode -eq 'excluded_id') 'Selection bypassed winget.excludeIds policy.'
        Assert-True (@(Get-StubInstallCalls -Workspace $ws).Count -eq 0) 'Policy-excluded package must not invoke winget upgrade --id.'

        Set-StubShow -Workspace $ws -Id 'Vendor.Gamma' -Name 'Stub App C' -Version '3.0.0' -InstallerType 'exe'
        Clear-StubCalls -Workspace $ws
        $unsafeResult = Invoke-Cli -Workspace $ws -Arguments @('update', '--id', 'Vendor.Gamma', '--json')
        Assert-True ($unsafeResult.ExitCode -eq 1) "Unsafe installer selection should exit 1, got $($unsafeResult.ExitCode); stdout=[$($unsafeResult.StdOut)]"
        $unsafeJson = ConvertFrom-BareJsonResult -Result $unsafeResult -Label 'unsafe guard json'
        $unsafeSkipped = @($unsafeJson.Skipped)
        Assert-True ($unsafeSkipped.Count -eq 1 -and [string]$unsafeSkipped[0].Id -eq 'Vendor.Gamma' -and [string]$unsafeSkipped[0].ReasonCode -eq 'unsafe_interactive_installer') 'Selection bypassed unsafe-installer protection.'
        Assert-True (@(Get-StubInstallCalls -Workspace $ws).Count -eq 0) 'Unsafe package must not invoke winget upgrade --id.'

        $gammaQueue = @(Get-QueueById -Workspace $ws -Id 'Vendor.Gamma')
        Assert-True ($gammaQueue.Count -eq 1 -and [string]$gammaQueue[0].Marker -eq 'keep-gamma' -and [string]$gammaQueue[0].Status -eq 'pending') 'Rejected selections modified the existing unselected queue.'
    }

    Invoke-IsolatedTest 'admin mode without elevation blocks selected update before discovery and preserves queue' {
        $ws = New-IntegrationWorkspace -Name 'elevation'
        Set-StubStandardScenario -Workspace $ws
        Disable-SafetyProbes -Workspace $ws
        Enable-RelaxedScopes -Workspace $ws
        Edit-RuntimeConfig -Workspace $ws -Mutate {
            param($c)
            $c.elevation.enabled = $true
        }
        $gamma = New-QueueItem -Id 'Vendor.Gamma' -Name 'Stub App C' -FromVersion '1.0.0' -ToVersion '3.0.0' -Marker 'keep-gamma'
        Set-StateQueue -Workspace $ws -Items @($gamma)

        $result = Invoke-ForcedNonElevatedCli -Workspace $ws -Arguments @('--id', 'Vendor.Alpha', '--json')
        Assert-True ($result.ExitCode -eq 0) "Blocked JSON update should exit 0 under current CLI contract, got $($result.ExitCode); stdout=[$($result.StdOut)] stderr=[$($result.StdErr)]"
        $json = ConvertFrom-BareJsonResult -Result $result -Label 'elevation blocked json'
        Assert-True ([string]$json.Outcome -eq 'blocked' -and ([string]$json.Reason -eq 'elevation_required' -or @($json.Reasons) -contains 'elevation_required')) "Expected blocked/elevation_required, got $($json.Outcome)/$($json.Reason)."
        Assert-True ([bool]$json.Success -eq $false -and [int]$json.Processed -eq 0 -and [int]$json.Succeeded -eq 0 -and [int]$json.Failed -eq 0) 'Blocked response should report no processed work.'
        Assert-True (@($json.SelectedIds).Count -eq 0 -and @($json.Skipped).Count -eq 0 -and @($json.Results).Count -eq 0) 'Blocked response should not select or skip packages.'
        Assert-True (@(Get-StubCalls -Workspace $ws).Count -eq 0) 'Blocked elevation path must not invoke winget at all.'
        $gammaQueue = @(Get-QueueById -Workspace $ws -Id 'Vendor.Gamma')
        Assert-True ($gammaQueue.Count -eq 1 -and [string]$gammaQueue[0].Marker -eq 'keep-gamma' -and [string]$gammaQueue[0].Status -eq 'pending') 'Blocked elevation path modified existing queue.'
    }

    Invoke-IsolatedTest 'downgrade or lower-than-target installed version is never reported as success' {
        $ws = New-IntegrationWorkspace -Name 'downgrade'
        Set-StubStandardScenario -Workspace $ws
        Disable-SafetyProbes -Workspace $ws
        Enable-RelaxedScopes -Workspace $ws
        $packages = @(
            [pscustomobject]@{ Name = 'Stub App A'; Id = 'Vendor.Alpha'; Version = '2.0.0'; Available = '3.0.0'; Source = 'winget' },
            [pscustomobject]@{ Name = 'Stub App B'; Id = 'Vendor.Beta'; Version = '2.0.0'; Available = '3.0.0'; Source = 'winget' }
        )
        Set-StubDiscover -Workspace $ws -Packages $packages
        Set-StubShow -Workspace $ws -Id 'Vendor.Alpha' -Name 'Stub App A' -Version '3.0.0'
        Set-StubShow -Workspace $ws -Id 'Vendor.Beta' -Name 'Stub App B' -Version '3.0.0'
        Set-StubInstall -Workspace $ws -Id 'Vendor.Alpha' -ExitCode 0 -AfterVersion '1.5.0' -OutText 'Successfully installed'
        Set-StubInstall -Workspace $ws -Id 'Vendor.Beta' -ExitCode 0 -AfterVersion '2.5.0' -OutText 'Successfully installed'

        $result = Invoke-Cli -Workspace $ws -Arguments @('update', '--id', 'Vendor.Alpha', '--id', 'Vendor.Beta', '--json')
        Assert-True ($result.ExitCode -eq 1) "Downgrade regression run should exit 1, got $($result.ExitCode); stdout=[$($result.StdOut)] stderr=[$($result.StdErr)]"
        $json = ConvertFrom-BareJsonResult -Result $result -Label 'downgrade json'
        Assert-True ([string]$json.Outcome -eq 'partial_success' -and [bool]$json.Success -eq $false) "Expected failed/partial_success for downgrade, got $($json.Outcome)/$($json.Success)."
        Assert-True ([int]$json.Processed -eq 2 -and [int]$json.Succeeded -eq 0 -and [int]$json.Failed -eq 2) "Downgrade must not count as success: succeeded=$($json.Succeeded) failed=$($json.Failed)."
        $items = @($json.Results)
        $alpha = @($items | Where-Object { [string]$_.PackageId -eq 'Vendor.Alpha' })
        $beta = @($items | Where-Object { [string]$_.PackageId -eq 'Vendor.Beta' })
        Assert-True ($alpha.Count -eq 1 -and [string]$alpha[0].Status -eq 'failed' -and [string]$alpha[0].ReasonCode -eq 'version_downgrade') "Vendor.Alpha downgrade should fail with version_downgrade, got status=[$($alpha[0].Status)] reason=[$($alpha[0].ReasonCode)]."
        Assert-True ($beta.Count -eq 1 -and [string]$beta[0].Status -eq 'failed' -and [string]$beta[0].ReasonCode -eq 'version_mismatch') "Vendor.Beta lower-than-target version should fail with version_mismatch, got status=[$($beta[0].Status)] reason=[$($beta[0].ReasonCode)]."
        $alphaQueue = @(Get-QueueById -Workspace $ws -Id 'Vendor.Alpha')
        $betaQueue = @(Get-QueueById -Workspace $ws -Id 'Vendor.Beta')
        Assert-True ($alphaQueue.Count -eq 1 -and [string]$alphaQueue[0].Status -eq 'failed' -and [string]$alphaQueue[0].LastErrorCode -eq 'version_downgrade') 'Downgraded Vendor.Alpha was not retained as failed in queue.'
        Assert-True ($betaQueue.Count -eq 1 -and [string]$betaQueue[0].Status -eq 'failed' -and [string]$betaQueue[0].LastErrorCode -eq 'version_mismatch') 'Lower-than-target Vendor.Beta was not retained as failed in queue.'
        Assert-True ((Get-Content -LiteralPath (Join-Path $ws.StubDir 'installed.Vendor.Alpha.txt') -Raw).Trim() -eq '1.5.0') 'Stub did not record the downgraded installed version.'
        Assert-True ((Get-Content -LiteralPath (Join-Path $ws.StubDir 'installed.Vendor.Beta.txt') -Raw).Trim() -eq '2.5.0') 'Stub did not record the lower-than-target installed version.'
    }

    Invoke-IsolatedTest 'duplicate IDs are deduplicated and repeated scans do not duplicate work or unselected queue' {
        $ws = New-IntegrationWorkspace -Name 'duplicates'
        Set-StubStandardScenario -Workspace $ws
        Disable-SafetyProbes -Workspace $ws
        Enable-RelaxedScopes -Workspace $ws
        $beta = New-QueueItem -Id 'Vendor.Beta' -Name 'Stub App B' -FromVersion '1.0.0' -ToVersion '2.0.5' -Marker 'keep-beta'
        Set-StateQueue -Workspace $ws -Items @($beta)

        $first = Invoke-Cli -Workspace $ws -Arguments @('update', '--id', 'Vendor.Alpha', '--id', 'vendor.alpha', '--id', 'VENDOR.ALPHA', '--json')
        Assert-True ($first.ExitCode -eq 0) "Duplicate-ID update should exit 0, got $($first.ExitCode); stdout=[$($first.StdOut)]"
        $firstJson = ConvertFrom-BareJsonResult -Result $first -Label 'duplicate id json'
        Assert-True ([int]$firstJson.Processed -eq 1 -and @($firstJson.SelectedIds).Count -eq 1) 'Duplicate IDs should collapse to one selected package.'
        Assert-True (@($firstJson.RequestedIds).Count -eq 1 -and [string]$firstJson.RequestedIds[0] -ieq 'Vendor.Alpha') 'RequestedIds should be deduplicated case-insensitively.'
        Assert-True (@($firstJson.Duplicates).Count -eq 2) "Expected 2 duplicate entries, got $(@($firstJson.Duplicates).Count)."
        $installsAfterFirst = @(Get-StubInstallCalls -Workspace $ws)
        Assert-True ($installsAfterFirst.Count -eq 1 -and [string]$installsAfterFirst[0].Id -eq 'Vendor.Alpha') 'Duplicate IDs caused more than one install call.'
        Assert-True (@(Get-StubDiscoveryCalls -Workspace $ws).Count -eq 1) 'Single invocation should scan discovery once.'
        $queueAfterFirst = @(Get-QueueItems -Workspace $ws)
        Assert-True ($queueAfterFirst.Count -eq 1 -and [string]$queueAfterFirst[0].Id -eq 'Vendor.Beta' -and [string]$queueAfterFirst[0].Marker -eq 'keep-beta') 'Unselected queue changed after duplicate-ID run.'

        Clear-StubCalls -Workspace $ws
        $second = Invoke-Cli -Workspace $ws -Arguments @('update', '--id', 'Vendor.Alpha', '--json')
        Assert-True ($second.ExitCode -eq 0) "Repeated selected update should exit 0, got $($second.ExitCode); stdout=[$($second.StdOut)]"
        Assert-True (@(Get-StubInstallCalls -Workspace $ws).Count -eq 1) 'Repeated invocation must issue exactly one install call.'
        Assert-True (@(Get-StubDiscoveryCalls -Workspace $ws).Count -eq 1) 'Repeated invocation must issue exactly one discovery scan.'
        $queueAfterSecond = @(Get-QueueItems -Workspace $ws)
        Assert-True ($queueAfterSecond.Count -eq 1 -and [string]$queueAfterSecond[0].Id -eq 'Vendor.Beta' -and [string]$queueAfterSecond[0].Marker -eq 'keep-beta') 'Repeated invocation duplicated or modified unselected queue items.'

        $dupWs = New-IntegrationWorkspace -Name 'duplicate-discovery'
        Set-StubStandardScenario -Workspace $dupWs
        Disable-SafetyProbes -Workspace $dupWs
        Enable-RelaxedScopes -Workspace $dupWs
        $duplicates = @(
            [pscustomobject]@{ Name = 'Stub App A'; Id = 'Vendor.Alpha'; Version = '1.0.0'; Available = '2.0.0'; Source = 'winget' },
            [pscustomobject]@{ Name = 'Stub App A'; Id = 'Vendor.Alpha'; Version = '1.0.0'; Available = '2.0.0'; Source = 'winget' }
        )
        Set-StubDiscover -Workspace $dupWs -Packages $duplicates
        $gamma = New-QueueItem -Id 'Vendor.Gamma' -Name 'Stub App C' -FromVersion '1.0.0' -ToVersion '3.0.0' -Marker 'keep-gamma'
        Set-StateQueue -Workspace $dupWs -Items @($gamma)
        $ambiguous = Invoke-Cli -Workspace $dupWs -Arguments @('update', '--id', 'Vendor.Alpha', '--json')
        Assert-True ($ambiguous.ExitCode -eq 1) "Duplicate discovery rows should exit 1, got $($ambiguous.ExitCode); stdout=[$($ambiguous.StdOut)]"
        $ambiguousJson = ConvertFrom-BareJsonResult -Result $ambiguous -Label 'ambiguous json'
        $ambiguousSkipped = @($ambiguousJson.Skipped)
        Assert-True ($ambiguousSkipped.Count -eq 1 -and [string]$ambiguousSkipped[0].ReasonCode -eq 'ambiguous_candidate') 'Duplicate discovery rows should be rejected as ambiguous_candidate.'
        Assert-True (@(Get-StubInstallCalls -Workspace $dupWs).Count -eq 0) 'Ambiguous duplicate discovery rows must not install anything.'
        $dupGamma = @(Get-QueueById -Workspace $dupWs -Id 'Vendor.Gamma')
        Assert-True ($dupGamma.Count -eq 1 -and [string]$dupGamma[0].Marker -eq 'keep-gamma') 'Ambiguous duplicate discovery modified existing queue.'
    }

    Invoke-IsolatedTest 'legacy update without --id keeps working and emits JSON' {
        $ws = New-IntegrationWorkspace -Name 'legacy-json'
        Set-StubStandardScenario -Workspace $ws
        Disable-SafetyProbes -Workspace $ws
        Enable-RelaxedScopes -Workspace $ws
        $beta = New-QueueItem -Id 'Vendor.Beta' -Name 'Stub App B' -FromVersion '1.0.0' -ToVersion '2.0.5' -Marker 'legacy-beta'
        Set-StateQueue -Workspace $ws -Items @($beta)
        Edit-RuntimeConfig -Workspace $ws -Mutate { param($c) $c.schedule.retry.maxAttemptsPerDay = 3 }
        $state = Read-JsonFileStrict -Path $ws.StatePath
        $state.lastFullRunDate = (Get-Date).ToString('yyyy-MM-dd')
        $state.nextDiscoveryAtUtc = [DateTime]::UtcNow.AddHours(6).ToString('o')
        $state.queue = @($beta)
        Write-Utf8File -Path $ws.StatePath -Text ($state | ConvertTo-Json -Depth 20)

        $result = Invoke-Cli -Workspace $ws -Arguments @('update', '--json')
        Assert-True ($result.ExitCode -eq 0) "Legacy JSON update should exit 0, got $($result.ExitCode); stdout=[$($result.StdOut)] stderr=[$($result.StdErr)]"
        $json = ConvertFrom-BareJsonResult -Result $result -Label 'legacy update json'
        Assert-True ([string]$json.Outcome -eq 'completed' -and [bool]$json.Success -eq $true -and [int]$json.Succeeded -eq 1) "Legacy update JSON outcome mismatch: $($json.Outcome)/$($json.Succeeded)."
        Assert-True (@($json.RequestedIds).Count -eq 0 -and @($json.SelectedIds).Count -eq 0) 'Legacy update should report no requested/selected IDs.'
        $installs = @(Get-StubInstallCalls -Workspace $ws)
        Assert-True ($installs.Count -eq 1 -and [string]$installs[0].Id -eq 'Vendor.Beta') 'Legacy update did not run queued Vendor.Beta.'
        Assert-True (@(Get-QueueItems -Workspace $ws).Count -eq 0) 'Legacy update did not clear completed queue item.'
    }
}
finally {
    try { Initialize-SUEnvironment -RootPath $projectRoot } catch { }
    try { & $script:Module { param($n) Remove-Item -Path ("function:script:" + $n) -ErrorAction SilentlyContinue } 'Register-ScheduledTask' } catch { }
    try { & $script:Module { param($n) Remove-Item -Path ("function:script:" + $n) -ErrorAction SilentlyContinue } 'Unregister-ScheduledTask' } catch { }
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
Write-Host ("Manual integration tests passed: {0}; failed: {1}" -f $script:Passed, $script:Failed)
if ($script:Failed -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host $failure }
    exit 1
}
exit 0
