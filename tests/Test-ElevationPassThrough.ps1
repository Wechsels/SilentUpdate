$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $projectRoot 'src\SilentUpdate\SilentUpdate.psd1'
Import-Module -Name $modulePath -Force
$script:Module = Get-Module SilentUpdate

$script:Passed = 0
$script:Failed = 0
$script:Failures = New-Object 'System.Collections.Generic.List[string]'
$tempBase = Join-Path ([IO.Path]::GetTempPath()) ("SilentUpdateElevationTests-{0}-{1}" -f $PID, [Guid]::NewGuid().ToString('N'))

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
public sealed class SUProgressCaptureWriter : TextWriter {
    public List<DateTime> Times = new List<DateTime>();
    public List<string> Lines = new List<string>();
    private StringBuilder current = new StringBuilder();
    public override Encoding Encoding { get { return Encoding.UTF8; } }
    public override void Write(char value) {
        if (value == '\n') FlushLine();
        else if (value != '\r') current.Append(value);
    }
    public override void Write(string value) {
        if (value == null) return;
        foreach (char c in value) Write(c);
    }
    public override void WriteLine(string value) {
        if (value != null) Write(value);
        FlushLine();
    }
    private void FlushLine() {
        string line = current.ToString();
        current.Length = 0;
        Times.Add(DateTime.UtcNow);
        Lines.Add(line);
    }
}
'@

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Invoke-IsolatedTest {
    param([string]$Name, [scriptblock]$Body)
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

$originalElevated = Get-ModuleFunctionBody 'Test-SUElevated'
$originalStart = Get-ModuleFunctionBody 'Invoke-SUStartProcess'
$originalCycle = Get-ModuleFunctionBody 'Invoke-SUMonitorCycle'
$originalRuntimeAllowed = Get-ModuleFunctionBody 'Test-SUElevationRuntimeAllowed'
$originalCancelFile = $env:SILENTUPDATE_ELEVATION_CANCEL_FILE

try {
    [void](New-Item -ItemType Directory -Path $tempBase -Force)
    $env:SILENTUPDATE_ELEVATION_CANCEL_FILE = Join-Path $tempBase 'cancel-cache.json'
    Set-ModuleFunction 'Test-SUElevationRuntimeAllowed' { param([string]$RuntimeRoot, [string]$ScriptPath) return $true }

    $root = New-TestRoot 'elevation'
    $config = Read-SUConfig
    $config.elevation.enabled = $true
    Write-SUJsonAtomic -Path (Get-SUPath 'config') -Object $config
    $fakeScript = Join-Path $root 'fake-cli.ps1'
    $recordPath = Join-Path $root 'record.txt'
    $fakeLines = @(
        'param([string]$Command = "", [Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest = @())'
        '$lines = @("cmd=$Command", "count=$($Rest.Count)", "env=$env:SILENTUPDATE_ELEVATED_CHILD")'
        'for ($i = 0; $i -lt $Rest.Count; $i++) { $lines += "arg$i=<$($Rest[$i])>" }'
        '[IO.File]::WriteAllLines(__RECORD__, $lines, (New-Object Text.UTF8Encoding($false)))'
        'Write-Host ("CHILD-OUT:" + $Command + ":" + ($Rest -join ","))'
        'if ($env:SU_TEST_ELEV_EXIT) { exit ([int]$env:SU_TEST_ELEV_EXIT) }'
        'exit 0'
    )
    $fakeText = ($fakeLines -join "`r`n").Replace('__RECORD__', "'" + $recordPath.Replace("'", "''") + "'")
    [IO.File]::WriteAllText($fakeScript, $fakeText, (New-Object Text.UTF8Encoding($false)))

    $global:SUElevMock = @{ Calls = 0 }
    Set-ModuleFunction 'Test-SUElevated' { return $false }
    Set-ModuleFunction 'Invoke-SUStartProcess' {
        param([string]$FilePath, [string]$ArgumentList, [string]$Verb, [switch]$Wait, [switch]$PassThru)
        $global:SUElevMock.Calls++
        $startParams = @{ FilePath = $FilePath; ArgumentList = $ArgumentList; WindowStyle = 'Hidden'; PassThru = $true }
        if ($Wait) { $startParams['Wait'] = $true }
        return (Start-Process @startParams)
    }

    Invoke-IsolatedTest 'Elevated wrapper passes no arguments for plain update' {
        Remove-Item Env:\SU_TEST_ELEV_EXIT -ErrorAction SilentlyContinue
        $result = @(Invoke-SUCommandElevation -Command 'update' -Arguments @() -ScriptPath $fakeScript 6>&1)
        $code = [int]$result[-1]
        $record = [IO.File]::ReadAllText($recordPath)
        Assert-True ($code -eq 0) "Plain update should succeed, got $code."
        Assert-True ($record -match 'count=0') "Empty argument array must not become a single empty argument: $record"
        Assert-True ($record -match 'env=1') 'Elevated wrapper must mark child to prevent nested elevation.'
    }

    Invoke-IsolatedTest 'Elevated wrapper preserves repeated --id, --json and special characters' {
        $env:SU_TEST_ELEV_EXIT = '7'
        try {
            $arguments = @('--id', 'Vendor.App', '--id', 'Other App', '--json', "q'x", '$env:NOPE')
            $result = @(Invoke-SUCommandElevation -Command 'update' -Arguments $arguments -ScriptPath $fakeScript 6>&1)
            $code = [int]$result[-1]
            $lines = @([IO.File]::ReadAllLines($recordPath))
            Assert-True ($code -eq 7) "Exit code 7 should propagate, got $code."
            Assert-True ($lines -contains 'count=7') "Expected seven separate arguments: $($lines -join '|')"
            Assert-True ($lines -contains 'arg0=<--id>') 'First --id token was altered.'
            Assert-True ($lines -contains 'arg1=<Vendor.App>') 'First package id was altered.'
            Assert-True ($lines -contains 'arg2=<--id>') 'Second --id token was altered.'
            Assert-True ($lines -contains 'arg3=<Other App>') 'Argument with a space was split.'
            Assert-True ($lines -contains 'arg4=<--json>') '--json was altered.'
            Assert-True ($lines -contains "arg5=<q'x>") 'Single quote in argument was not preserved.'
            Assert-True ($lines -contains 'arg6=<$env:NOPE>') 'Dollar expression in argument was evaluated.'
            Assert-True (($result[0..($result.Count - 2)] -join "`n") -match 'CHILD-OUT:update:--id,Vendor\.App') 'Child output was not propagated.'
        }
        finally { Remove-Item Env:\SU_TEST_ELEV_EXIT -ErrorAction SilentlyContinue }
    }

    Invoke-IsolatedTest 'Elevated wrapper preserves Console.Out JSON output from the child CLI' {
        $jsonScript = Join-Path $root 'fake-json-cli.ps1'
        $jsonLines = @(
            'param([string]$Command = "", [Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest = @())'
            'Write-Host "HOST-BEFORE-JSON"'
            '[Console]::Out.WriteLine(''{'')'
            '[Console]::Out.WriteLine(''  "Outcome": "blocked",'')'
            '[Console]::Out.WriteLine(''  "Reason": "cpu_high",'')'
            '[Console]::Out.WriteLine(''  "Reasons": ["cpu_high"]'')'
            '[Console]::Out.WriteLine(''}'')'
            'exit 0'
        )
        [IO.File]::WriteAllText($jsonScript, ($jsonLines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($true)))
        $result = @(Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', 'Vendor.App', '--json') -ScriptPath $jsonScript 6>&1)
        $code = [int]$result[-1]
        $output = @($result[0..($result.Count - 2)] | ForEach-Object { $_.ToString() }) -join "`n"
        Assert-True ($code -eq 0) "Console.Out JSON wrapper should keep exit code 0, got $code."
        Assert-True ($output -match 'HOST-BEFORE-JSON') "Write-Host output was lost: $output"
        Assert-True ($output -match '"Outcome"\s*:\s*"blocked"') "Console.Out JSON was lost: $output"
        Assert-True ($output -match '"Reasons"\s*:\s*\[\s*"cpu_high"\s*\]') "Console.Out JSON reason was lost: $output"
    }

    Invoke-IsolatedTest 'Admin RunAs wrapper streams first download progress before elevated child exits' {
        $progressScript = Join-Path $root 'fake-progress-cli.ps1'
        $exitStampPath = Join-Path $root 'progress-exit.txt'
        if (Test-Path -LiteralPath $exitStampPath) { Remove-Item -LiteralPath $exitStampPath -Force }
        $moduleLiteral = $modulePath.Replace("'", "''")
        $exitLiteralValue = $exitStampPath.Replace("'", "''")
        $progressLines = @(
            'param([string]$Command = "", [Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest = @())'
            "Import-Module '$moduleLiteral' -Force"
            'Set-SUProgressMode -Enabled'
            'Write-SUProgressEvent -Event ''package_start'' -Data @{ packageId = ''Demo.App''; name = ''Demo App''; index = 1; total = 1 }'
            'Start-Sleep -Milliseconds 250'
            'Write-SUProgressEvent -Event ''package_progress'' -Data @{ packageId = ''Demo.App''; name = ''Demo App''; phase = ''downloading''; indeterminate = $false; percent = 42; index = 1; total = 1 }'
            'Start-Sleep -Milliseconds 1100'
            "[IO.File]::WriteAllText('$exitLiteralValue', [DateTime]::UtcNow.ToString('o'))"
            'Write-Host ''PROGRESS-CHILD-DONE'''
            'exit 0'
        )
        [IO.File]::WriteAllText($progressScript, ($progressLines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($true)))
        $capture = New-Object SUProgressCaptureWriter
        $originalError = [Console]::Error
        [Console]::SetError($capture)
        try {
            $result = @(Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', 'Demo.App', '--json', '--progress') -ScriptPath $progressScript 6>&1)
        }
        finally {
            [Console]::SetError($originalError)
        }
        $code = [int]$result[-1]
        Assert-True ($code -eq 0) "Progress wrapper should exit 0, got $code."
        Assert-True (Test-Path -LiteralPath $exitStampPath) 'Elevated stub did not write its exit timestamp.'
        $downloadIndex = -1
        $downloadEvent = $null
        for ($i = 0; $i -lt $capture.Lines.Count; $i++) {
            $line = [string]$capture.Lines[$i]
            if ($line.StartsWith('SU-PROGRESS ', [StringComparison]::Ordinal) -and $line -match '"phase":"downloading"') {
                $downloadIndex = $i
                $downloadEvent = $line.Substring(12) | ConvertFrom-Json
                break
            }
        }
        Assert-True ($downloadIndex -ge 0 -and $null -ne $downloadEvent) ("Elevated download progress was not forwarded. stderr=[" + ($capture.Lines -join ' | ') + "]")
        Assert-True ([int]$downloadEvent.percent -eq 42 -and $downloadEvent.indeterminate -eq $false) 'Elevated download event lost its explicit percent.'
        $exitAt = [DateTime]::Parse([IO.File]::ReadAllText($exitStampPath).Trim(), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        $leadMs = ($exitAt - $capture.Times[$downloadIndex]).TotalMilliseconds
        Assert-True ($leadMs -gt 400) "First admin download event must arrive before elevated child exits, lead=${leadMs}ms"
    }

    Invoke-IsolatedTest 'Non-cancellation exit code 2 is propagated and does not suppress later prompts' {
        $env:SU_TEST_ELEV_EXIT = '2'
        try {
            $before = $global:SUElevMock.Calls
            $first = Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', 'Exit.Two') -ScriptPath $fakeScript -InformationAction SilentlyContinue
            $second = Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', 'Exit.Two') -ScriptPath $fakeScript -InformationAction SilentlyContinue
            Assert-True ($first -eq 2 -and $second -eq 2) "Child exit code 2 must propagate, got $first/$second."
            Assert-True (($global:SUElevMock.Calls - $before) -eq 2) 'Child exit code 2 was mistaken for UAC cancellation.'
        }
        finally { Remove-Item Env:\SU_TEST_ELEV_EXIT -ErrorAction SilentlyContinue }
    }

    Invoke-IsolatedTest 'Elevated wrapper handles Chinese script path and arguments under PowerShell 5.1' {
        $cn = -join ([char[]](0x4E2D, 0x6587))
        $cnRoot = Join-Path $tempBase ($cn + '-dir')
        [void](New-Item -ItemType Directory -Path $cnRoot -Force)
        $cnScript = Join-Path $cnRoot ($cn + '-cli.ps1')
        $cnRecord = Join-Path $cnRoot 'record.txt'
        $cnText = ($fakeLines -join "`r`n").Replace('__RECORD__', "'" + $cnRecord.Replace("'", "''") + "'")
        [IO.File]::WriteAllText($cnScript, $cnText, (New-Object Text.UTF8Encoding($true)))
        Remove-Item Env:\SU_TEST_ELEV_EXIT -ErrorAction SilentlyContinue
        $result = @(Invoke-SUCommandElevation -Command 'update' -Arguments @('--id', ($cn + '.App')) -ScriptPath $cnScript 6>&1)
        $code = [int]$result[-1]
        $lines = @([IO.File]::ReadAllLines($cnRecord, (New-Object Text.UTF8Encoding($false))))
        Assert-True ($code -eq 0) "Chinese-path wrapper should succeed, got $code."
        Assert-True ($lines -contains ('arg1=<' + $cn + '.App>')) "Chinese argument was corrupted: $($lines -join '|')"
        Assert-True ($lines -contains ('arg0=<--id>')) 'Option token missing for Chinese-path wrapper.'
    }

    Invoke-IsolatedTest 'Read-only commands never request elevation' {
        $before = $global:SUElevMock.Calls
        foreach ($command in @('status', 'check', 'queue', 'history', 'logs', 'config')) {
            $code = Invoke-SUCommandElevation -Command $command -Arguments @('--json') -ScriptPath $fakeScript 6>$null
            Assert-True ($null -eq $code) "$command must not request elevation."
        }
        Assert-True ($global:SUElevMock.Calls -eq $before) 'Read-only command started an elevation process.'
    }

    Invoke-IsolatedTest 'Cancelled UAC returns 2 and does not prompt again in the same session' {
        $global:SUElevMock.Calls = 0
        Set-ModuleFunction 'Invoke-SUStartProcess' {
            param([string]$FilePath, [string]$ArgumentList, [string]$Verb, [switch]$Wait, [switch]$PassThru)
            $global:SUElevMock.Calls++
            throw (New-Object System.ComponentModel.Win32Exception(1223))
        }
        $first = Invoke-SUCommandElevation -Command 'update' -ScriptPath $fakeScript -InformationAction SilentlyContinue
        $second = Invoke-SUCommandElevation -Command 'update' -ScriptPath $fakeScript -InformationAction SilentlyContinue
        Assert-True ($first -eq 2 -and $second -eq 2) "Cancellation must return 2 both times, got $first/$second."
        Assert-True ($global:SUElevMock.Calls -eq 1) 'Cancelled UAC prompted again in the same session.'
        $check = Invoke-SUCommandElevation -Command 'check' -Arguments @('--json') -ScriptPath $fakeScript -InformationAction SilentlyContinue
        Assert-True ($null -eq $check) 'Read-only check must still return without elevation after cancellation.'
    }

    Invoke-IsolatedTest 'Monitor retries transient cycle failures without exiting' {
        $monitorRoot = New-TestRoot 'monitor'
        $config = Read-SUConfig
        $config.monitor.startupDelaySeconds = 0
        $config.monitor.intervalSeconds = 1
        Write-SUJsonAtomic -Path (Get-SUPath 'config') -Object $config
        $global:SUCycleMock = @{ Count = 0 }
        Set-ModuleFunction 'Invoke-SUMonitorCycle' {
            param([Parameter(Mandatory = $true)][object]$Config)
            $global:SUCycleMock.Count++
            if ($global:SUCycleMock.Count -eq 1) { throw 'simulated transient cycle failure' }
            return [pscustomobject]@{ Action = 'stop' }
        }
        $exitCode = Start-SUMonitor
        Assert-True ($exitCode -eq 0) "Monitor should survive a transient cycle error, exit=$exitCode."
        Assert-True ($global:SUCycleMock.Count -eq 2) "Monitor should retry after a failed cycle, calls=$($global:SUCycleMock.Count)."
        $logText = [IO.File]::ReadAllText((Join-Path $monitorRoot 'logs\silentupdate.log'))
        Assert-True ($logText -match 'monitor_cycle_error') 'Cycle failure retry was not logged.'
    }

    Invoke-IsolatedTest 'Monitor exposes config error and retries in normal mode, fails Once' {
        $onceRoot = New-TestRoot 'monitor-once'
        [IO.File]::WriteAllText((Join-Path $onceRoot 'config.json'), '{ broken', (New-Object Text.UTF8Encoding($false)))
        $onceCode = Start-SUMonitor -Once
        $state = Read-SUState
        Assert-True ($onceCode -eq 1) "Once with invalid config should exit 1, got $onceCode."
        Assert-True (-not [bool]$state.monitor.running) 'Monitor must not remain running after exit.'
    }
}
finally {
    Set-ModuleFunction 'Test-SUElevated' $originalElevated
    Set-ModuleFunction 'Invoke-SUStartProcess' $originalStart
    Set-ModuleFunction 'Invoke-SUMonitorCycle' $originalCycle
    Set-ModuleFunction 'Test-SUElevationRuntimeAllowed' $originalRuntimeAllowed
    Remove-Variable -Name SUCycleMock -Scope Global -ErrorAction SilentlyContinue
    Remove-Item Env:\SU_TEST_ELEV_EXIT -ErrorAction SilentlyContinue
    if ($null -eq $originalCancelFile) { Remove-Item Env:\SILENTUPDATE_ELEVATION_CANCEL_FILE -ErrorAction SilentlyContinue }
    else { $env:SILENTUPDATE_ELEVATION_CANCEL_FILE = $originalCancelFile }
    try { Initialize-SUEnvironment -RootPath $projectRoot } catch { }
    if (Test-Path -LiteralPath $tempBase) {
        $resolvedTemp = [IO.Path]::GetFullPath($tempBase)
        $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        if ($resolvedTemp.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $resolvedTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Host ("Elevation/monitor tests passed: " + $script:Passed + "; failed: " + $script:Failed)
if ($script:Failed -gt 0) {
    $script:Failures | ForEach-Object { Write-Host $_ }
    exit 1
}
exit 0
