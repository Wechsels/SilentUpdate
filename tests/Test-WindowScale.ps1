[CmdletBinding()]
param(
    [string]$ReportPath = '',
    [switch]$KeepTemporary
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$projectRoot = Split-Path -Parent $PSScriptRoot
$trayDir = Join-Path $projectRoot 'app\SilentUpdate.Tray'
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('SilentUpdateWindowScale-' + [Guid]::NewGuid().ToString('N'))
$utf8 = New-Object Text.UTF8Encoding($false)

function Write-Utf8 {
    param([string]$Path, [string]$Text)
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { [void](New-Item -ItemType Directory -Path $directory -Force) }
    [IO.File]::WriteAllText($Path, $Text, $utf8)
}

try {
    $isolated = Join-Path $tempRoot 'isolated'
    $runtime = Join-Path $isolated 'LocalAppData\SilentUpdate'
    $scripts = Join-Path $runtime 'scripts'
    [void](New-Item -ItemType Directory -Path $tempRoot, $runtime, $scripts, (Join-Path $runtime 'logs'), (Join-Path $runtime 'resources') -Force)

    $assemblyInfo = Get-Content -Raw -Encoding UTF8 (Join-Path $trayDir 'AssemblyInfo.cs')
    $versionMatch = [regex]::Match($assemblyInfo, 'AssemblyVersion\("(\d+)\.(\d+)\.(\d+)')
    if (-not $versionMatch.Success) { throw 'AssemblyVersion was not found in AssemblyInfo.cs.' }
    $appVersion = $versionMatch.Groups[1].Value + '.' + $versionMatch.Groups[2].Value + '.' + $versionMatch.Groups[3].Value
    $testTask = 'SilentUpdate-WindowScale-' + $PID + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    Write-Utf8 (Join-Path $runtime 'install.json') ('{"product":"SilentUpdate","version":"' + $appVersion + '","taskName":"' + $testTask + '"}')
    Write-Utf8 (Join-Path $runtime 'config.json') '{"elevation":{"enabled":false},"schedule":{"window":{"enabled":false,"start":"00:00","end":"06:00","days":[1,2,3,4,5,6,0]}}}'
    Write-Utf8 (Join-Path $runtime 'state.json') '{"schemaVersion":1,"phase":"idle","lastPauseReasons":[],"queue":[]}'
    Write-Utf8 (Join-Path $runtime 'control.json') '{}'
    Write-Utf8 (Join-Path $runtime 'history.json') '{"schemaVersion":1,"entries":[]}'
    Write-Utf8 (Join-Path $runtime 'resources\messages.json') '{}'
    Write-Utf8 (Join-Path $runtime 'tray.json') '{"autoStart":false,"hideTray":false}'
    Write-Utf8 (Join-Path $scripts 'silentupdate.ps1') 'exit 0'
    Write-Utf8 (Join-Path $scripts 'set-monitor.ps1') 'exit 0'

    $harnessPath = Join-Path $tempRoot 'WindowScaleRegressionHarness.cs'
    Write-Utf8 $harnessPath @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    internal static class WindowScaleRegressionHarness
    {
        private sealed class StageResult
        {
            public string Stage = "";
            public float Scale;
            public string Client = "";
            public int FontsChecked;
            public int InvalidFonts;
            public int PaintedLabels;
            public int PaintedButtons;
            public int PaintFailures;
            public int ThreadExceptions;
            public List<string> Errors = new List<string>();
        }

        private static readonly List<Exception> Unhandled = new List<Exception>();
        private static readonly List<StageResult> Results = new List<StageResult>();

        private static object Field(object target, string name)
        {
            return target.GetType().GetField(name, BindingFlags.Instance | BindingFlags.NonPublic).GetValue(target);
        }

        private static void SetField(object target, string name, object value)
        {
            target.GetType().GetField(name, BindingFlags.Instance | BindingFlags.NonPublic).SetValue(target, value);
        }

        private static void Call(object target, string name)
        {
            target.GetType().GetMethod(name, BindingFlags.Instance | BindingFlags.NonPublic).Invoke(target, null);
        }

        private static void Pump(int milliseconds)
        {
            Stopwatch watch = Stopwatch.StartNew();
            while (watch.ElapsedMilliseconds < milliseconds)
            {
                Application.DoEvents();
                Thread.Sleep(15);
            }
            Application.DoEvents();
        }

        private static void CollectControls(Control parent, List<Control> output)
        {
            foreach (Control child in parent.Controls)
            {
                output.Add(child);
                if (child.HasChildren) CollectControls(child, output);
            }
        }

        private static void CheckFont(Font font, string owner, StageResult result, Graphics graphics)
        {
            if (font == null) return;
            result.FontsChecked++;
            try
            {
                float height = font.GetHeight(graphics);
                if (height <= 0 || float.IsNaN(height) || float.IsInfinity(height)) throw new ArgumentException("non-positive font height");
                float size = font.SizeInPoints;
                if (size <= 0 || float.IsNaN(size) || float.IsInfinity(size)) throw new ArgumentException("non-positive font size");
                TextRenderer.MeasureText("Ag", font);
            }
            catch (Exception ex)
            {
                result.InvalidFonts++;
                if (result.Errors.Count < 6) result.Errors.Add(owner + " font: " + ex.GetType().Name + ": " + ex.Message);
            }
        }

        private static void InvokePaint(Control control, string owner, StageResult result)
        {
            MethodInfo method = control.GetType().GetMethod("OnPaint", BindingFlags.Instance | BindingFlags.NonPublic);
            if (method == null) return;
            int width = Math.Max(8, Math.Min(1200, control.Width));
            int height = Math.Max(8, Math.Min(200, control.Height));
            try
            {
                using (Bitmap bitmap = new Bitmap(width, height, System.Drawing.Imaging.PixelFormat.Format24bppRgb))
                using (Graphics graphics = Graphics.FromImage(bitmap))
                {
                    PaintEventArgs args = new PaintEventArgs(graphics, new Rectangle(0, 0, width, height));
                    method.Invoke(control, new object[] { args });
                }
            }
            catch (Exception ex)
            {
                Exception inner = ex;
                while (inner is TargetInvocationException && inner.InnerException != null) inner = inner.InnerException;
                result.PaintFailures++;
                if (result.Errors.Count < 6) result.Errors.Add(owner + " paint: " + inner.GetType().Name + ": " + inner.Message);
            }
        }

        private static StageResult ValidateStage(string stage, SettingsForm form)
        {
            StageResult result = new StageResult();
            result.Stage = stage;
            result.Scale = Theme.Scale;
            result.Client = form.ClientSize.Width + "x" + form.ClientSize.Height;
            int beforeExceptions = Unhandled.Count;
            form.Refresh();
            Application.DoEvents();
            List<Control> controls = new List<Control>();
            CollectControls(form, controls);
            using (Graphics graphics = Graphics.FromImage(new Bitmap(8, 8)))
            {
                foreach (Control control in controls)
                {
                    if (control.IsDisposed) continue;
                    string owner = control.GetType().Name + ":" + (control.Name ?? "");
                    CheckFont(control.Font, owner, result, graphics);
                    if (control is DataGridView)
                    {
                        DataGridView grid = (DataGridView)control;
                        CheckFont(grid.ColumnHeadersDefaultCellStyle == null ? null : grid.ColumnHeadersDefaultCellStyle.Font, owner + ".header", result, graphics);
                        CheckFont(grid.DefaultCellStyle == null ? null : grid.DefaultCellStyle.Font, owner + ".cell", result, graphics);
                        CheckFont(grid.AlternatingRowsDefaultCellStyle == null ? null : grid.AlternatingRowsDefaultCellStyle.Font, owner + ".alt", result, graphics);
                        foreach (DataGridViewRow row in grid.Rows)
                        {
                            if (row == null || row.IsNewRow) continue;
                            CheckFont(row.InheritedStyle == null ? null : row.InheritedStyle.Font, owner + ".row", result, graphics);
                        }
                    }
                    Label label = control as Label;
                    if (label != null && !string.IsNullOrEmpty(label.Text))
                    {
                        result.PaintedLabels++;
                        InvokePaint(label, owner, result);
                    }
                    CommandButton button = control as CommandButton;
                    if (button != null)
                    {
                        result.PaintedButtons++;
                        InvokePaint(button, owner, result);
                    }
                }
            }
            Pump(80);
            result.ThreadExceptions = Unhandled.Count - beforeExceptions;
            foreach (Exception ex in Unhandled.GetRange(beforeExceptions, result.ThreadExceptions))
            {
                if (result.Errors.Count < 6) result.Errors.Add("thread: " + ex.GetType().Name + ": " + ex.Message);
            }
            Results.Add(result);
            bool ok = result.InvalidFonts == 0 && result.PaintFailures == 0 && result.ThreadExceptions == 0 && result.FontsChecked > 0;
            Console.WriteLine((ok ? "PASS " : "FAIL ") + stage + " scale=" + result.Scale.ToString("F6", System.Globalization.CultureInfo.InvariantCulture) +
                " client=" + result.Client + " fonts=" + result.FontsChecked + " invalid=" + result.InvalidFonts +
                " labels=" + result.PaintedLabels + " buttons=" + result.PaintedButtons +
                " paintFailures=" + result.PaintFailures + " threadExceptions=" + result.ThreadExceptions);
            foreach (string error in result.Errors) Console.WriteLine("  " + error);
            return result;
        }

        [STAThread]
        private static int Main(string[] args)
        {
            string root = args[0];
            string testTask = args[1];
            string reportPath = args.Length > 2 ? args[2] : "";
            AppEnvironment.Configure(new string[] { "--test-root", root, "--test-task", testTask });
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            Application.ThreadException += delegate(object sender, ThreadExceptionEventArgs e) { Unhandled.Add(e.Exception); };
            AppDomain.CurrentDomain.UnhandledException += delegate(object sender, UnhandledExceptionEventArgs e)
            {
                Exception ex = e.ExceptionObject as Exception;
                if (ex != null) Unhandled.Add(ex);
            };

            SettingsForm form = null;
            bool baselineOk = false;
            try
            {
                TraySettings settings = new TraySettings { AutoStart = false, HideTray = false };
                form = new SettingsForm(new BackendService(), null, settings, 96);
                // Force the documented 100% DPI, 1080x704 baseline even on a larger/high-DPI host screen.
                SetField(form, "activeDpiScale", 1f);
                SetField(form, "restingScale", 1f);
                SetField(form, "appliedScale", 1f);
                Theme.SetDpiScale(1f);
                Theme.SetWindowScale(1f);
                Call(form, "UpdateMinimumSizeForScale");
                Call(form, "ApplyLogicalLayout");
                form.StartPosition = FormStartPosition.Manual;
                form.Location = new Point(0, 0);
                form.Show();
                form.ClientSize = new Size(1080, 704);
                Pump(260);

                StageResult baseline = ValidateStage("baseline-100pct-1080x704", form);
                baselineOk = Math.Abs(Theme.Scale - 1f) < 0.003f && form.ClientSize.Width == 1080 && form.ClientSize.Height == 704 &&
                    baseline.InvalidFonts == 0 && baseline.PaintFailures == 0 && baseline.ThreadExceptions == 0;
                if (!baselineOk)
                {
                    if (Math.Abs(Theme.Scale - 1f) >= 0.003f) baseline.Errors.Add("baseline scale expected 1.0, got " + Theme.Scale);
                    if (form.ClientSize.Width != 1080 || form.ClientSize.Height != 704) baseline.Errors.Add("baseline client expected 1080x704, got " + form.ClientSize);
                    Console.WriteLine("FAIL baseline precondition");
                }

                form.ClientSize = new Size(1100, 760);
                Pump(280);
                StageResult grown = ValidateStage("micro-resize-1100x760", form);
                if (Math.Abs(grown.Scale - (1100f / 1080f)) > 0.004f)
                    Console.WriteLine("FAIL micro-resize expected fit scale " + (1100f / 1080f).ToString("F6", System.Globalization.CultureInfo.InvariantCulture) + " got " + grown.Scale.ToString("F6", System.Globalization.CultureInfo.InvariantCulture));

                form.ClientSize = new Size(1080, 704);
                Pump(300);
                StageResult reverted = ValidateStage("revert-1080x704", form);
                if (Math.Abs(reverted.Scale - 1f) > 0.004f) Console.WriteLine("FAIL revert expected scale 1.0 got " + reverted.Scale);

                form.WindowState = FormWindowState.Maximized;
                Pump(320);
                StageResult maximized = ValidateStage("maximize", form);
                if (form.WindowState != FormWindowState.Maximized) Console.WriteLine("FAIL maximize window state did not apply");

                form.WindowState = FormWindowState.Normal;
                form.ClientSize = new Size(1080, 704);
                Pump(300);
                ValidateStage("restore-1080x704", form);
            }
            catch (Exception ex)
            {
                Console.WriteLine("FAIL harness exception: " + ex);
                return 1;
            }
            finally
            {
                try { if (form != null && !form.IsDisposed) { form.Close(); form.Dispose(); } } catch { }
            }

            bool ok = baselineOk && Unhandled.Count == 0;
            foreach (StageResult result in Results)
            {
                if (result.InvalidFonts != 0 || result.PaintFailures != 0 || result.ThreadExceptions != 0) ok = false;
            }
            if (!string.IsNullOrEmpty(reportPath))
            {
                try
                {
                    Dictionary<string, object> report = new Dictionary<string, object>();
                    report["ok"] = ok;
                    report["dpi"] = 96;
                    report["baselineScale"] = 1f;
                    report["stages"] = Results;
                    report["unhandled"] = Unhandled.Count;
                    File.WriteAllText(reportPath, new JavaScriptSerializer().Serialize(report), new System.Text.UTF8Encoding(false));
                }
                catch (Exception ex) { Console.WriteLine("WARN report write failed: " + ex.Message); }
            }
            Console.WriteLine("window-scale checks=" + Results.Count + " failures=" + (ok ? 0 : 1));
            return ok ? 0 : 1;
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
    $exePath = Join-Path $tempRoot 'WindowScaleRegressionHarness.exe'
    $compilerArgs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($arg in @('/nologo', '/codepage:65001', '/target:exe', '/platform:anycpu', '/main:SilentUpdateTray.WindowScaleRegressionHarness',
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
        throw ("Window scale regression harness compilation failed:`n" + ($compileOutput -join "`n"))
    }

    $tempReport = Join-Path $tempRoot 'window-scale-report.json'
    & $exePath $isolated $testTask $tempReport
    $exitCode = $LASTEXITCODE
    if (-not [string]::IsNullOrWhiteSpace($ReportPath) -and (Test-Path -LiteralPath $tempReport)) {
        $reportDirectory = Split-Path -Parent ([IO.Path]::GetFullPath($ReportPath))
        if (-not (Test-Path -LiteralPath $reportDirectory)) { [void](New-Item -ItemType Directory -Path $reportDirectory -Force) }
        Copy-Item -LiteralPath $tempReport -Destination $ReportPath -Force
    }
    if ($exitCode -ne 0) {
        Write-Host "Window scale regression failed with exit code $exitCode."
        exit $exitCode
    }
    Write-Host 'All window scale regression checks passed.'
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
