[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$projectRoot = Split-Path -Parent $PSScriptRoot
$trayDir = Join-Path $projectRoot 'app\SilentUpdate.Tray'

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('SilentUpdateTrayLifecycle-' + [Guid]::NewGuid().ToString('N'))
$utf8 = New-Object Text.UTF8Encoding($false)
function Write-Utf8 {
    param([string]$Path, [string]$Text)
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { [void](New-Item -ItemType Directory -Path $directory -Force) }
    [IO.File]::WriteAllText($Path, $Text, $utf8)
}

try {
    $src = Join-Path $tempRoot 'src'
    $isolated = Join-Path $tempRoot 'isolated'
    $runtime = Join-Path $isolated 'LocalAppData\SilentUpdate'
    $scripts = Join-Path $runtime 'scripts'
    [void](New-Item -ItemType Directory -Path $src, $runtime, $scripts, (Join-Path $runtime 'logs'), (Join-Path $runtime 'resources') -Force)

    $assemblyInfo = Get-Content -Raw -Encoding UTF8 (Join-Path $trayDir 'AssemblyInfo.cs')
    $versionMatch = [regex]::Match($assemblyInfo, 'AssemblyVersion\("(\d+)\.(\d+)\.(\d+)')
    if (-not $versionMatch.Success) { throw 'AssemblyVersion was not found in AssemblyInfo.cs.' }
    $appVersion = $versionMatch.Groups[1].Value + '.' + $versionMatch.Groups[2].Value + '.' + $versionMatch.Groups[3].Value

    $testTask = 'SilentUpdate-TrayLifecycle-' + $PID + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    Write-Utf8 (Join-Path $runtime 'install.json') ('{"product":"SilentUpdate","version":"' + $appVersion + '","taskName":"' + $testTask + '"}')
    Write-Utf8 (Join-Path $runtime 'config.json') '{"elevation":{"enabled":false},"schedule":{"window":{"enabled":false,"start":"00:00","end":"06:00","days":[1,2,3,4,5,6,0]}}}'
    Write-Utf8 (Join-Path $runtime 'state.json') '{"phase":"idle","lastPauseReasons":[]}'
    Write-Utf8 (Join-Path $runtime 'control.json') '{}'
    Write-Utf8 (Join-Path $runtime 'resources\messages.json') '{}'
    Write-Utf8 (Join-Path $runtime 'tray.json') '{"autoStart":false,"hideTray":false}'
    Write-Utf8 (Join-Path $scripts 'silentupdate.ps1') @'
$log = Join-Path $PSScriptRoot '..\invoked.txt'
Add-Content -Path $log -Value ($args -join ' ')
if (($args -join ' ') -like 'check --json*') {
    Start-Sleep -Milliseconds 500
    Write-Output '{"DiscoverySucceeded":true,"All":[]}'
}
exit 0
'@
    Write-Utf8 (Join-Path $scripts 'set-monitor.ps1') @'
$log = Join-Path $PSScriptRoot '..\invoked.txt'
Add-Content -Path $log -Value ('set-monitor ' + ($args -join ' '))
exit 0
'@

    $harnessPath = Join-Path $tempRoot 'TrayLifecycleHarness.cs'
    Write-Utf8 $harnessPath @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Threading;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    internal static class TrayLifecycleHarness
    {
        private static int checks;
        private static readonly List<string> failures = new List<string>();
        private static readonly List<Exception> unhandled = new List<Exception>();

        private static void Check(bool ok, string name)
        {
            checks++;
            Console.WriteLine((ok ? "PASS " : "FAIL ") + name);
            if (!ok) failures.Add(name);
        }

        private static object Field(object target, string name)
        {
            return target.GetType().GetField(name, BindingFlags.Instance | BindingFlags.NonPublic).GetValue(target);
        }

        private static void Call(object target, string name)
        {
            target.GetType().GetMethod(name, BindingFlags.Instance | BindingFlags.NonPublic).Invoke(target, null);
        }

        private static void Click(ToolStripItem item)
        {
            typeof(ToolStripItem).GetMethod("OnClick", BindingFlags.Instance | BindingFlags.NonPublic).Invoke(item, new object[] { EventArgs.Empty });
        }

        private static void Pump(int ms)
        {
            Stopwatch watch = Stopwatch.StartNew();
            while (watch.ElapsedMilliseconds < ms) { Application.DoEvents(); Thread.Sleep(15); }
        }

        private static bool Until(Func<bool> condition, int timeoutMs)
        {
            Stopwatch watch = Stopwatch.StartNew();
            while (watch.ElapsedMilliseconds < timeoutMs)
            {
                Application.DoEvents();
                if (condition()) return true;
                Thread.Sleep(20);
            }
            return condition();
        }

        private static ToolStripMenuItem Find(ContextMenuStrip menu, string prefix)
        {
            foreach (ToolStripItem item in menu.Items)
            {
                ToolStripMenuItem entry = item as ToolStripMenuItem;
                if (entry != null && entry.Text != null && entry.Text.StartsWith(prefix)) return entry;
            }
            return null;
        }

        [STAThread]
        private static int Main(string[] args)
        {
            string root = args[0];
            string testTask = args[1];
            AppEnvironment.Configure(new string[] { "--tray", "--test-root", root, "--test-task", testTask });
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.ThreadException += delegate(object sender, ThreadExceptionEventArgs e) { unhandled.Add(e.Exception); };
            TrayApplicationContext context = null;
            try
            {
                TraySettings settings = new TraySettings { AutoStart = false, HideTray = false };
                context = new TrayApplicationContext(new BackendService(), settings, false);
                Check(Until(delegate { return (bool)Field(context, "bootstrapDone"); }, 30000) && (bool)Field(context, "bootstrapOk"),
                    "bootstrap ok in isolated test root");
                Pump(200);

                ContextMenuStrip menu = (ContextMenuStrip)Field(context, "menu");
                ToolStripMenuItem statusItem = (ToolStripMenuItem)Field(context, "statusItem");
                ToolStripMenuItem checkItem = (ToolStripMenuItem)Field(context, "checkItem");
                ToolStripMenuItem updateItem = (ToolStripMenuItem)Field(context, "updateItem");
                ToolStripMenuItem pauseItem = (ToolStripMenuItem)Field(context, "pauseItem");
                ToolStripMenuItem autoStartItem = (ToolStripMenuItem)Field(context, "autoStartItem");
                ToolStripMenuItem openItem = Find(menu, "打开设置");
                ToolStripMenuItem exitItem = Find(menu, "退出托盘程序");
                Check(menu.Renderer != null && menu.Renderer.GetType().Name == "ThemeMenuRenderer" && menu.BackColor == Theme.Surface,
                    "tray menu uses Theme.StyleMenu");
                Check(openItem != null && exitItem != null && exitItem.Enabled, "open and exit entries are present");

                string runtimePath = Path.Combine(root, "LocalAppData", "SilentUpdate");
                string markerPath = Path.Combine(runtimePath, "monitor.suspended");
                System.Text.UTF8Encoding utf8NoBom = new System.Text.UTF8Encoding(false);
                File.WriteAllText(markerPath, "2026-01-01T00:00:00.0000000Z", utf8NoBom);
                File.SetLastWriteTimeUtc(markerPath, DateTime.UtcNow.AddHours(-200));
                TrayApplicationContext.SuspendMarkerInfo legacyExpired = TrayApplicationContext.ReadSuspendMarker(runtimePath);
                Check(legacyExpired.Exists && legacyExpired.Expired && !legacyExpired.Suspended,
                    "legacy suspend marker expires after the default window");
                File.WriteAllText(markerPath, "", utf8NoBom);
                TrayApplicationContext.SuspendMarkerInfo legacyActive = TrayApplicationContext.ReadSuspendMarker(runtimePath);
                Check(legacyActive.Exists && legacyActive.Suspended && !legacyActive.Expired,
                    "legacy zero-byte suspend marker is recognized as active");
                string activeMarker = "format=1\r\nsuspendedAtUtc=" + DateTime.UtcNow.ToString("o") + "\r\nexpiresAtUtc=" +
                    DateTime.UtcNow.AddHours(2).ToString("o") + "\r\nmaxHours=2\r\n";
                File.WriteAllText(markerPath, activeMarker, utf8NoBom);
                TrayApplicationContext.SuspendMarkerInfo formatted = TrayApplicationContext.ReadSuspendMarker(runtimePath);
                Check(formatted.Exists && formatted.Suspended && !formatted.Expired && formatted.MaxHours == 2,
                    "formatted suspend marker is parsed with expiry");
                File.WriteAllText(markerPath, "format=1\r\nsuspendedAtUtc=" + DateTime.UtcNow.AddDays(-3).ToString("o") +
                    "\r\nexpiresAtUtc=" + DateTime.UtcNow.AddDays(-1).ToString("o") + "\r\nmaxHours=48\r\n", utf8NoBom);
                TrayApplicationContext.SuspendMarkerInfo formattedExpired = TrayApplicationContext.ReadSuspendMarker(runtimePath);
                Check(formattedExpired.Exists && formattedExpired.Expired && !formattedExpired.Suspended,
                    "expired formatted suspend marker is treated as resumed");
                File.WriteAllText(markerPath, activeMarker, utf8NoBom);
                BindingFlags privateInstance = BindingFlags.Instance | BindingFlags.NonPublic;
                typeof(TrayApplicationContext).GetField("nextSuspendHealthCheckUtc", privateInstance).SetValue(context, DateTime.MinValue);
                typeof(TrayApplicationContext).GetField("nextTaskHealthCheckUtc", privateInstance).SetValue(context, DateTime.MinValue);
                Call(context, "MaybeScheduleSuspendHealthCheck");
                bool healthShown = Until(delegate { return ((string)Field(context, "suspendHealthDetail")).Length > 0; }, 15000);
                string healthDetail = (string)Field(context, "suspendHealthDetail");
                Check(healthShown && healthDetail.Contains("暂停") && healthDetail.Contains("计划任务"),
                    "suspend health patrol surfaces paused backend and task state");
                NotifyIcon trayIcon = (NotifyIcon)Field(context, "notifyIcon");
                Check(trayIcon.Text.Contains("暂停"), "tray text reflects suspended backend");
                File.Delete(markerPath);
                typeof(TrayApplicationContext).GetField("nextSuspendHealthCheckUtc", privateInstance).SetValue(context, DateTime.MinValue);
                Call(context, "MaybeScheduleSuspendHealthCheck");
                bool healthCleared = Until(delegate { return ((string)Field(context, "suspendHealthDetail")).Length == 0; }, 15000);
                Check(healthCleared && !trayIcon.Text.Contains("暂停"),
                    "suspend health patrol clears after marker removal");

                context.ShowSettings();
                Pump(200);
                SettingsForm first = (SettingsForm)Field(context, "form");
                Check(first != null && first.Visible && !first.IsDisposed, "settings form shown");
                first.Dispose();
                Check(first.IsDisposed, "settings form disposed to reproduce tray-error scenario");
                Thread showThread = new Thread(delegate() { context.ShowSettings(); });
                showThread.IsBackground = true;
                showThread.Start();
                showThread.Join(5000);
                Pump(350);
                SettingsForm second = (SettingsForm)Field(context, "form");
                Check(second != null && !ReferenceEquals(first, second) && !second.IsDisposed && second.Visible && !second.CommandBusy,
                    "ShowSettings recreates disposed form from background callback");

                second.Close();
                Pump(150);
                Check(!second.Visible && !second.IsDisposed, "user close hides live form without disposing");
                Thread[] callers = new Thread[3];
                for (int i = 0; i < callers.Length; i++)
                {
                    callers[i] = new Thread(delegate() { context.ShowSettings(); });
                    callers[i].IsBackground = true;
                    callers[i].Start();
                }
                foreach (Thread caller in callers) caller.Join(5000);
                Pump(400);
                Check(second.Visible && ReferenceEquals(second, Field(context, "form")), "repeated background show reuses live form");

                Click(checkItem);
                Check(second.CommandBusy, "CommandBusy reflects running tray check command");
                Call(context, "UpdateMenuState");
                Check(!checkItem.Enabled && !updateItem.Enabled && !pauseItem.Enabled && !autoStartItem.Enabled &&
                    statusItem.Text.Contains("正在执行命令") && openItem.Enabled && exitItem.Enabled,
                    "CommandBusy disables commands, keeps open/exit, and shows hint");
                Check(Until(delegate { return !second.CommandBusy; }, 30000), "tray check command completes");
                Call(context, "UpdateMenuState");
                Check(checkItem.Enabled && updateItem.Enabled && pauseItem.Enabled && autoStartItem.Enabled && !statusItem.Text.Contains("正在执行命令"),
                    "tray menu restored after command completes");

                context.ExitApplication();
                Pump(200);
                Check((bool)Field(context, "exiting") && Field(context, "form") == null && menu.IsDisposed,
                    "exit disposes form/menu and marks exiting");
                bool callbackRan = false;
                try
                {
                    context.ExitApplication();
                    context.ShowSettings();
                    context.PostToUi(delegate { callbackRan = true; });
                    Thread background = new Thread(delegate()
                    {
                        context.ShowSettings();
                        context.PostToUi(delegate { callbackRan = true; });
                        context.ExitApplication();
                    });
                    background.IsBackground = true;
                    background.Start();
                    background.Join(3000);
                    Pump(200);
                    Theme.RefreshSystemTheme();
                    Pump(100);
                }
                catch (Exception ex) { failures.Add("post-exit call threw " + ex.GetType().Name); }
                Check(!callbackRan && unhandled.Count == 0, "post-exit callbacks ignored without exceptions");
                string settingsDir = AppEnvironment.SettingsDirectory;
                string trayLogPath = Path.Combine(settingsDir, "tray.log");
                string trayLog = File.Exists(trayLogPath) ? File.ReadAllText(trayLogPath) : "";
                Check(!File.Exists(Path.Combine(settingsDir, "tray-error.log")) &&
                    !trayLog.Contains(" failed: ") && !trayLog.Contains("ObjectDisposedException"),
                    "no tray-error.log and no handled/disposed failures logged");
            }
            catch (Exception ex)
            {
                failures.Add("harness exception: " + ex);
                Console.WriteLine("FAIL harness exception: " + ex);
            }
            finally
            {
                try { if (context != null && !(bool)Field(context, "exiting")) context.ExitApplication(); } catch { }
            }
            Console.WriteLine("checks=" + checks + " failures=" + failures.Count);
            foreach (string failure in failures) Console.WriteLine("FAILED: " + failure);
            foreach (Exception ex in unhandled) Console.WriteLine("UNHANDLED: " + ex);
            return failures.Count == 0 ? 0 : 1;
        }
    }
}
'@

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
    $exePath = Join-Path $tempRoot 'TrayLifecycleHarness.exe'
    $compilerArgs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($arg in @('/nologo', '/codepage:65001', '/target:exe', '/platform:anycpu', '/main:SilentUpdateTray.TrayLifecycleHarness',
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
        throw ("Tray lifecycle harness compilation failed:`n" + ($compileOutput -join "`n"))
    }

    & $exePath $isolated $testTask
    if ($LASTEXITCODE -ne 0) { throw "Tray lifecycle regression failed with exit code $LASTEXITCODE." }
    Write-Host 'All tray lifecycle regression checks passed.'
    exit 0
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolved = [IO.Path]::GetFullPath($tempRoot)
        $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        if ($resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
