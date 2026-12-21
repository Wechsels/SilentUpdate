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
    Write-Utf8 (Join-Path $scripts 'silentupdate.ps1') @'
if (($args -join ' ') -like '*config*--json*') {
    Write-Output '{"safety":{"cpu":{"thresholdPercent":55.125},"network":{"probeUrls":["https://example.test/a"]}},"winget":{"sources":["winget","msstore"]}}'
}
exit 0
'@
    Write-Utf8 (Join-Path $scripts 'set-monitor.ps1') 'exit 0'

    $harnessPath = Join-Path $tempRoot 'WindowScaleRegressionHarness.cs'
    Write-Utf8 $harnessPath @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Text;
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

        private static object FieldValue(SettingsForm form, string key)
        {
            object fields = Field(form, "fields");
            System.Collections.IDictionary dict = fields as System.Collections.IDictionary;
            if (dict == null) return null;
            object entry = dict[key];
            if (entry == null) return null;
            Func<object> getter = (Func<object>)entry.GetType().GetField("Value").GetValue(entry);
            return getter();
        }

        private static bool CheckSettingsDisplay(SettingsForm form, string root)
        {
            bool ok = true;
            form.ReloadForAutomation();
            Application.DoEvents();
            decimal cpu = Convert.ToDecimal(FieldValue(form, "safety.cpu.thresholdPercent"));
            if (cpu != 55.125m) { ok = false; Console.WriteLine("  defaults cpu expected effective 55.125, got " + cpu); }
            decimal disk = Convert.ToDecimal(FieldValue(form, "safety.disk.thresholdPercent"));
            if (disk != 80m) { ok = false; Console.WriteLine("  defaults disk expected fallback 80, got " + disk); }
            string sources = string.Join(",", (string[])FieldValue(form, "winget.sources"));
            if (sources != "winget,msstore") { ok = false; Console.WriteLine("  defaults sources expected effective winget,msstore, got " + sources); }
            string probe = string.Join(",", (string[])FieldValue(form, "safety.network.probeUrls"));
            if (probe != "https://example.test/a") { ok = false; Console.WriteLine("  defaults probeUrls expected effective URL, got " + probe); }
            string compute = string.Join(",", (string[])FieldValue(form, "safety.compute.processNames"));
            if (compute.IndexOf("vasp", StringComparison.Ordinal) < 0) { ok = false; Console.WriteLine("  defaults compute expected fallback vasp, got " + compute); }
            Console.WriteLine((ok ? "PASS" : "FAIL") + " editor defaults match effective config and fallback values");

            bool orphanOk = true;
            string statePath = Path.Combine(root, "LocalAppData", "SilentUpdate", "state.json");
            string originalState = File.ReadAllText(statePath);
            try
            {
                File.WriteAllText(statePath, "{\"schemaVersion\":1,\"phase\":\"idle\",\"lastPauseReasons\":[],\"queue\":[],\"orphanProcess\":{\"packageId\":\"Old.App\",\"processId\":2147483000,\"detectedAtUtc\":\"2020-01-01T00:00:00Z\"}}", new UTF8Encoding(false));
                Call(form, "ReadStatus");
                Label phase = (Label)Field(form, "phase");
                if (phase.Text != "\u5B89\u88C5\u7A0B\u5E8F\u5DF2\u7ED3\u675F")
                {
                    orphanOk = false;
                    Console.WriteLine("  stale orphan expected ended status, got " + phase.Text);
                }
                int self = Process.GetCurrentProcess().Id;
                string live = "{\"schemaVersion\":1,\"phase\":\"idle\",\"lastPauseReasons\":[],\"queue\":[],\"orphanProcess\":{\"packageId\":\"Busy.App\",\"processId\":" +
                    self + ",\"detectedAtUtc\":\"" + DateTime.UtcNow.ToString("o", System.Globalization.CultureInfo.InvariantCulture) + "\"}}";
                File.WriteAllText(statePath, live, new UTF8Encoding(false));
                Call(form, "ReadStatus");
                if (phase.Text != "\u7B49\u5F85\u5B89\u88C5\u7A0B\u5E8F\u9000\u51FA")
                {
                    orphanOk = false;
                    Console.WriteLine("  live orphan expected waiting status, got " + phase.Text);
                }
            }
            finally
            {
                try { File.WriteAllText(statePath, originalState, new UTF8Encoding(false)); } catch { }
            }
            Console.WriteLine((orphanOk ? "PASS" : "FAIL") + " orphan process display tracks process liveness");
            return ok && orphanOk;
        }

        private static bool HasNonAscii(string text)
        {
            if (string.IsNullOrEmpty(text)) return false;
            for (int i = 0; i < text.Length; i++) { if (text[i] > 127) return true; }
            return false;
        }

        private static bool CheckUiSemantics(SettingsForm form)
        {
            bool ok = true;
            try
            {
                BindingFlags flags = BindingFlags.Instance | BindingFlags.Static | BindingFlags.NonPublic;
                MethodInfo reasonLabel = typeof(SettingsForm).GetMethod("ReasonLabel", flags);
                string[] codes = new string[]
                {
                    "version_unverified_stale_arp", "needs_manual_review", "unknown_id", "source_mismatch",
                    "source_unverified", "ambiguous_source", "ambiguous_candidate", "downgrade_blocked",
                    "version_downgrade", "version_unparseable", "version_not_changed", "not_eligible",
                    "invalid_candidate", "discovery_partial_failure"
                };
                for (int i = 0; i < codes.Length; i++)
                {
                    string label = (string)reasonLabel.Invoke(form, new object[] { codes[i] });
                    if (string.IsNullOrEmpty(label) || string.Equals(label, codes[i], StringComparison.OrdinalIgnoreCase) || !HasNonAscii(label))
                    {
                        ok = false;
                        Console.WriteLine("  reason fallback failed for " + codes[i] + ": " + label);
                    }
                }
                string prefixed = (string)reasonLabel.Invoke(form, new object[] { "reason.needs_manual_review" });
                if (!HasNonAscii(prefixed)) { ok = false; Console.WriteLine("  reason prefix fallback failed: " + prefixed); }

                MethodInfo formatProgress = typeof(SettingsForm).GetMethod("FormatUpdateProgressText", flags);
                CliProgress packageEnd = new CliProgress();
                packageEnd.Event = "package_end";
                packageEnd.Status = "failed";
                packageEnd.ReasonText = "\u6A21\u62DF\u5931\u8D25";
                packageEnd.ErrorText = "";
                packageEnd.Verification = "none";
                string packageText = (string)formatProgress.Invoke(form, new object[] { packageEnd });
                if (packageText.IndexOf("\u6A21\u62DF\u5931\u8D25", StringComparison.Ordinal) < 0 ||
                    packageText.IndexOf("\u672A\u80FD\u6838\u5B9E\u5B89\u88C5\u540E\u7248\u672C", StringComparison.Ordinal) < 0)
                {
                    ok = false;
                    Console.WriteLine("  package_end reason/verification fallback failed: " + packageText);
                }
                CliProgress codeOnly = new CliProgress();
                codeOnly.Event = "package_end";
                codeOnly.Status = "failed";
                codeOnly.ErrorCode = "version_unverified_stale_arp";
                string codeText = (string)formatProgress.Invoke(form, new object[] { codeOnly });
                if (codeText.IndexOf("version_unverified_stale_arp", StringComparison.Ordinal) >= 0 || !HasNonAscii(codeText))
                {
                    ok = false;
                    Console.WriteLine("  package_end localized error code failed: " + codeText);
                }
                CliProgress partialEnd = new CliProgress();
                partialEnd.Event = "update_end";
                partialEnd.Outcome = "partial_success";
                partialEnd.Processed = 2;
                partialEnd.Failed = 1;
                string partialText = (string)formatProgress.Invoke(form, new object[] { partialEnd });
                if (partialText.IndexOf("\u5931\u8D25", StringComparison.Ordinal) < 0 ||
                    partialText.IndexOf("\u6B63\u5728\u6574\u7406\u7ED3\u679C", StringComparison.Ordinal) >= 0 ||
                    partialText.IndexOf("\u5B89\u5168\u68C0\u67E5\u672A\u901A\u8FC7", StringComparison.Ordinal) >= 0)
                {
                    ok = false;
                    Console.WriteLine("  update_end partial_success text failed: " + partialText);
                }
                CliProgress blockedFresh = new CliProgress();
                blockedFresh.Event = "update_end";
                blockedFresh.Outcome = "blocked";
                blockedFresh.Processed = 0;
                string blockedFreshText = (string)formatProgress.Invoke(form, new object[] { blockedFresh });
                if (blockedFreshText.IndexOf("\u672A\u5F00\u59CB", StringComparison.Ordinal) < 0)
                {
                    ok = false;
                    Console.WriteLine("  update_end blocked processed=0 text failed: " + blockedFreshText);
                }
                CliProgress blockedPartial = new CliProgress();
                blockedPartial.Event = "update_end";
                blockedPartial.Outcome = "blocked";
                blockedPartial.Processed = 2;
                string blockedPartialText = (string)formatProgress.Invoke(form, new object[] { blockedPartial });
                if (blockedPartialText.IndexOf("\u672A\u5F00\u59CB", StringComparison.Ordinal) >= 0)
                {
                    ok = false;
                    Console.WriteLine("  update_end blocked processed>0 must not say not started: " + blockedPartialText);
                }

                MethodInfo buildFeedback = typeof(SettingsForm).GetMethod("BuildUpdateFeedback", flags);
                Dictionary<string, object> data = new Dictionary<string, object>();
                data["Outcome"] = "partial_success";
                data["Processed"] = 1;
                data["Succeeded"] = 0;
                data["Failed"] = 1;
                data["Pending"] = 0;
                data["Reasons"] = new object[0];
                data["Skipped"] = new object[0];
                Dictionary<string, object> reasonTextItem = new Dictionary<string, object>();
                reasonTextItem["Name"] = "Obsidian";
                reasonTextItem["Status"] = "failed";
                reasonTextItem["ErrorText"] = "";
                reasonTextItem["ReasonText"] = "\u5B89\u88C5\u7A0B\u5E8F\u8FD4\u56DE\u7406\u7531";
                Dictionary<string, object> codeItem = new Dictionary<string, object>();
                codeItem["Name"] = "Code App";
                codeItem["Status"] = "failed";
                codeItem["ErrorText"] = "";
                codeItem["ReasonCode"] = "version_unverified_stale_arp";
                data["Items"] = new object[] { reasonTextItem, codeItem };
                CliResult failedResult = new CliResult();
                failedResult.ExitCode = 1;
                object feedback = buildFeedback.Invoke(form, new object[] { data, false, failedResult });
                string feedbackText = (string)feedback.GetType().GetField("Text").GetValue(feedback);
                Color feedbackColor = (Color)feedback.GetType().GetField("Color").GetValue(feedback);
                if (feedbackColor.ToArgb() != Theme.Red.ToArgb())
                {
                    ok = false;
                    Console.WriteLine("  partial_success feedback should be red: " + feedbackColor);
                }
                if (feedbackText.IndexOf("\u90E8\u5206\u6210\u529F", StringComparison.Ordinal) < 0 ||
                    feedbackText.IndexOf("\u5B89\u5168\u68C0\u67E5\u672A\u901A\u8FC7", StringComparison.Ordinal) >= 0 ||
                    feedbackText.IndexOf("\u5B89\u88C5\u7A0B\u5E8F\u8FD4\u56DE\u7406\u7531", StringComparison.Ordinal) < 0 ||
                    feedbackText.IndexOf("version_unverified_stale_arp", StringComparison.Ordinal) >= 0 ||
                    feedbackText.IndexOf("ARP", StringComparison.Ordinal) < 0)
                {
                    ok = false;
                    Console.WriteLine("  partial_success feedback fallback text failed: " + feedbackText.Replace("\r", " ").Replace("\n", " | "));
                }

                Dictionary<string, object> skippedData = new Dictionary<string, object>();
                skippedData["Outcome"] = "no_updates";
                skippedData["AllSkipped"] = true;
                skippedData["Processed"] = 0;
                skippedData["Succeeded"] = 0;
                skippedData["Failed"] = 0;
                skippedData["Pending"] = 0;
                skippedData["SkippedCount"] = 1;
                skippedData["Reasons"] = new object[0];
                Dictionary<string, object> skippedItem = new Dictionary<string, object>();
                skippedItem["Name"] = "Blocked Tool";
                skippedItem["ReasonCode"] = "scope_machine";
                skippedData["Skipped"] = new object[] { skippedItem };
                skippedData["Items"] = new object[0];
                CliResult skippedResult = new CliResult();
                skippedResult.ExitCode = 1;
                object skippedFeedback = buildFeedback.Invoke(form, new object[] { skippedData, false, skippedResult });
                string skippedText = (string)skippedFeedback.GetType().GetField("Text").GetValue(skippedFeedback);
                Color skippedColor = (Color)skippedFeedback.GetType().GetField("Color").GetValue(skippedFeedback);
                if (skippedColor.ToArgb() == Theme.Green.ToArgb() ||
                    skippedText.IndexOf("\u5168\u90E8\u88AB\u8DF3\u8FC7", StringComparison.Ordinal) < 0)
                {
                    ok = false;
                    Console.WriteLine("  no_updates AllSkipped color/text failed: color=" + skippedColor + " text=" + skippedText.Replace("\r", " ").Replace("\n", " | "));
                }

                Dictionary<string, object> blockedData = new Dictionary<string, object>();
                blockedData["Outcome"] = "blocked";
                blockedData["Processed"] = 0;
                blockedData["Reasons"] = new object[] { "cpu_high" };
                blockedData["Items"] = new object[0];
                CliResult blockedResult = new CliResult();
                object blockedFeedback = buildFeedback.Invoke(form, new object[] { blockedData, false, blockedResult });
                string blockedText = (string)blockedFeedback.GetType().GetField("Text").GetValue(blockedFeedback);
                if (blockedText.IndexOf("\u7EF4\u62A4\u672A\u5F00\u59CB", StringComparison.Ordinal) < 0)
                {
                    ok = false;
                    Console.WriteLine("  blocked processed=0 feedback should say not started: " + blockedText.Replace("\r", " ").Replace("\n", " | "));
                }

                SetField(form, "showPreview", false);
                List<Dictionary<string, object>> rows = new List<Dictionary<string, object>>();
                Dictionary<string, object> manual = new Dictionary<string, object>();
                manual["Id"] = "Vendor.Manual";
                manual["Name"] = "Manual App";
                manual["FromVersion"] = "1.0";
                manual["ToVersion"] = "1.1";
                manual["Status"] = "needs_manual_review";
                manual["LastErrorText"] = "\u6A21\u62DF\u5931\u8D25";
                manual["NextEligibleAtUtc"] = "";
                rows.Add(manual);
                Dictionary<string, object> failedQueue = new Dictionary<string, object>();
                failedQueue["Id"] = "Vendor.Failed";
                failedQueue["Name"] = "Failed App";
                failedQueue["FromVersion"] = "1.0";
                failedQueue["ToVersion"] = "1.1";
                failedQueue["Status"] = "failed";
                failedQueue["LastErrorText"] = "\u5931\u8D25\u539F\u56E0\u6587\u672C";
                failedQueue["NextEligibleAtUtc"] = DateTime.UtcNow.AddHours(1).ToString("o");
                rows.Add(failedQueue);
                MethodInfo showQueue = typeof(SettingsForm).GetMethod("ShowQueue", BindingFlags.Instance | BindingFlags.NonPublic);
                showQueue.Invoke(form, new object[] { rows });
                Application.DoEvents();
                DataGridView grid = (DataGridView)Field(form, "queueGrid");
                if (grid.Rows.Count != 2)
                {
                    ok = false;
                    Console.WriteLine("  queue semantics row count expected 2, got " + grid.Rows.Count);
                }
                else
                {
                    string manualStatus = Convert.ToString(grid.Rows[0].Cells[4].Value);
                    string manualReason = Convert.ToString(grid.Rows[0].Cells[5].Value);
                    string failedReason = Convert.ToString(grid.Rows[1].Cells[5].Value);
                    if (manualStatus.IndexOf("\u9700\u4EBA\u5DE5\u786E\u8BA4", StringComparison.Ordinal) < 0 ||
                        manualReason.IndexOf("\u5DF2\u6682\u505C\u81EA\u52A8\u91CD\u8BD5", StringComparison.Ordinal) < 0 ||
                        manualReason.IndexOf("\u6A21\u62DF\u5931\u8D25", StringComparison.Ordinal) < 0)
                    {
                        ok = false;
                        Console.WriteLine("  queue needs_manual_review display failed: status=" + manualStatus + " reason=" + manualReason);
                    }
                    if (failedReason.IndexOf("\u5931\u8D25\u539F\u56E0\u6587\u672C", StringComparison.Ordinal) < 0)
                    {
                        ok = false;
                        Console.WriteLine("  queue failed LastErrorText display failed: " + failedReason);
                    }
                }
            }
            catch (Exception ex)
            {
                ok = false;
                Console.WriteLine("  semantic check exception: " + ex);
            }
            Console.WriteLine((ok ? "PASS" : "FAIL") + " UI feedback and progress semantics");
            return ok;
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
            bool helperChecksOk = false;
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

                bool displayOk = CheckSettingsDisplay(form, root);
                bool semanticsOk = CheckUiSemantics(form);
                helperChecksOk = displayOk && semanticsOk;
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

            bool ok = baselineOk && helperChecksOk && Unhandled.Count == 0;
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
