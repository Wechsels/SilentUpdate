[CmdletBinding()]
param(
    [switch]$KeepTemporary
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$projectRoot = Split-Path -Parent $PSScriptRoot
$trayDir = Join-Path $projectRoot 'app\SilentUpdate.Tray'
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('SilentUpdateProcessRunner-' + [Guid]::NewGuid().ToString('N'))
$utf8 = New-Object Text.UTF8Encoding($false)

function Write-Utf8 {
    param([string]$Path, [string]$Text)
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { [void](New-Item -ItemType Directory -Path $directory -Force) }
    [IO.File]::WriteAllText($Path, $Text, $utf8)
}

try {
    $messagesPath = Join-Path $projectRoot 'resources\messages.json'
    $messages = Get-Content -LiteralPath $messagesPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($key in @('reason.version_mismatch', 'reason.version_unverified')) {
        $property = $messages.PSObject.Properties[$key]
        if ($null -eq $property -or [string]::IsNullOrWhiteSpace([string]$property.Value) -or ([string]$property.Value) -eq $key) {
            throw "Missing localized message key: $key"
        }
    }

    [void](New-Item -ItemType Directory -Path $tempRoot -Force)
    $harnessPath = Join-Path $tempRoot 'ProcessRunnerHarness.cs'
    Write-Utf8 $harnessPath @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    internal static class ProcessRunnerHarness
    {
        private static int failures;
        private static string root;
        private static string powershell;

        private static void Check(bool ok, string name, string detail)
        {
            if (ok) { Console.WriteLine("PASS " + name); return; }
            failures++;
            Console.WriteLine("FAIL " + name + " :: " + detail);
        }

        private static string PsQuote(string value)
        {
            return "'" + (value ?? "").Replace("'", "''") + "'";
        }

        private static void WriteScript(string path, string text)
        {
            File.WriteAllText(path, text, new UTF8Encoding(false));
        }

        private static bool IsAlive(int pid)
        {
            try
            {
                using (Process process = Process.GetProcessById(pid))
                {
                    return !process.HasExited;
                }
            }
            catch (ArgumentException) { return false; }
            catch (InvalidOperationException) { return false; }
        }

        private static int CountLines(string text, string prefix)
        {
            int count = 0;
            foreach (string raw in (text ?? "").Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                if (raw.StartsWith(prefix, StringComparison.Ordinal)) count++;
            }
            return count;
        }

        private static bool InvokeOrphanCheck(Dictionary<string, object> orphan)
        {
            MethodInfo method = typeof(SettingsForm).GetMethod("IsOrphanProcessActive",
                BindingFlags.Static | BindingFlags.NonPublic);
            if (method == null) throw new InvalidOperationException("IsOrphanProcessActive was not found.");
            return (bool)method.Invoke(null, new object[] { orphan });
        }

        private static void TestNormalUtf8AndProgress(string loggingPath)
        {
            string script = Path.Combine(root, "child-utf8.ps1");
            WriteScript(script,
                ". " + PsQuote(loggingPath) + Environment.NewLine +
                "Write-Output ('CJK:' + [char]0x4E2D + [char]0x6587)" + Environment.NewLine +
                "Write-Output 'SU-PROGRESS {\"event\":\"package_start\",\"packageId\":\"Vendor.App\"}'" + Environment.NewLine +
                "[Console]::Error.WriteLine('ERR:' + [char]0x4E2D)" + Environment.NewLine +
                "exit 0" + Environment.NewLine);
            string args = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\"";
            CliResult result = ProcessRunner.Run(powershell, args, 20000);
            string expectedCjk = "CJK:" + (char)0x4E2D + (char)0x6587;
            string expectedErr = "ERR:" + (char)0x4E2D;
            bool ok = result != null && !result.TimedOut && result.ExitCode == 0 &&
                result.Output.IndexOf(expectedCjk, StringComparison.Ordinal) >= 0 &&
                result.Error.IndexOf(expectedErr, StringComparison.Ordinal) >= 0 &&
                result.Progress.Count == 1 &&
                result.Progress[0].PackageId == "Vendor.App";
            Check(ok, "Run decodes UTF-8 PowerShell output outside zh-CN locale",
                "exit=" + (result == null ? "null" : result.ExitCode.ToString()) +
                " out=" + (result == null ? "" : result.Output.Replace("\r", "\\r").Replace("\n", "\\n")) +
                " err=" + (result == null ? "" : result.Error.Replace("\r", "\\r").Replace("\n", "\\n")) +
                " progress=" + (result == null ? -1 : result.Progress.Count));
        }

        private static void TestProgressCallback()
        {
            string script = Path.Combine(root, "progress.ps1");
            WriteScript(script,
                "Write-Output 'SU-PROGRESS {\"event\":\"package_start\",\"packageId\":\"A.B\"}'" + Environment.NewLine +
                "Write-Output 'SU-PROGRESS {\"event\":\"package_done\",\"packageId\":\"A.B\"}'" + Environment.NewLine +
                "Write-Output 'SU-PROGRESS {\"event\":\"maintenance_complete\",\"processed\":1}'" + Environment.NewLine +
                "Write-Output 'tail-line'" + Environment.NewLine +
                "exit 0" + Environment.NewLine);
            string args = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\"";
            int callbacks = 0;
            CliResult result = ProcessRunner.RunUtf8(powershell, args, 20000, delegate(CliProgress p)
            {
                Interlocked.Increment(ref callbacks);
            });
            bool ok = result != null && result.Success && callbacks == 3 && result.Progress.Count == 3 &&
                result.Output.IndexOf("tail-line", StringComparison.Ordinal) >= 0 &&
                result.Output.IndexOf("SU-PROGRESS", StringComparison.Ordinal) < 0;
            Check(ok, "progress lines are parsed, callback is invoked and excluded from Output",
                "exit=" + (result == null ? "null" : result.ExitCode.ToString()) + " callbacks=" + callbacks +
                " progress=" + (result == null ? -1 : result.Progress.Count));
        }

        private static void TestBomAndFallback()
        {
            string script = Path.Combine(root, "raw-bytes.ps1");
            WriteScript(script,
                "$stdout = [Console]::OpenStandardOutput()" + Environment.NewLine +
                "$bom = [byte[]](0xEF, 0xBB, 0xBF)" + Environment.NewLine +
                "$text = [Text.Encoding]::UTF8.GetBytes('BOM:' + [char]0x4E2D + \"`n\")" + Environment.NewLine +
                "$stdout.Write($bom, 0, $bom.Length)" + Environment.NewLine +
                "$stdout.Write($text, 0, $text.Length)" + Environment.NewLine +
                "$legacy = New-Object byte[] 2" + Environment.NewLine +
                "$legacy[0] = 0xE9; $legacy[1] = 0x41" + Environment.NewLine +
                "$stdout.Write($legacy, 0, 2)" + Environment.NewLine +
                "$stdout.WriteByte(10)" + Environment.NewLine +
                "$stdout.Flush()" + Environment.NewLine +
                "exit 0" + Environment.NewLine);
            string args = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\"";
            CliResult result = ProcessRunner.Run(powershell, args, 20000);
            string expectedFirst = "BOM:" + (char)0x4E2D;
            string expectedLegacy = Encoding.Default.GetString(new byte[] { 0xE9, 0x41 });
            string[] lines = (result == null ? "" : result.Output).Replace("\r", "").Split(new char[] { '\n' }, StringSplitOptions.None);
            bool hasBomChar = result != null && result.Output.IndexOf('\uFEFF') >= 0;
            bool ok = result != null && result.ExitCode == 0 && !hasBomChar &&
                lines.Length >= 2 && lines[0] == expectedFirst && lines[1] == expectedLegacy;
            Check(ok, "UTF-8 BOM is stripped and invalid UTF-8 falls back to the legacy encoding",
                "exit=" + (result == null ? "null" : result.ExitCode.ToString()) +
                " lines=" + lines.Length + " first=" + (lines.Length > 0 ? lines[0] : "") +
                " second=" + (lines.Length > 1 ? lines[1] : "") + " bomChar=" + hasBomChar);
        }

        private static void TestTimeoutKillsProcessTree()
        {
            string pidFile = Path.Combine(root, "timeout-pids.txt");
            string script = Path.Combine(root, "timeout-tree.ps1");
            WriteScript(script,
                "$ps = Join-Path $PSHOME 'powershell.exe'" + Environment.NewLine +
                "$child = Start-Process -FilePath $ps -ArgumentList @('-NoLogo','-NoProfile','-NonInteractive','-Command','Start-Sleep -Seconds 120') -PassThru -WindowStyle Hidden" + Environment.NewLine +
                "[IO.File]::WriteAllText(" + PsQuote(pidFile) + ", ([string]$PID) + ';' + ([string]$child.Id), (New-Object Text.UTF8Encoding($false)))" + Environment.NewLine +
                "[Console]::Out.WriteLine('READY')" + Environment.NewLine +
                "[Console]::Out.Flush()" + Environment.NewLine +
                "Start-Sleep -Seconds 120" + Environment.NewLine);
            string args = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\"";
            Stopwatch watch = Stopwatch.StartNew();
            CliResult result = ProcessRunner.RunUtf8(powershell, args, 4000);
            watch.Stop();
            bool pidFileReady = File.Exists(pidFile);
            int mainPid = 0;
            int childPid = 0;
            if (pidFileReady)
            {
                string[] parts = File.ReadAllText(pidFile).Trim().Split(';');
                if (parts.Length >= 2)
                {
                    int.TryParse(parts[0], out mainPid);
                    int.TryParse(parts[1], out childPid);
                }
            }
            Thread.Sleep(250);
            bool mainGone = mainPid > 0 && !IsAlive(mainPid);
            bool childGone = childPid > 0 && !IsAlive(childPid);
            bool ok = result != null && result.TimedOut && result.ExitCode == 124 && pidFileReady &&
                mainGone && childGone && watch.ElapsedMilliseconds < 20000 &&
                result.Output.IndexOf("READY", StringComparison.Ordinal) >= 0;
            if (!ok && mainPid > 0 && IsAlive(mainPid)) { try { Process.GetProcessById(mainPid).Kill(); } catch { } }
            if (!ok && childPid > 0 && IsAlive(childPid)) { try { Process.GetProcessById(childPid).Kill(); } catch { } }
            Check(ok, "timeout kills the whole process tree and returns partial output",
                "timedOut=" + (result == null ? "null" : result.TimedOut.ToString()) +
                " exit=" + (result == null ? "null" : result.ExitCode.ToString()) +
                " elapsedMs=" + watch.ElapsedMilliseconds + " pids=" + mainPid + "," + childPid +
                " alive=" + IsAlive(mainPid) + "," + IsAlive(childPid) +
                " out=" + (result == null ? "" : result.Output.Replace("\r", "\\r").Replace("\n", "\\n")));
        }

        private static void TestConcurrentOutputAndPostTimeoutCallback()
        {
            string stress = Path.Combine(root, "stress.ps1");
            WriteScript(stress,
                "for ($i = 0; $i -lt 250; $i++) {" + Environment.NewLine +
                "  [Console]::Out.WriteLine('OUT-' + $i)" + Environment.NewLine +
                "  [Console]::Error.WriteLine('ERR-' + $i)" + Environment.NewLine +
                "}" + Environment.NewLine +
                "exit 0" + Environment.NewLine);
            string stressArgs = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + stress + "\"";
            CliResult result = ProcessRunner.Run(powershell, stressArgs, 30000);
            int outCount = CountLines(result == null ? "" : result.Output, "OUT-");
            int errCount = CountLines(result == null ? "" : result.Error, "ERR-");
            Check(result != null && result.ExitCode == 0 && outCount == 250 && errCount == 250,
                "concurrent stdout/stderr appends are complete and locked",
                "exit=" + (result == null ? "null" : result.ExitCode.ToString()) + " out=" + outCount + " err=" + errCount);

            string partial = Path.Combine(root, "partial-progress.ps1");
            WriteScript(partial,
                "Write-Output 'SU-PROGRESS {\"event\":\"package_start\",\"packageId\":\"Late.Callback\"}'" + Environment.NewLine +
                "Start-Sleep -Milliseconds 300" + Environment.NewLine +
                "Start-Sleep -Seconds 120" + Environment.NewLine);
            string partialArgs = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + partial + "\"";
            int callbacks = 0;
            CliResult timed = ProcessRunner.RunUtf8(powershell, partialArgs, 2500, delegate(CliProgress p)
            {
                Interlocked.Increment(ref callbacks);
            });
            int afterReturn = callbacks;
            Thread.Sleep(700);
            int afterWait = callbacks;
            Check(timed != null && timed.TimedOut && afterReturn == timed.Progress.Count && afterWait == afterReturn,
                "no callbacks arrive after timeout return or disposal",
                "timedOut=" + (timed == null ? "null" : timed.TimedOut.ToString()) +
                " progress=" + (timed == null ? -1 : timed.Progress.Count) +
                " afterReturn=" + afterReturn + " afterWait=" + afterWait);
        }

        private static void TestOrphanDisplayCheck()
        {
            int self = Process.GetCurrentProcess().Id;
            Dictionary<string, object> live = new Dictionary<string, object>();
            live["processId"] = self;
            live["packageId"] = "Test.App";
            live["detectedAtUtc"] = DateTime.UtcNow.ToString("o", System.Globalization.CultureInfo.InvariantCulture);
            bool liveOk = InvokeOrphanCheck(live);

            Dictionary<string, object> oldStart = new Dictionary<string, object>(live);
            oldStart["processStartTimeUtc"] = DateTime.UtcNow.AddDays(-1).ToString("o", System.Globalization.CultureInfo.InvariantCulture);
            bool reusedOk = !InvokeOrphanCheck(oldStart);

            Dictionary<string, object> matchStart = new Dictionary<string, object>(live);
            matchStart["processStartTimeUtc"] = Process.GetCurrentProcess().StartTime.ToUniversalTime().ToString("o", System.Globalization.CultureInfo.InvariantCulture);
            bool matchOk = InvokeOrphanCheck(matchStart);

            int deadPid;
            using (Process quick = Process.Start(new ProcessStartInfo("cmd.exe", "/c exit 0") { UseShellExecute = false, CreateNoWindow = true }))
            {
                quick.WaitForExit(5000);
                deadPid = quick.Id;
            }
            Dictionary<string, object> dead = new Dictionary<string, object>();
            dead["processId"] = deadPid;
            dead["packageId"] = "Dead.App";
            bool deadOk = deadPid > 0 && !InvokeOrphanCheck(dead);

            bool nullOk = !InvokeOrphanCheck(null);
            Check(liveOk && reusedOk && matchOk && deadOk && nullOk,
                "orphan process display checks liveness and PID identity",
                "live=" + liveOk + " reused=" + reusedOk + " match=" + matchOk + " dead=" + deadOk + " null=" + nullOk);
        }

        [STAThread]
        private static int Main(string[] args)
        {
            root = args[0];
            string loggingPath = args[1];
            powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
            AppEnvironment.Configure(new string[] { "--test-root", root, "--test-task", "SilentUpdate-ProcessRunner-Test" });
            try
            {
                TestNormalUtf8AndProgress(loggingPath);
                TestProgressCallback();
                TestBomAndFallback();
                TestTimeoutKillsProcessTree();
                TestConcurrentOutputAndPostTimeoutCallback();
                TestOrphanDisplayCheck();
            }
            catch (Exception ex)
            {
                failures++;
                Console.WriteLine("FAIL harness exception: " + ex);
            }
            Console.WriteLine("process-runner checks failures=" + failures);
            return failures == 0 ? 0 : 1;
        }
    }
}
'@

    $loggingPath = Join-Path $projectRoot 'src\SilentUpdate\Private\Logging.ps1'
    $sources = @(Get-ChildItem -LiteralPath $trayDir -Filter '*.cs' -File |
        Where-Object { $_.Name -ne 'Program.cs' -and $_.Name -ne 'SelfTest.cs' } |
        Sort-Object Name | ForEach-Object { $_.FullName })
    $sources += $harnessPath
    $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $csc -PathType Leaf)) {
        $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
    }
    if (-not (Test-Path -LiteralPath $csc -PathType Leaf)) { throw 'Framework csc.exe was not found.' }
    $frameworkDir = Split-Path -Parent $csc
    $exePath = Join-Path $tempRoot 'ProcessRunnerHarness.exe'
    $compilerArgs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($arg in @('/nologo', '/codepage:65001', '/target:exe', '/platform:anycpu', '/main:SilentUpdateTray.ProcessRunnerHarness',
            "/win32manifest:$(Join-Path $trayDir 'app.manifest')", "/out:$exePath")) {
        $compilerArgs.Add($arg)
    }
    foreach ($ref in @('mscorlib.dll', 'System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll',
            'System.Web.Extensions.dll', 'System.IO.Compression.dll', 'System.IO.Compression.FileSystem.dll')) {
        $compilerArgs.Add("/reference:$(Join-Path $frameworkDir $ref)")
    }
    foreach ($source in $sources) { $compilerArgs.Add($source) }
    $compileOutput = @(& $csc @compilerArgs 2>&1 | ForEach-Object { [string]$_ })
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        throw ("ProcessRunner harness compilation failed:`n" + ($compileOutput -join "`n"))
    }

    & $exePath $tempRoot $loggingPath
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        Write-Host "ProcessRunner regression failed with exit code $exitCode."
        exit $exitCode
    }
    Write-Host 'All ProcessRunner regression checks passed.'
    exit 0
}
finally {
    if (-not $KeepTemporary -and (Test-Path -LiteralPath $tempRoot)) {
        $resolved = [IO.Path]::GetFullPath($tempRoot)
        $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        if ($resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
