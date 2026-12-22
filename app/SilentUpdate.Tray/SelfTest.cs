using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

namespace SilentUpdateTray
{
    internal static class SelfTest
    {
        public static int Run(string reportPath)
        {
            string isolationDetail;
            if (!TryValidateIsolation(out isolationDetail))
            {
                TryWriteGuardReport(reportPath, isolationDetail);
                return 1;
            }
            if (!IsSafeReportPath(reportPath))
            {
                return 1;
            }
            List<Dictionary<string, object>> checks = new List<Dictionary<string, object>>();
            AddCheck(checks, "test_environment", AppEnvironment.TestMode, "self-test requires --test-root for isolation");
            AddCheck(checks, "isolated_paths", AppEnvironment.TestMode, "testRoot=" + isolationDetail);
            AddCheck(checks, "version", Application.ProductVersion.StartsWith(AppEnvironment.AppVersion + "."), "version=" + AppEnvironment.AppVersion);
            AddCheck(checks, "idle_api", NativeMethods.GetIdleSeconds().HasValue, "GetLastInputInfo returned a value");

            long payloadSize = 0;
            using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("SilentUpdate.Payload.zip"))
            {
                if (stream != null) payloadSize = stream.Length;
            }
            AddCheck(checks, "embedded_payload", payloadSize > 10000, "payload bytes=" + payloadSize);

            try
            {
                TraySettings original = TraySettings.Load();
                TraySettings changed = new TraySettings();
                changed.AutoStart = false;
                changed.HideTray = true;
                changed.Save();
                TraySettings loaded = TraySettings.Load();
                AddCheck(checks, "tray_settings_roundtrip", !loaded.AutoStart && loaded.HideTray, "autoStart=false hideTray=true");
                original.Save();
            }
            catch (Exception ex)
            {
                AddCheck(checks, "tray_settings_roundtrip", false, ex.Message);
            }

            try
            {
                Dictionary<string, object> root = new Dictionary<string, object>();
                JsonUtil.SetPath(root, new string[] { "a", "b" }, new string[] { "x", "y" });
                string text = JsonUtil.SerializePretty(root);
                string path = Path.Combine(AppEnvironment.TestRoot, "json-selftest.json");
                File.WriteAllText(path, text, new UTF8Encoding(false));
                Dictionary<string, object> read = JsonUtil.ReadObject(path);
                List<string> values = JsonUtil.GetStringList(JsonUtil.GetDict(read, "a"), "b");
                AddCheck(checks, "json_roundtrip", values.Count == 2 && values[0] == "x" && values[1] == "y", "nested arrays preserved");
            }
            catch (Exception ex)
            {
                AddCheck(checks, "json_roundtrip", false, ex.Message);
            }

            try
            {
                using (var grid = new DataGridView())
                {
                    grid.ReadOnly = false;
                    grid.Columns.Add(new DataGridViewCheckBoxColumn { ReadOnly = false });
                    grid.Columns.Add(new DataGridViewTextBoxColumn { ReadOnly = true });
                    grid.Rows.Add(false, "sample");
                    Theme.ApplyTheme(grid);
                    DataGridViewCell cell = grid.Rows[0].Cells[0];
                    bool toggledOn = Theme.CompleteGridCheckBoxClick(grid, cell, false) &&
                        cell.Value is bool && (bool)cell.Value;
                    bool noDoubleToggle = !Theme.CompleteGridCheckBoxClick(grid, cell, false) &&
                        cell.Value is bool && (bool)cell.Value;
                    bool toggledOff = Theme.CompleteGridCheckBoxClick(grid, cell, true) &&
                        cell.Value is bool && !(bool)cell.Value;
                    cell.ReadOnly = true;
                    bool readOnlyIgnored = !Theme.CompleteGridCheckBoxClick(grid, cell, false) &&
                        cell.Value is bool && !(bool)cell.Value;
                    AddCheck(checks, "grid_checkbox_click_target", toggledOn && noDoubleToggle && toggledOff && readOnlyIgnored,
                        "wide checkbox cell toggles once; native toggle is not doubled; read-only cells stay unchanged");
                }
            }
            catch (Exception ex)
            {
                AddCheck(checks, "grid_checkbox_click_target", false, ex.Message);
            }

            try
            {
                Action<string, string> originalPresenter = Program.UiErrorPresenter;
                Program.ResetUiErrorStateForTests();
                List<string> prompts = new List<string>();
                Program.UiErrorPresenter = delegate(string message, string title)
                {
                    prompts.Add(title + "\n" + message);
                };
                try
                {
                    Program.HandleUiThreadException(new InvalidOperationException("selftest-ui-error"));
                    Program.HandleUiThreadException(new InvalidOperationException("selftest-ui-error"));
                    bool deduped = prompts.Count == 1;
                    bool actionable = prompts.Count > 0 &&
                        prompts[0].IndexOf("重试", StringComparison.Ordinal) >= 0 &&
                        prompts[0].IndexOf("tray-error.log", StringComparison.Ordinal) >= 0 &&
                        prompts[0].IndexOf("selftest-ui-error", StringComparison.Ordinal) >= 0;
                    Program.HandleUiThreadException(new ArgumentException("selftest-ui-other"));
                    bool distinctShown = prompts.Count == 2;
                    AddCheck(checks, "ui_exception_prompt", deduped && actionable && distinctShown,
                        "deduped=" + deduped + " actionable=" + actionable + " distinct=" + distinctShown + " prompts=" + prompts.Count);
                }
                finally
                {
                    Program.UiErrorPresenter = originalPresenter;
                    Program.ResetUiErrorStateForTests();
                }
            }
            catch (Exception ex)
            {
                AddCheck(checks, "ui_exception_prompt", false, ex.Message);
            }

            string signalInitDetail;
            AddCheck(checks, "instance_signal_startup_retry", VerifyInstanceSignalStartupRetry(out signalInitDetail), signalInitDetail);

            string motwFile = Path.Combine(AppEnvironment.TestRoot, "motw-selftest.exe");
            try
            {
                Directory.CreateDirectory(AppEnvironment.TestRoot);
                File.Copy(AppEnvironment.CurrentExePath, motwFile, true);
                bool wroteMark = NativeMethods.WriteZoneIdentifierForTest(motwFile, "[ZoneTransfer]\r\nZoneId=3\r\n");
                bool markedBefore = wroteMark && NativeMethods.HasZoneIdentifier(motwFile);
                NativeMethods.RemoveZoneIdentifier(motwFile);
                bool markedAfter = NativeMethods.HasZoneIdentifier(motwFile);
                AddCheck(checks, "zone_identifier_cleanup", markedBefore && !markedAfter, "targeted ADS removal verified on test copy");
                try { File.Delete(motwFile); } catch { }
            }
            catch (Exception ex)
            {
                AddCheck(checks, "zone_identifier_cleanup", false, ex.Message);
            }

            bool all = true;
            foreach (Dictionary<string, object> check in checks)
            {
                if (!(bool)check["ok"]) all = false;
            }
            Dictionary<string, object> report = new Dictionary<string, object>();
            report["ok"] = all;
            report["version"] = AppEnvironment.AppVersion;
            report["payloadBytes"] = payloadSize;
            report["checks"] = checks.ToArray();
            JsonUtil.WriteObjectAtomic(reportPath, report);
            return all ? 0 : 1;
        }

        [DllImport("gdi32.dll", SetLastError = true)]
        private static extern bool BitBlt(IntPtr target, int x, int y, int width, int height,
                                          IntPtr source, int sx, int sy, int operation);

        // DrawToBitmap paints on a fresh surface and can hide stale pixels in the
        // buffer used by WM_PAINT. Read only this test window's own client DC.
        private static void CaptureQaPage(SettingsForm form, string outputDirectory, string fileName, bool checkWindow,
                                          List<string> screenshots, List<string> paintIssues)
        {
            try
            {
                CapturePage(form, Path.Combine(outputDirectory, fileName), checkWindow);
            }
            catch (Exception ex)
            {
                if (paintIssues != null) paintIssues.Add(fileName + ": " + ex.Message);
            }
            if (screenshots != null) screenshots.Add(fileName);
        }

        private static void CapturePage(SettingsForm form, string path, bool checkWindow)
        {
            form.Refresh();
            Application.DoEvents();
            using (var reference = new Bitmap(form.Width, form.Height))
            {
                if (!checkWindow)
                {
                    form.DrawToBitmap(reference, new Rectangle(Point.Empty, form.Size));
                    reference.Save(path, ImageFormat.Png);
                    return;
                }
                using (var actual = new Bitmap(form.ClientSize.Width, form.ClientSize.Height, PixelFormat.Format24bppRgb))
                {
                    using (var source = form.CreateGraphics())
                    using (var target = Graphics.FromImage(actual))
                    {
                        IntPtr from = source.GetHdc(), to = target.GetHdc();
                        try
                        {
                            if (!BitBlt(to, 0, 0, actual.Width, actual.Height, from, 0, 0, 0x00CC0020))
                                throw new System.ComponentModel.Win32Exception();
                        }
                        finally { target.ReleaseHdc(to); source.ReleaseHdc(from); }
                    }
                    actual.Save(path, ImageFormat.Png);
                    form.DrawToBitmap(reference, new Rectangle(Point.Empty, form.Size));
                    CheckButtons(form, form, actual, reference);
                }
            }
        }

        private static void CheckButtons(Form form, Control parent, Bitmap actual, Bitmap reference)
        {
            foreach (Control control in parent.Controls)
            {
                if (!control.Visible) continue;
                if (!(control is CommandButton || control is Switch))
                {
                    if (control.HasChildren) CheckButtons(form, control, actual, reference);
                    continue;
                }
                var origin = control.PointToScreen(Point.Empty);
                var client = form.PointToClient(origin);
                var window = new Point(origin.X - form.Left, origin.Y - form.Top);
                int differences = 0, samples = 0;
                for (int y = 0; y < control.Height; y += 2)
                for (int x = 0; x < control.Width; x += 2)
                {
                    if (!form.ClientRectangle.Contains(client.X + x, client.Y + y)) continue;
                    var a = actual.GetPixel(client.X + x, client.Y + y);
                    var b = reference.GetPixel(window.X + x, window.Y + y);
                    if (Math.Abs(a.R - b.R) + Math.Abs(a.G - b.G) + Math.Abs(a.B - b.B) > 60) differences++;
                    samples++;
                }
                if (differences > samples * .02)
                    throw new InvalidDataException("Window paint mismatch: " + (control.AccessibleName ?? control.Text)
                        + " (" + differences + "/" + samples + " samples)");
            }
        }

        public static int RunUiSmoke(string outputDirectory, bool checkWindow)
        {
            bool ok = false;
            string error = "";
            string overviewPathText = "";
            bool configSavePassed = false;
            bool elevationSavePassed = false;
            bool elevationRollbackPassed = false;
            List<string> screenshots = new List<string>();
            Size wideClientSize = Size.Empty;
            string detail;
            bool isolated = TryValidateIsolation(out detail);
            string isolationError = detail;
            bool outputSafe = TryValidateOutputDirectory(outputDirectory, out detail);
            string outputError = detail;
            if (!isolated || !outputSafe)
            {
                string guardError = !isolated ? isolationError : outputError;
                if (outputSafe)
                {
                    try
                    {
                        Directory.CreateDirectory(outputDirectory);
                        WriteUiSmokeGuardReport(outputDirectory, guardError);
                    }
                    catch { }
                }
                return 1;
            }
            BackendService backend = new BackendService();
            SettingsForm form = null;
            try
            {
                Directory.CreateDirectory(outputDirectory);
                string lastLog = "";
                if (!backend.EnsureBackend(true, true, delegate(string message) { lastLog = message; }))
                {
                    throw new InvalidOperationException("Backend bootstrap failed: " + lastLog);
                }
                SeedSmokeData(backend.Runtime);
                TraySettings settings = new TraySettings();
                settings.AutoStart = true;
                settings.HideTray = false;
                settings.Save();
                int dpi;
                int.TryParse(Environment.GetEnvironmentVariable("SILENTUPDATE_TEST_DPI"), out dpi);
                form = new SettingsForm(backend, null, settings, dpi);
                form.StartPosition = FormStartPosition.Manual;
                form.Location = new Point(40, 40);
                form.Show();
                Application.DoEvents();
                form.ReloadForAutomation();
                overviewPathText = form.AutomationOverviewPathText;
                if (!form.AutomationHasElevationField || form.AutomationElevationEnabled)
                    throw new InvalidOperationException("elevation.enabled toggle is missing or not initially false.");
                System.Threading.Thread.Sleep(250);
                Application.DoEvents();

                string[] names = new string[] { "01-overview.png", "02-queue.png", "03-history.png", "04-schedule.png", "05-safety.png", "06-policy.png", "07-about.png" };
                if (form.AutomationPageCount < names.Length) throw new InvalidOperationException("Unexpected page count: " + form.AutomationPageCount);
                for (int i = 0; i < names.Length; i++)
                {
                    form.ShowPageForAutomation(i);
                    System.Threading.Thread.Sleep(180);
                    Application.DoEvents();
                    CapturePage(form, Path.Combine(outputDirectory, names[i]), checkWindow);
                    screenshots.Add(names[i]);
                }

                string[] compactNames = new string[] { "08-overview-compact.png", "09-schedule-compact.png" };
                for (int i = 0; i < compactNames.Length; i++)
                {
                    form.ShowPageForAutomation(i == 0 ? 0 : 3);
                    form.ClientSize = new Size(Theme.P(912), Theme.P(560));
                    System.Threading.Thread.Sleep(180);
                    Application.DoEvents();
                    CapturePage(form, Path.Combine(outputDirectory, compactNames[i]), checkWindow);
                    screenshots.Add(compactNames[i]);
                }
                form.ShowPageForAutomation(0);
                form.Hide();
                form.RestoreFromTray();
                wideClientSize = new Size(Theme.P(1300), Theme.P(790));
                if (checkWindow) wideClientSize = FitOnScreen(form, wideClientSize);
                form.ClientSize = wideClientSize;
                System.Threading.Thread.Sleep(180);
                Application.DoEvents();
                CapturePage(form, Path.Combine(outputDirectory, "10-overview-wide.png"), checkWindow);
                screenshots.Add("10-overview-wide.png");

                form.AutomationSetIdleMinutes(31);
                bool safetySaved = form.AutomationSaveSettings();
                Dictionary<string, object> savedConfig = JsonUtil.ReadObject(backend.Runtime.ConfigPath);
                double savedIdle = JsonUtil.GetDouble(JsonUtil.GetDict(savedConfig, "monitor"), "idleThresholdMinutes", 0);
                form.AutomationSetPackageTimeout(46);
                bool policySaved = form.AutomationSaveUpdatePolicy();
                savedConfig = JsonUtil.ReadObject(backend.Runtime.ConfigPath);
                double savedTimeout = JsonUtil.GetDouble(JsonUtil.GetDict(savedConfig, "winget"), "packageTimeoutMinutes", 0);
                configSavePassed = safetySaved && policySaved && Math.Abs(savedIdle - 31.0) < 0.01 && Math.Abs(savedTimeout - 46.0) < 0.01;
                if (!configSavePassed) throw new InvalidOperationException("Settings form failed to persist config edits.");
                form.VerifyEditorFlows();
                var timed = backend.RunCli("pause --minutes 60", 20);
                if (!timed.Success || !SettingsForm.IsPaused(JsonUtil.ReadObject(backend.Runtime.ControlPath)))
                    throw new InvalidOperationException("Timed pause failed: " + timed.Combined);
                var queue = backend.RunCli("queue --json", 20);
                if (!queue.Success || !queue.Output.Contains("Obsidian.Obsidian"))
                    throw new InvalidOperationException("Queue command failed: " + queue.Combined);
                if (!backend.RunCli("resume", 20).Success || SettingsForm.IsPaused(JsonUtil.ReadObject(backend.Runtime.ControlPath)))
                    throw new InvalidOperationException("Resume failed.");

                form.ReloadForAutomation();
                if (!form.AutomationHasElevationField || form.AutomationElevationEnabled)
                    throw new InvalidOperationException("Elevation toggle is missing or not initially false.");
                form.AutomationSetElevation(true);
                if (!form.AutomationSaveSettings())
                    throw new InvalidOperationException("Failed to save elevation.enabled=true: " + form.AutomationLastSaveError);
                Dictionary<string, object> enabledConfig = JsonUtil.ReadObject(backend.Runtime.ConfigPath);
                bool elevationConfigEnabled = JsonUtil.GetBool(JsonUtil.GetDict(enabledConfig, "elevation"), "enabled", false);
                Dictionary<string, object> enabledMetadata = JsonUtil.ReadObject(backend.Runtime.InstallJsonPath);
                bool elevationMetadataOk = string.Equals(JsonUtil.GetString(enabledMetadata, "runLevel", ""), "Highest", StringComparison.OrdinalIgnoreCase)
                    && JsonUtil.GetBool(enabledMetadata, "elevated", false);
                Dictionary<string, object> elevationReport = JsonUtil.ReadObject(AppEnvironment.ElevationResultPath);
                bool elevationReportOk = JsonUtil.GetBool(elevationReport, "ok", false)
                    && JsonUtil.GetBool(elevationReport, "elevated", false)
                    && JsonUtil.GetBool(elevationReport, "enabled", false)
                    && JsonUtil.GetInt(elevationReport, "exitCode", -1) == 0;
                form.ReloadForAutomation();
                bool elevationReloaded = form.AutomationElevationEnabled;
                Dictionary<string, object> restartedMetadata = JsonUtil.ReadObject(new BackendService().Runtime.InstallJsonPath);
                bool elevationRestartOk = string.Equals(JsonUtil.GetString(restartedMetadata, "runLevel", ""), "Highest", StringComparison.OrdinalIgnoreCase)
                    && JsonUtil.GetBool(restartedMetadata, "elevated", false);
                string ensureMessage = "";
                bool elevationEnsureOk = new BackendService().EnsureBackend(true, false, delegate(string text) { ensureMessage = text; });
                if (!elevationEnsureOk)
                    throw new InvalidOperationException("EnsureBackend failed in admin mode: " + ensureMessage);
                if (!(elevationConfigEnabled && elevationMetadataOk && elevationReportOk && elevationReloaded && elevationRestartOk))
                    throw new InvalidOperationException("Elevation enable verification failed: config=" + elevationConfigEnabled
                        + " metadata=" + elevationMetadataOk + " report=" + elevationReportOk + " reload=" + elevationReloaded + " restart=" + elevationRestartOk);

                byte[] rollbackConfig = File.ReadAllBytes(backend.Runtime.ConfigPath);
                byte[] rollbackTray = File.Exists(AppEnvironment.SettingsPath) ? File.ReadAllBytes(AppEnvironment.SettingsPath) : null;
                form.AutomationSetElevation(false);
                form.AutomationSetAutoStart(false);
                string rollbackError = "";
                bool rollbackRejected = false;
                BackendService.TestElevationOverride = delegate(bool requested)
                {
                    CliResult cancelled = new CliResult();
                    cancelled.ExitCode = 1;
                    cancelled.Error = ElevationHelper.CancelledMessage;
                    return cancelled;
                };
                try
                {
                    rollbackRejected = !form.AutomationSaveSettings();
                    rollbackError = form.AutomationLastSaveError ?? "";
                }
                finally
                {
                    BackendService.TestElevationOverride = null;
                }
                bool rollbackConfigSame = ByteArraysEqual(rollbackConfig, File.ReadAllBytes(backend.Runtime.ConfigPath));
                bool rollbackTraySame = rollbackTray == null ? !File.Exists(AppEnvironment.SettingsPath)
                    : ByteArraysEqual(rollbackTray, File.ReadAllBytes(AppEnvironment.SettingsPath));
                bool rollbackFormReloaded = form.AutomationElevationEnabled && form.AutomationAutoStartEnabled;
                TraySettings rollbackSettings = TraySettings.Load();
                elevationRollbackPassed = rollbackRejected && rollbackError.Contains("已取消管理员授权") && rollbackConfigSame
                    && rollbackTraySame && rollbackFormReloaded && rollbackSettings.AutoStart;
                if (!elevationRollbackPassed)
                    throw new InvalidOperationException("Elevation rollback verification failed: rejected=" + rollbackRejected
                        + " config=" + rollbackConfigSame + " tray=" + rollbackTraySame + " form=" + rollbackFormReloaded + " error=" + rollbackError);

                form.AutomationSetElevation(false);
                if (!form.AutomationSaveSettings())
                    throw new InvalidOperationException("Failed to save elevation.enabled=false: " + form.AutomationLastSaveError);
                Dictionary<string, object> disabledConfig = JsonUtil.ReadObject(backend.Runtime.ConfigPath);
                bool elevationDisabledConfig = !JsonUtil.GetBool(JsonUtil.GetDict(disabledConfig, "elevation"), "enabled", false);
                Dictionary<string, object> disabledMetadata = JsonUtil.ReadObject(backend.Runtime.InstallJsonPath);
                bool elevationDisabledMetadata = string.Equals(JsonUtil.GetString(disabledMetadata, "runLevel", ""), "Limited", StringComparison.OrdinalIgnoreCase)
                    && !JsonUtil.GetBool(disabledMetadata, "elevated", true);
                Dictionary<string, object> disabledReport = JsonUtil.ReadObject(AppEnvironment.ElevationResultPath);
                bool elevationDisabledReport = JsonUtil.GetBool(disabledReport, "ok", false)
                    && JsonUtil.GetBool(disabledReport, "elevated", false)
                    && !JsonUtil.GetBool(disabledReport, "enabled", true)
                    && JsonUtil.GetInt(disabledReport, "exitCode", -1) == 0;
                if (!(elevationDisabledConfig && elevationDisabledMetadata && elevationDisabledReport))
                    throw new InvalidOperationException("Elevation disable verification failed.");
                elevationSavePassed = elevationConfigEnabled && elevationMetadataOk && elevationReportOk && elevationReloaded
                    && elevationRestartOk && elevationEnsureOk && elevationDisabledConfig && elevationDisabledMetadata && elevationDisabledReport;
                ok = true;
            }
            catch (Exception ex)
            {
                error = ex.ToString();
            }
            finally
            {
                if (form != null)
                {
                    try { form.PrepareForExit(); form.Close(); form.Dispose(); } catch { }
                }
                BackendService.TestElevationOverride = null;
                try
                {
                    if (backend.Runtime.Exists && File.Exists(backend.Runtime.ConfigPath))
                    {
                        Dictionary<string, object> cleanupConfig = JsonUtil.ReadObject(backend.Runtime.ConfigPath);
                        Dictionary<string, object> cleanupElevation = JsonUtil.GetDict(cleanupConfig, "elevation");
                        if (cleanupElevation != null && JsonUtil.GetBool(cleanupElevation, "enabled", false))
                        {
                            JsonUtil.SetPath(cleanupConfig, new[] { "elevation", "enabled" }, false);
                            JsonUtil.WriteObjectAtomic(backend.Runtime.ConfigPath, cleanupConfig);
                            TraySettings cleanupTray = TraySettings.Load();
                            cleanupTray.AutoStart = true;
                            cleanupTray.Save();
                            backend.ApplyElevation(false, delegate { });
                        }
                    }
                }
                catch { }
                try
                {
                    if (backend.Runtime.Exists) backend.RunCli("uninstall", 70);
                }
                catch { }
                AppEnvironment.DeleteRunValue();
            }

            Dictionary<string, object> report = new Dictionary<string, object>();
            report["ok"] = ok;
            report["error"] = error;
            report["screenshots"] = screenshots.ToArray();
            report["testRoot"] = AppEnvironment.TestRoot;
            report["overviewPathText"] = overviewPathText;
            report["configSavePassed"] = configSavePassed;
            report["elevationSavePassed"] = elevationSavePassed;
            report["elevationRollbackPassed"] = elevationRollbackPassed;
            report["windowPaint"] = checkWindow;
            report["scale"] = Theme.Scale;
            if (!wideClientSize.IsEmpty)
            {
                Dictionary<string, object> wideInfo = new Dictionary<string, object>();
                wideInfo["width"] = wideClientSize.Width;
                wideInfo["height"] = wideClientSize.Height;
                report["wideClientSize"] = wideInfo;
            }
            JsonUtil.WriteObjectAtomic(Path.Combine(outputDirectory, "ui-smoke.json"), report);
            return ok ? 0 : 1;
        }

        private static MethodInfo FindMethod(Type type, string name, int parameterCount, bool staticOnly)
        {
            if (type == null) return null;
            BindingFlags flags = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static;
            if (!staticOnly) flags |= BindingFlags.Instance;
            foreach (MethodInfo method in type.GetMethods(flags))
            {
                if (method.Name != name) continue;
                if (parameterCount >= 0 && method.GetParameters().Length != parameterCount) continue;
                return method;
            }
            return null;
        }

        private static DataGridView GetQueueGrid(SettingsForm form)
        {
            return GetFieldValue(form, "queueGrid") as DataGridView;
        }

        private static int QueueRowCount(SettingsForm form)
        {
            DataGridView grid = GetQueueGrid(form);
            return grid == null ? 0 : grid.Rows.Count;
        }

        private static int QueueSelectableCount(SettingsForm form)
        {
            DataGridView grid = GetQueueGrid(form);
            if (grid == null) return 0;
            int count = 0;
            foreach (DataGridViewRow row in grid.Rows)
                if (row != null && row.Cells.Count > 0 && !row.Cells[0].ReadOnly) count++;
            return count;
        }

        private static int QueueSelectedCount(SettingsForm form)
        {
            DataGridView grid = GetQueueGrid(form);
            if (grid == null) return 0;
            int count = 0;
            foreach (DataGridViewRow row in grid.Rows)
            {
                if (row == null || row.Cells.Count == 0 || row.Cells[0].ReadOnly) continue;
                if (row.Cells[0].Value is bool && (bool)row.Cells[0].Value) count++;
            }
            return count;
        }

        private static bool QueueRowSelectable(SettingsForm form, int index)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "AutomationQueueRowIsSelectable", 1, false);
            if (method != null) return (bool)method.Invoke(form, new object[] { index });
            DataGridView grid = GetQueueGrid(form);
            if (grid == null || index < 0 || index >= grid.Rows.Count) return false;
            return !grid.Rows[index].Cells[0].ReadOnly;
        }

        private static bool QueueRowChecked(SettingsForm form, int index)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "AutomationQueueRowIsChecked", 1, false);
            if (method != null) return (bool)method.Invoke(form, new object[] { index });
            DataGridView grid = GetQueueGrid(form);
            if (grid == null || index < 0 || index >= grid.Rows.Count) return false;
            return grid.Rows[index].Cells[0].Value is bool && (bool)grid.Rows[index].Cells[0].Value;
        }

        private static bool QueueSetRowChecked(SettingsForm form, int index, bool value)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "AutomationQueueSetRowChecked", 2, false);
            if (method != null) return (bool)method.Invoke(form, new object[] { index, value });
            DataGridView grid = GetQueueGrid(form);
            if (grid == null || index < 0 || index >= grid.Rows.Count) return false;
            if (grid.Rows[index].Cells[0].ReadOnly) return false;
            MethodInfo direct = FindMethod(typeof(SettingsForm), "SetRowChecked", 2, false);
            if (direct != null)
            {
                direct.Invoke(form, new object[] { grid.Rows[index], value });
                Application.DoEvents();
                return true;
            }
            grid.Rows[index].Cells[0].Value = value;
            Application.DoEvents();
            return true;
        }

        private static bool QueueToggleRow(SettingsForm form, int index)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "AutomationQueueToggleRow", 1, false);
            if (method != null) return (bool)method.Invoke(form, new object[] { index });
            DataGridView grid = GetQueueGrid(form);
            if (grid == null || index < 0 || index >= grid.Rows.Count) return false;
            if (grid.Rows[index].Cells[0].ReadOnly) return false;
            bool current = grid.Rows[index].Cells[0].Value is bool && (bool)grid.Rows[index].Cells[0].Value;
            return QueueSetRowChecked(form, index, !current);
        }

        private static void QueueSelectAll(SettingsForm form, bool selected)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "AutomationSelectAllUpdatable", 1, false);
            if (method == null) method = FindMethod(typeof(SettingsForm), "SetAllSelectable", 1, false);
            if (method == null) throw new MissingMethodException("Queue select-all method was not found.");
            method.Invoke(form, new object[] { selected });
            Application.DoEvents();
        }

        private static void QueueLoadPreview(SettingsForm form, Dictionary<string, object> plan)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "AutomationLoadPreview", 1, false);
            if (method == null) method = FindMethod(typeof(SettingsForm), "ShowPreview", 1, false);
            if (method == null) throw new MissingMethodException("Preview loader was not found.");
            method.Invoke(form, new object[] { plan });
            Application.DoEvents();
        }

        private static bool QueueBuildCommandForIds(IEnumerable<string> ids, out string command, out string error)
        {
            command = "";
            error = "";
            MethodInfo method = FindMethod(typeof(SettingsForm), "TryBuildSelectedUpdateCommand", 3, true);
            if (method == null) { error = "TryBuildSelectedUpdateCommand not found"; return false; }
            object[] args = new object[] { ids, null, null };
            bool ok = (bool)method.Invoke(null, args);
            command = args[1] as string ?? "";
            error = args[2] as string ?? "";
            return ok;
        }

        private static bool QueueBuildSelectedCommand(SettingsForm form, out string command, out string error)
        {
            command = "";
            error = "";
            MethodInfo method = FindMethod(typeof(SettingsForm), "AutomationBuildSelectedUpdateCommand", 2, false);
            if (method != null)
            {
                object[] args = new object[] { null, null };
                bool ok = (bool)method.Invoke(form, args);
                command = args[0] as string ?? "";
                error = args[1] as string ?? "";
                return ok;
            }
            DataGridView grid = GetQueueGrid(form);
            List<string> ids = new List<string>();
            if (grid != null)
            {
                foreach (DataGridViewRow row in grid.Rows)
                {
                    if (row == null || row.Cells.Count == 0 || row.Cells[0].ReadOnly) continue;
                    if (!(row.Cells[0].Value is bool && (bool)row.Cells[0].Value)) continue;
                    object tag = row.Tag;
                    string id = "";
                    Dictionary<string, object> data = tag as Dictionary<string, object>;
                    if (data != null) id = JsonUtil.GetString(data, "Id", "");
                    if (!string.IsNullOrEmpty(id)) ids.Add(id);
                }
            }
            return QueueBuildCommandForIds(ids, out command, out error);
        }

        private static void QueueRefreshAfterOperation(SettingsForm form)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "AutomationRefreshQueueAfterOperation", 0, false);
            if (method == null) method = FindMethod(typeof(SettingsForm), "RefreshQueueAfterOperation", 0, false);
            if (method == null) throw new MissingMethodException("Queue refresh method was not found.");
            method.Invoke(form, null);
            Application.DoEvents();
        }

        private static string QueueNoteText(SettingsForm form)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "get_AutomationQueueNoteText", 0, false);
            if (method != null) return method.Invoke(form, null) as string ?? "";
            object raw;
            if (TryGetFieldValue(form, "queueNote", out raw))
            {
                Label label = raw as Label;
                if (label != null) return label.Text ?? "";
            }
            return "";
        }

        private static string QueueSelectionText(SettingsForm form)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "get_AutomationQueueSelectionText", 0, false);
            if (method != null) return method.Invoke(form, null) as string ?? "";
            object raw;
            if (TryGetFieldValue(form, "queueSelection", out raw))
            {
                Label label = raw as Label;
                if (label != null) return label.Text ?? "";
            }
            return "";
        }

        private static string QueueSelectAllState(SettingsForm form)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "get_AutomationQueueSelectAllState", 0, false);
            if (method != null) return method.Invoke(form, null) as string ?? "";
            object raw;
            if (TryGetFieldValue(form, "queueSelectAll", out raw))
            {
                CheckBox box = raw as CheckBox;
                if (box != null) return box.CheckState.ToString();
            }
            return "";
        }

        private static bool QueueUpdateEnabled(SettingsForm form)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "get_AutomationQueueUpdateEnabled", 0, false);
            if (method != null) return (bool)method.Invoke(form, null);
            object raw;
            if (TryGetFieldValue(form, "queueUpdateButton", out raw))
            {
                Button button = raw as Button;
                if (button != null) return button.Enabled;
            }
            return false;
        }

        public static int RunTraySignalProbe(string directory, string showName, string exitName)
        {
            string isolation;
            if (!TryValidateIsolation(out isolation)) return 1;
            string outputDetail;
            if (!TryValidateOutputDirectory(directory, out outputDetail)) return 1;
            try
            {
                Directory.CreateDirectory(directory);
                string readyPath = Path.Combine(directory, "probe.ready");
                string logPath = Path.Combine(directory, "probe.log");
                using (EventWaitHandle showEvent = new EventWaitHandle(false, EventResetMode.AutoReset, showName))
                using (EventWaitHandle exitEvent = new EventWaitHandle(false, EventResetMode.AutoReset, exitName))
                {
                    File.WriteAllText(readyPath, "ready", new UTF8Encoding(false));
                    WaitHandle[] handles = new WaitHandle[] { showEvent, exitEvent };
                    Stopwatch watch = Stopwatch.StartNew();
                    while (watch.ElapsedMilliseconds < 45000)
                    {
                        int index = WaitHandle.WaitAny(handles, 250);
                        if (index == 0)
                        {
                            File.AppendAllText(logPath, "show" + Environment.NewLine, new UTF8Encoding(false));
                        }
                        else if (index == 1)
                        {
                            File.AppendAllText(logPath, "exit" + Environment.NewLine, new UTF8Encoding(false));
                            break;
                        }
                    }
                }
                return 0;
            }
            catch { return 1; }
        }

        private static bool VerifyInstanceSignalStartupRetry(out string detail)
        {
            detail = "";
            string root = Path.Combine(AppEnvironment.TestRoot, "signal-init-" + Guid.NewGuid().ToString("N").Substring(0, 8));
            string scope = AppEnvironment.HashText(Path.GetFullPath(root)).Substring(0, 12);
            string mutexName = "Local\\SilentUpdate.Tray.Instance." + scope;
            string showName = "Local\\SilentUpdate.Tray.Show." + scope;
            string exitName = "Local\\SilentUpdate.Tray.Exit." + scope;
            Process exitChild = null;
            Process showChild = null;
            Process noInstanceChild = null;
            try
            {
                Directory.CreateDirectory(root);
                string baseArgs = "--test-root " + BackendService.Quote(root);

                exitChild = StartIsolatedSelf(baseArgs + " --exit");
                Thread.Sleep(250);
                bool exitWaitedForMutex = exitChild != null && !exitChild.HasExited;
                bool exitWaitedForEvent;
                bool exitSignaled;
                bool exitExited;
                int exitCode;
                using (Mutex instance = new Mutex(true, mutexName))
                {
                    Thread.Sleep(250);
                    exitWaitedForEvent = !exitChild.HasExited;
                    using (EventWaitHandle exitEvent = new EventWaitHandle(false, EventResetMode.AutoReset, exitName))
                    {
                        exitSignaled = exitEvent.WaitOne(5000);
                        exitExited = exitChild.WaitForExit(5000);
                        exitCode = exitExited ? exitChild.ExitCode : -1;
                    }
                }

                bool showWaitedForEvent;
                bool showSignaled;
                bool showExited;
                int showCode;
                using (Mutex instance = new Mutex(true, mutexName))
                {
                    showChild = StartIsolatedSelf(baseArgs + " --show");
                    Thread.Sleep(250);
                    showWaitedForEvent = showChild != null && !showChild.HasExited;
                    using (EventWaitHandle showEvent = new EventWaitHandle(false, EventResetMode.AutoReset, showName))
                    {
                        showSignaled = showEvent.WaitOne(5000);
                        showExited = showChild.WaitForExit(5000);
                        showCode = showExited ? showChild.ExitCode : -1;
                    }
                }

                Stopwatch noInstanceWatch = Stopwatch.StartNew();
                noInstanceChild = StartIsolatedSelf(baseArgs + " --exit");
                bool noInstanceExited = noInstanceChild != null && noInstanceChild.WaitForExit(8000);
                noInstanceWatch.Stop();
                int noInstanceCode = noInstanceExited ? noInstanceChild.ExitCode : -1;
                bool noInstanceOk = noInstanceExited && noInstanceCode == 0 && noInstanceWatch.ElapsedMilliseconds < 8000;

                detail = "exitBeforeMutex=" + exitWaitedForMutex + " exitBeforeEvent=" + exitWaitedForEvent +
                    " exitSignaled=" + exitSignaled + " exitCode=" + exitCode +
                    " showBeforeEvent=" + showWaitedForEvent + " showSignaled=" + showSignaled + " showCode=" + showCode +
                    " noInstanceMs=" + noInstanceWatch.ElapsedMilliseconds + " noInstanceCode=" + noInstanceCode;
                return exitWaitedForMutex && exitWaitedForEvent && exitSignaled && exitExited && exitCode == 0 &&
                    showWaitedForEvent && showSignaled && showExited && showCode == 0 && noInstanceOk;
            }
            catch (Exception ex)
            {
                detail = ex.GetType().Name + ": " + ex.Message;
                return false;
            }
            finally
            {
                foreach (Process child in new Process[] { exitChild, showChild, noInstanceChild })
                {
                    if (child == null) continue;
                    try { if (!child.HasExited) child.Kill(); } catch { }
                    try { child.Dispose(); } catch { }
                }
                try { if (Directory.Exists(root)) Directory.Delete(root, true); } catch { }
            }
        }

        private static Process StartIsolatedSelf(string arguments)
        {
            ProcessStartInfo start = new ProcessStartInfo();
            start.FileName = AppEnvironment.CurrentExePath;
            start.Arguments = arguments;
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            start.WindowStyle = ProcessWindowStyle.Hidden;
            start.WorkingDirectory = AppEnvironment.TestRoot;
            return Process.Start(start);
        }

        private static int RunSecondInstanceAndWait(string probeRoot, string extraArguments, int timeoutMilliseconds)
        {
            string arguments = "--test-root " + BackendService.Quote(probeRoot);
            if (!string.IsNullOrEmpty(extraArguments)) arguments += " " + extraArguments;
            using (Process child = StartIsolatedSelf(arguments))
            {
                if (child == null) return -999;
                if (!child.WaitForExit(timeoutMilliseconds))
                {
                    try { child.Kill(); } catch { }
                    return -998;
                }
                return child.ExitCode;
            }
        }

        private static List<string> ReadProbeEvents(string logPath)
        {
            List<string> events = new List<string>();
            try
            {
                if (!File.Exists(logPath)) return events;
                foreach (string line in File.ReadAllLines(logPath, Encoding.UTF8))
                {
                    string value = line.Trim();
                    if (value.Length > 0) events.Add(value);
                }
            }
            catch { }
            return events;
        }

        private static bool WaitForProbeEvents(string logPath, int expectedCount, System.Diagnostics.Process probe, int timeoutMilliseconds)
        {
            Stopwatch watch = Stopwatch.StartNew();
            while (watch.ElapsedMilliseconds < timeoutMilliseconds)
            {
                if (ReadProbeEvents(logPath).Count >= expectedCount) return true;
                if (probe != null)
                {
                    try { if (probe.HasExited && ReadProbeEvents(logPath).Count < expectedCount) return false; }
                    catch { }
                }
                Thread.Sleep(30);
            }
            return ReadProbeEvents(logPath).Count >= expectedCount;
        }

        private static bool VerifySecondInstanceSignals(out string detail)
        {
            detail = "";
            string suffix = Process.GetCurrentProcess().Id.ToString(CultureInfo.InvariantCulture) + "-" + Guid.NewGuid().ToString("N").Substring(0, 6);
            string probeRoot = Path.Combine(AppEnvironment.TestRoot, "signal-probe-" + suffix);
            string probeWork = Path.Combine(probeRoot, "work");
            string readyPath = Path.Combine(probeWork, "probe.ready");
            string logPath = Path.Combine(probeWork, "probe.log");
            Process probe = null;
            try
            {
                Directory.CreateDirectory(probeRoot);
                string probeArgs = "--test-root " + BackendService.Quote(probeRoot) + " --signal-probe " + BackendService.Quote(probeWork);
                probe = StartIsolatedSelf(probeArgs);
                if (probe == null) { detail = "probe process did not start"; return false; }
                Stopwatch readyWatch = Stopwatch.StartNew();
                bool ready = false;
                while (readyWatch.ElapsedMilliseconds < 10000)
                {
                    if (File.Exists(readyPath)) { ready = true; break; }
                    if (probe.HasExited)
                    {
                        detail = "probe exited before ready, code=" + SafeExitCode(probe);
                        return false;
                    }
                    Thread.Sleep(25);
                }
                if (!ready) { detail = "probe did not become ready"; return false; }

                int trayExit = RunSecondInstanceAndWait(probeRoot, "--tray", 10000);
                Thread.Sleep(350);
                List<string> events = ReadProbeEvents(logPath);
                if (trayExit != 0 || events.Count != 0)
                {
                    detail = "second --tray should be silent: exit=" + trayExit + " events=" + string.Join(",", events.ToArray());
                    return false;
                }

                int showExit = RunSecondInstanceAndWait(probeRoot, "--show", 10000);
                if (showExit != 0 || !WaitForProbeEvents(logPath, 1, probe, 3000) || ReadProbeEvents(logPath)[0] != "show")
                {
                    detail = "explicit --show did not signal show: exit=" + showExit + " events=" + string.Join(",", ReadProbeEvents(logPath).ToArray());
                    return false;
                }

                int normalExit = RunSecondInstanceAndWait(probeRoot, "", 10000);
                if (normalExit != 0 || !WaitForProbeEvents(logPath, 2, probe, 3000) || ReadProbeEvents(logPath)[1] != "show")
                {
                    detail = "normal second launch did not signal show: exit=" + normalExit + " events=" + string.Join(",", ReadProbeEvents(logPath).ToArray());
                    return false;
                }

                int trayShowExit = RunSecondInstanceAndWait(probeRoot, "--tray --show", 10000);
                if (trayShowExit != 0 || !WaitForProbeEvents(logPath, 3, probe, 3000) || ReadProbeEvents(logPath)[2] != "show")
                {
                    detail = "explicit --show with --tray did not signal show: exit=" + trayShowExit + " events=" + string.Join(",", ReadProbeEvents(logPath).ToArray());
                    return false;
                }

                int exitExit = RunSecondInstanceAndWait(probeRoot, "--exit", 10000);
                if (exitExit != 0 || !WaitForProbeEvents(logPath, 4, probe, 3000) || ReadProbeEvents(logPath)[3] != "exit")
                {
                    detail = "--exit did not signal exit: exit=" + exitExit + " events=" + string.Join(",", ReadProbeEvents(logPath).ToArray());
                    return false;
                }
                if (!probe.WaitForExit(5000))
                {
                    detail = "probe did not exit after exit signal";
                    return false;
                }
                int probeCode = SafeExitCode(probe);
                events = ReadProbeEvents(logPath);
                detail = "tray=silent show=show normal=show tray+show=show exit=exit probeExit=" + probeCode +
                    " sequence=" + string.Join(",", events.ToArray());
                return probeCode == 0;
            }
            catch (Exception ex)
            {
                detail = ex.GetType().Name + ": " + ex.Message;
                return false;
            }
            finally
            {
                if (probe != null)
                {
                    try { if (!probe.HasExited) probe.Kill(); } catch { }
                    try { probe.Dispose(); } catch { }
                }
            }
        }

        private static int SafeExitCode(Process process)
        {
            try { return process == null ? -1 : process.ExitCode; }
            catch { return -1; }
        }

        private static void SeedSmokeData(RuntimeInfo runtime)
        {
            try
            {
                // Give screenshots representative, deterministic rows without touching real user data.
                Dictionary<string, object> history = new Dictionary<string, object>();
                history["schemaVersion"] = 1;
                object[] entries = new object[]
                {
                    SampleEntry("skipped", "Microsoft.Edge", "Microsoft Edge", "131.0", "132.0", "", "scope_machine", "机器级安装", -120),
                    SampleEntry("failed", "Obsidian.Obsidian", "Obsidian", "1.7.5", "1.7.7", "1.7.5", "winget_failed", "安装未完成", -70),
                    SampleEntry("success", "GitHub.GitHubDesktop", "GitHub Desktop", "3.4.9", "3.4.10", "3.4.10", "", "更新成功", -42),
                    SampleEntry("success", "Microsoft.VisualStudioCode", "Visual Studio Code", "1.96.1", "1.96.2", "1.96.2", "", "更新成功", -30)
                };
                history["entries"] = entries;
                JsonUtil.WriteObjectAtomic(runtime.HistoryPath, history);

                Dictionary<string, object> state = JsonUtil.ReadObject(runtime.StatePath);
                Dictionary<string, object> maintenance = new Dictionary<string, object>();
                maintenance["runId"] = "smoke-demo";
                maintenance["trigger"] = "automatic";
                maintenance["startedAtUtc"] = DateTime.UtcNow.AddMinutes(-4).ToString("o");
                maintenance["endedAtUtc"] = DateTime.UtcNow.AddMinutes(-2).ToString("o");
                maintenance["outcome"] = "partial_success";
                maintenance["processed"] = 3;
                maintenance["succeeded"] = 2;
                maintenance["failed"] = 1;
                maintenance["pending"] = 1;
                maintenance["reasons"] = new object[0];
                state["phase"] = "waiting_for_idle";
                state["monitor"] = new { running = true, lastHeartbeatAt = DateTime.UtcNow.ToString("o") };
                state["queue"] = new object[] {
                    new { Id = "Obsidian.Obsidian", Name = "Obsidian", FromVersion = "1.7.5", ToVersion = "1.7.7",
                        Status = "failed", NextEligibleAtUtc = DateTime.UtcNow.AddHours(2).ToString("o") }
                };
                state["lastFullRunDate"] = DateTime.Now.ToString("yyyy-MM-dd");
                state["lastMaintenance"] = maintenance;
                JsonUtil.WriteObjectAtomic(runtime.StatePath, state);

                Directory.CreateDirectory(runtime.LogsPath);
                string logPath = Path.Combine(runtime.LogsPath, "silentupdate.log");
                StringBuilder logs = new StringBuilder();
                logs.AppendLine(DateTime.Now.AddMinutes(-5).ToString("yyyy-MM-dd HH:mm:ss zzz") + " [INFO] [monitor_started] 后台监控已启动 | process_id=4242");
                logs.AppendLine(DateTime.Now.AddMinutes(-4).ToString("yyyy-MM-dd HH:mm:ss zzz") + " [INFO] [maintenance_start] 开始维护评估 | trigger=automatic work=full");
                logs.AppendLine(DateTime.Now.AddMinutes(-3).ToString("yyyy-MM-dd HH:mm:ss zzz") + " [INFO] [package_success] 软件更新成功 | package_id=GitHub.GitHubDesktop from=3.4.9 after=3.4.10");
                logs.AppendLine(DateTime.Now.AddMinutes(-2).ToString("yyyy-MM-dd HH:mm:ss zzz") + " [WARN] [package_failed] 软件更新失败 | package_id=Obsidian.Obsidian error_code=winget_failed");
                logs.AppendLine(DateTime.Now.AddMinutes(-2).ToString("yyyy-MM-dd HH:mm:ss zzz") + " [INFO] [maintenance_complete] 维护执行结束 | processed=3 succeeded=2 failed=1 pending=1");
                File.WriteAllText(logPath, logs.ToString(), new UTF8Encoding(false));
            }
            catch { }
        }

        private static Dictionary<string, object> SampleEntry(string status, string id, string name, string from, string to, string after, string code, string reason, int minutesOffset)
        {
            Dictionary<string, object> entry = new Dictionary<string, object>();
            entry["timestampUtc"] = DateTime.UtcNow.AddMinutes(minutesOffset).ToString("o");
            entry["runId"] = "smoke-demo";
            entry["trigger"] = "automatic";
            entry["packageId"] = id;
            entry["Name"] = name;
            entry["fromVersion"] = from;
            entry["toVersion"] = to;
            entry["afterVersion"] = after;
            entry["Status"] = status;
            entry["reasonCode"] = code;
            entry["reason"] = reason;
            entry["exitCodeHex"] = status == "failed" ? "0x8A150001" : "";
            return entry;
        }

        private static bool ByteArraysEqual(byte[] left, byte[] right)
        {
            if (left == null || right == null) return left == right;
            if (left.Length != right.Length) return false;
            for (int i = 0; i < left.Length; i++)
            {
                if (left[i] != right[i]) return false;
            }
            return true;
        }

        public static int RunUiQa(string outputDirectory, bool checkWindow)
        {
            string detail;
            bool isolated = TryValidateIsolation(out detail);
            string isolationError = detail;
            bool outputSafe = TryValidateOutputDirectory(outputDirectory, out detail);
            string outputError = detail;
            if (!isolated || !outputSafe)
            {
                string guardError = !isolated ? isolationError : outputError;
                if (outputSafe) TryWriteUiQaGuardReport(outputDirectory, guardError);
                return 1;
            }

            Directory.CreateDirectory(outputDirectory);
            List<Dictionary<string, object>> checks = new List<Dictionary<string, object>>();
            List<string> screenshots = new List<string>();
            List<string> dialogCaptures = new List<string>();
            List<string> layoutIssues = new List<string>();
            List<string> paintIssues = new List<string>();
            List<double> navTimes = new List<double>();
            Dictionary<string, object> timings = new Dictionary<string, object>();
            Dictionary<string, object> themeInfo = new Dictionary<string, object>();
            Size wideClientSize = Size.Empty;
            string error = "";
            bool ok = false;
            BackendService backend = null;
            TrayApplicationContext tray = null;
            SettingsForm form = null;
            string cliPath = null;
            byte[] cliBackup = null;
            string fixtureRoot = Path.Combine(AppEnvironment.TestRoot, "qa-fixture");
            string cliCallLog = Path.Combine(fixtureRoot, "cli-calls.log");
            string cliModeFile = Path.Combine(fixtureRoot, "cli-mode.txt");

            try
            {
                if (string.IsNullOrEmpty(AppEnvironment.UiSmokeDirectory)) AppEnvironment.UiSmokeDirectory = outputDirectory;
                Directory.CreateDirectory(fixtureRoot);
                backend = new BackendService();
                string lastLog = "";
                if (!backend.EnsureBackend(true, true, delegate(string message) { lastLog = message; }))
                    throw new InvalidOperationException("Backend bootstrap failed: " + lastLog);
                RuntimeInfo runtime = backend.Runtime;
                SeedSmokeData(runtime);

                Dictionary<string, object> state = JsonUtil.ReadObject(runtime.StatePath);
                Dictionary<string, object> monitor = JsonUtil.GetDict(state, "monitor");
                if (monitor == null)
                {
                    monitor = new Dictionary<string, object>();
                    state["monitor"] = monitor;
                }
                monitor["running"] = true;
                monitor["processId"] = Process.GetCurrentProcess().Id;
                monitor["lastHeartbeatAt"] = DateTime.UtcNow.ToString("o");
                JsonUtil.WriteObjectAtomic(runtime.StatePath, state);

                TraySettings traySettings = new TraySettings();
                traySettings.AutoStart = true;
                traySettings.HideTray = false;
                traySettings.Save();

                tray = new TrayApplicationContext(backend, traySettings, true);
                form = GetFieldValue(tray, "form") as SettingsForm;
                if (form == null) throw new InvalidOperationException("TrayApplicationContext did not create a SettingsForm.");
                Rectangle workingArea = Screen.FromControl(form).WorkingArea;
                form.StartPosition = FormStartPosition.Manual;
                form.Location = new Point(workingArea.Left + 20, workingArea.Top + 20);
                if (!form.Visible) tray.ShowSettings();
                if (!PumpUntil(delegate { return form.Visible && IsFormReady(form); }, 30000))
                    throw new TimeoutException("SettingsForm did not become ready.");
                form.ReloadForAutomation();
                PumpEvents(150);

                TraceFile(outputDirectory, "ready scale=" + Theme.Scale.ToString("F5", CultureInfo.InvariantCulture) + " client=" + form.ClientSize + " area=" + workingArea);
                int pageCount = form.AutomationPageCount;
                List<Canvas> pages = GetPages(form);
                List<CommandButton> nav = GetNavButtons(form);
                Label titleLabel = GetFieldValue(form, "title") as Label;
                Label statusLabel = GetFieldValue(form, "status") as Label;
                Label phaseLabel = GetFieldValue(form, "phase") as Label;
                Label detailLabel = GetFieldValue(form, "detail") as Label;
                CommandButton pauseButton = GetFieldValue(form, "pause") as CommandButton;
                if (pageCount < 7 || pages == null || pages.Count < 7 || nav == null || nav.Count < 7 ||
                    titleLabel == null || statusLabel == null || phaseLabel == null || detailLabel == null || pauseButton == null)
                    throw new InvalidOperationException("Unexpected settings form layout: pages=" + pageCount);
                Size initialClientSize = form.ClientSize;
                ContextMenuStrip trayMenu = GetFieldValue(tray, "menu") as ContextMenuStrip;
                bool menuFontsUniform = trayMenu != null;
                string menuFontDetail = "menu=missing";
                if (trayMenu != null)
                {
                    Font expectedMenuFont = trayMenu.Font;
                    int compatibleItems = 0;
                    System.Text.StringBuilder fontDetail = new System.Text.StringBuilder();
                    foreach (ToolStripItem menuEntry in trayMenu.Items)
                    {
                        if (menuEntry == null || menuEntry is ToolStripSeparator) continue;
                        Font itemFont = menuEntry.Font ?? trayMenu.Font;
                        fontDetail.Append(menuEntry.Text + "=" + itemFont.Name + "/" + itemFont.SizeInPoints.ToString("F1", CultureInfo.InvariantCulture) + "/" + itemFont.Style + ";");
                        compatibleItems++;
                        if (expectedMenuFont == null || itemFont.Name != expectedMenuFont.Name ||
                            Math.Abs(itemFont.SizeInPoints - expectedMenuFont.SizeInPoints) > 0.05f ||
                            itemFont.Style != expectedMenuFont.Style)
                        {
                            menuFontsUniform = false;
                        }
                    }
                    if (compatibleItems == 0) menuFontsUniform = false;
                    menuFontDetail = fontDetail.ToString();
                }
                AddCheck(checks, "tray_menu_font_uniform", menuFontsUniform, menuFontDetail);
                AddCheck(checks, "qa_isolation", AppEnvironment.TestMode, "testRoot=" + AppEnvironment.TestRoot + " output=" + outputDirectory);

                cliPath = runtime.CliScript;
                cliBackup = File.ReadAllBytes(cliPath);
                File.WriteAllText(cliPath, QaCliStubScript, new UTF8Encoding(true));
                File.WriteAllText(cliModeFile, "preview", new UTF8Encoding(false));
                if (File.Exists(cliCallLog)) File.Delete(cliCallLog);

                // 1. Real navigation clicks, page screenshots and navigation timing.
                string[] pageFiles = new string[]
                {
                    "qa-01-overview.png", "qa-02-queue.png", "qa-03-history.png", "qa-04-schedule.png",
                    "qa-05-safety.png", "qa-06-policy.png", "qa-07-about.png"
                };
                for (int i = 0; i < pageFiles.Length; i++)
                {
                    Stopwatch watch = Stopwatch.StartNew();
                    nav[i].PerformClick();
                    Application.DoEvents();
                    watch.Stop();
                    navTimes.Add(watch.Elapsed.TotalMilliseconds);
                    bool selectedOnly = true;
                    for (int j = 0; j < nav.Count; j++)
                        if (nav[j].Selected != (j == i)) selectedOnly = false;
                    if (!pages[i].Visible || !selectedOnly || !string.Equals(titleLabel.Text, ExpectedPageTitle(form, i), StringComparison.Ordinal))
                        throw new InvalidDataException("Navigation click failed for page " + i + ": visible=" + pages[i].Visible + " title=" + titleLabel.Text);
                    PumpEvents(120);
                    CaptureQaPage(form, outputDirectory, pageFiles[i], checkWindow, screenshots, paintIssues);
                    TraceFile(outputDirectory, "page " + i + " navMs=" + watch.Elapsed.TotalMilliseconds.ToString("F1", CultureInfo.InvariantCulture) +
                        " scale=" + Theme.Scale.ToString("F5", CultureInfo.InvariantCulture) + " client=" + form.ClientSize);
                }
                double navTotal = 0, navMax = 0;
                for (int i = 0; i < navTimes.Count; i++)
                {
                    navTotal += navTimes[i];
                    if (navTimes[i] > navMax) navMax = navTimes[i];
                }
                Dictionary<string, object> navMetrics = new Dictionary<string, object>();
                navMetrics["pageMs"] = navTimes.ToArray();
                navMetrics["averageMs"] = navTimes.Count == 0 ? 0 : navTotal / navTimes.Count;
                navMetrics["maxMs"] = navMax;
                timings["navigation"] = navMetrics;
                AddCheck(checks, "page_navigation_clicks", navMax < 2000,
                    string.Format(CultureInfo.InvariantCulture, "pages={0} avg={1:F1}ms max={2:F1}ms", pageFiles.Length, navTimes.Count == 0 ? 0 : navTotal / navTimes.Count, navMax));

                // 2. Refresh button and F5 hotkey.
                form.ShowPageForAutomation(0);
                Application.DoEvents();
                state = JsonUtil.ReadObject(runtime.StatePath);
                state["phase"] = "idle";
                state["lastPauseReasons"] = new object[0];
                JsonUtil.WriteObjectAtomic(runtime.StatePath, state);
                CommandButton refreshButton = FindVisibleCommandButton(form, null, "刷新");
                if (refreshButton == null) throw new InvalidOperationException("Refresh button was not found.");
                Stopwatch refreshWatch = Stopwatch.StartNew();
                refreshButton.PerformClick();
                Application.DoEvents();
                refreshWatch.Stop();
                timings["refreshButtonMs"] = refreshWatch.Elapsed.TotalMilliseconds;
                if (!string.Equals(phaseLabel.Text, "等待下一次维护", StringComparison.Ordinal))
                    throw new InvalidDataException("Refresh button did not reload state: phase=" + phaseLabel.Text);
                state = JsonUtil.ReadObject(runtime.StatePath);
                state["phase"] = "waiting_for_idle";
                JsonUtil.WriteObjectAtomic(runtime.StatePath, state);
                MethodInfo processCmdKey = typeof(SettingsForm).GetMethod("ProcessCmdKey", BindingFlags.Instance | BindingFlags.NonPublic);
                if (processCmdKey == null) throw new MissingMethodException("SettingsForm.ProcessCmdKey was not found.");
                Stopwatch f5Watch = Stopwatch.StartNew();
                object[] keyArgs = new object[] { new Message(), Keys.F5 };
                bool f5Handled = (bool)processCmdKey.Invoke(form, keyArgs);
                Application.DoEvents();
                f5Watch.Stop();
                timings["f5Ms"] = f5Watch.Elapsed.TotalMilliseconds;
                if (!f5Handled || !string.Equals(phaseLabel.Text, "等待电脑空闲", StringComparison.Ordinal))
                    throw new InvalidDataException("F5 refresh failed: handled=" + f5Handled + " phase=" + phaseLabel.Text);
                AddCheck(checks, "refresh_button_and_f5", true,
                    string.Format(CultureInfo.InvariantCulture, "button={0:F1}ms f5={1:F1}ms", refreshWatch.Elapsed.TotalMilliseconds, f5Watch.Elapsed.TotalMilliseconds));
                TraceFile(outputDirectory, "refresh ok scale=" + Theme.Scale.ToString("F5", CultureInfo.InvariantCulture) + " client=" + form.ClientSize);

                // 3. Pause/resume through the tray menu action, then restore after hide.
                ToolStripMenuItem pauseItem = GetFieldValue(tray, "pauseItem") as ToolStripMenuItem;
                if (pauseItem == null) throw new MissingFieldException("TrayApplicationContext.pauseItem was not found.");
                if (File.Exists(cliCallLog)) File.Delete(cliCallLog);
                TraceFile(outputDirectory, "pause click begin");
                MethodInfo refreshTrayMenu = FindMethod(typeof(TrayApplicationContext), "UpdateMenuState", 0, false);
                if (refreshTrayMenu != null) refreshTrayMenu.Invoke(tray, null);
                Application.DoEvents();
                Stopwatch pauseWatch = Stopwatch.StartNew();
                pauseItem.PerformClick();
                bool pauseOk = PumpUntil(delegate
                {
                    return SettingsForm.IsPaused(JsonUtil.ReadObject(runtime.ControlPath)) && !IsFormBusy(form) && pauseButton.Text == "恢复";
                }, 15000);
                pauseWatch.Stop();
                TraceFile(outputDirectory, "pause done ok=" + pauseOk + " calls=" + ReadAllTextIfExists(cliCallLog).Replace("\r", " ").Replace("\n", " | "));
                if (!pauseOk) throw new TimeoutException("Pause command did not update UI/control state.");
                if (!string.Equals(phaseLabel.Text, "自动维护已暂停", StringComparison.Ordinal) || !detailLabel.Text.StartsWith("手动恢复前", StringComparison.Ordinal))
                    throw new InvalidDataException("Paused overview text is wrong: phase=" + phaseLabel.Text + " detail=" + detailLabel.Text);
                string calls = ReadAllTextIfExists(cliCallLog);
                if (calls.IndexOf("pause", StringComparison.OrdinalIgnoreCase) < 0)
                    throw new InvalidDataException("Pause button did not invoke backend CLI: " + calls);
                timings["pauseMs"] = pauseWatch.Elapsed.TotalMilliseconds;
                if (refreshTrayMenu != null) refreshTrayMenu.Invoke(tray, null);
                Application.DoEvents();
                PumpUntil(delegate { return pauseItem.Enabled; }, 3000);
                Stopwatch resumeWatch = Stopwatch.StartNew();
                pauseItem.PerformClick();
                bool resumeOk = PumpUntil(delegate
                {
                    return !SettingsForm.IsPaused(JsonUtil.ReadObject(runtime.ControlPath)) && !IsFormBusy(form) && pauseButton.Text == "暂停";
                }, 15000);
                resumeWatch.Stop();
                TraceFile(outputDirectory, "resume done ok=" + resumeOk + " calls=" + ReadAllTextIfExists(cliCallLog).Replace("\r", " ").Replace("\n", " | "));
                if (!resumeOk) throw new TimeoutException("Resume command did not update UI/control state.");
                calls = ReadAllTextIfExists(cliCallLog);
                if (calls.IndexOf("resume", StringComparison.OrdinalIgnoreCase) < 0)
                    throw new InvalidDataException("Resume did not invoke backend CLI: " + calls);
                timings["resumeMs"] = resumeWatch.Elapsed.TotalMilliseconds;
                form.Hide();
                Application.DoEvents();
                if (form.Visible) throw new InvalidDataException("Settings form did not hide.");
                bool hiddenPauseOk;
                bool hiddenResumeOk;
                List<string> hiddenPauseDialogs = new List<string>();
                Dictionary<string, int> hiddenPauseButtons = new Dictionary<string, int>();
                hiddenPauseButtons["SilentUpdate"] = 1;
                using (DialogAutoPump auto = new DialogAutoPump(hiddenPauseButtons, null, outputDirectory))
                {
                    if (refreshTrayMenu != null) refreshTrayMenu.Invoke(tray, null);
                    Application.DoEvents();
                    PumpUntil(delegate { return pauseItem.Enabled; }, 3000);
                    pauseItem.PerformClick();
                    hiddenPauseOk = PumpUntil(delegate
                    {
                        return SettingsForm.IsPaused(JsonUtil.ReadObject(runtime.ControlPath)) && !IsFormBusy(form) && pauseButton.Text == "恢复";
                    }, 15000) && !form.Visible;
                    if (refreshTrayMenu != null) refreshTrayMenu.Invoke(tray, null);
                    Application.DoEvents();
                    PumpUntil(delegate { return pauseItem.Enabled; }, 3000);
                    pauseItem.PerformClick();
                    hiddenResumeOk = PumpUntil(delegate
                    {
                        return !SettingsForm.IsPaused(JsonUtil.ReadObject(runtime.ControlPath)) && !IsFormBusy(form) && pauseButton.Text == "暂停";
                    }, 15000) && !form.Visible;
                    hiddenPauseDialogs.AddRange(auto.Captured);
                }
                if (!hiddenPauseOk || !hiddenResumeOk || hiddenPauseDialogs.Count != 0)
                    throw new InvalidDataException("Normal hidden tray pause/resume failed or showed a dialog: pause=" + hiddenPauseOk +
                        " resume=" + hiddenResumeOk + " visible=" + form.Visible + " dialogs=" + hiddenPauseDialogs.Count);
                AddCheck(checks, "tray_hidden_pause_no_popup", true, "hidden normal tray pause/resume completed without showing the window or dialogs");
                Stopwatch restoreWatch = Stopwatch.StartNew();
                tray.ShowSettings();
                bool restored = PumpUntil(delegate { return form.Visible && form.WindowState != FormWindowState.Minimized; }, 5000);
                restoreWatch.Stop();
                if (!restored) throw new TimeoutException("Tray show signal did not restore the hidden settings form.");
                timings["restoreMs"] = restoreWatch.Elapsed.TotalMilliseconds;
                AddCheck(checks, "pause_resume_and_tray_restore", true,
                    string.Format(CultureInfo.InvariantCulture, "pause={0:F0}ms resume={1:F0}ms restore={2:F0}ms", pauseWatch.Elapsed.TotalMilliseconds, resumeWatch.Elapsed.TotalMilliseconds, restoreWatch.Elapsed.TotalMilliseconds));

                // 4. Simulated check preview through the real Check button.
                nav[0].PerformClick();
                Application.DoEvents();
                File.WriteAllText(cliModeFile, "preview", new UTF8Encoding(false));
                if (File.Exists(cliCallLog)) File.Delete(cliCallLog);
                CommandButton checkButton = FindVisibleCommandButton(form, "检查更新", null);
                if (checkButton == null) throw new MissingMemberException("Visible 检查更新 button was not found.");
                Stopwatch checkWatch = Stopwatch.StartNew();
                checkButton.PerformClick();
                bool previewOk = PumpUntil(delegate
                {
                    return pages[1].Visible && !IsFormBusy(form) && QueueRowCount(form) == 2 &&
                        ReadAllTextIfExists(cliCallLog).IndexOf("check --json", StringComparison.OrdinalIgnoreCase) >= 0;
                }, 15000);
                checkWatch.Stop();
                if (!previewOk) throw new TimeoutException("Simulated check preview did not populate the queue page.");
                string previewNote = QueueNoteText(form);
                if (QueueSelectableCount(form) != 1 || previewNote.IndexOf("检查完成", StringComparison.Ordinal) < 0 ||
                    previewNote.IndexOf("1 可更新", StringComparison.Ordinal) < 0 || previewNote.IndexOf("1 跳过", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Preview queue text/count mismatch: rows=" + QueueRowCount(form) + " selectable=" + QueueSelectableCount(form) + " note=" + previewNote);
                timings["checkPreviewMs"] = checkWatch.Elapsed.TotalMilliseconds;
                PumpEvents(80);
                CaptureQaPage(form, outputDirectory, "qa-11-check-preview.png", checkWindow, screenshots, paintIssues);
                AddCheck(checks, "check_preview_simulation", true,
                    string.Format(CultureInfo.InvariantCulture, "rows={0} selectable={1} elapsed={2:F0}ms note={3}", QueueRowCount(form), QueueSelectableCount(form), checkWatch.Elapsed.TotalMilliseconds, previewNote));

                // 4b. Queue selection automation: check/uncheck/select-all/non-selectable/command/refresh.
                Dictionary<string, object> selectionPlan = JsonUtil.ParseObject("{\"All\":[{\"Name\":\"Sample Updater\",\"Id\":\"QA.Sample.App\",\"Version\":\"1.0.0\",\"Available\":\"1.1.0\",\"Eligible\":true,\"Source\":\"winget\"},{\"Name\":\"Second Updater\",\"Id\":\"QA.Second.App\",\"Version\":\"2.0.0\",\"Available\":\"2.1.0\",\"Eligible\":true,\"Source\":\"winget\"},{\"Name\":\"Blocked Tool\",\"Id\":\"QA.Blocked.App\",\"Version\":\"3.0.0\",\"Available\":\"3.1.0\",\"Eligible\":false,\"Source\":\"winget\",\"Reason\":\"机器级安装\",\"ReasonCode\":\"scope_machine\"},{\"Name\":\"Invalid Tool\",\"Id\":\"Bad Id;rm\",\"Version\":\"4.0\",\"Available\":\"4.1\",\"Eligible\":true,\"Source\":\"winget\"}]}");
                QueueLoadPreview(form, selectionPlan);
                if (QueueRowCount(form) != 4 || QueueSelectableCount(form) != 2)
                    throw new InvalidDataException("Queue selection fixture mismatch: rows=" + QueueRowCount(form) + " selectable=" + QueueSelectableCount(form));
                if (!QueueRowSelectable(form, 0) || !QueueRowSelectable(form, 1) ||
                    QueueRowSelectable(form, 2) || QueueRowSelectable(form, 3))
                    throw new InvalidDataException("Queue selectable flags are wrong for eligible/skipped/invalid rows.");
                string selectionNote = QueueNoteText(form);
                if (selectionNote.IndexOf("2 可更新", StringComparison.Ordinal) < 0 ||
                    selectionNote.IndexOf("1 跳过", StringComparison.Ordinal) < 0 ||
                    selectionNote.IndexOf("1 不可升级", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Queue selection preview counts must match selectable rows: note=" + selectionNote);
                if (QueueSelectedCount(form) != 0 || QueueSelectAllState(form) != "Unchecked" || QueueUpdateEnabled(form))
                    throw new InvalidDataException("Queue should start with no selection and disabled update button.");
                if (!QueueSetRowChecked(form, 0, true) || !QueueRowChecked(form, 0) ||
                    QueueSelectedCount(form) != 1 || !QueueUpdateEnabled(form) ||
                    QueueSelectAllState(form) != "Indeterminate" || QueueSelectionText(form).IndexOf("已选 1 / 2", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Checking one eligible row did not update selection state: " + QueueSelectionText(form));
                string selectedCommand, selectedError;
                if (!QueueBuildSelectedCommand(form, out selectedCommand, out selectedError) ||
                    selectedCommand != "update --id QA.Sample.App --json" || !string.IsNullOrEmpty(selectedError))
                    throw new InvalidDataException("Selected update command mismatch: " + selectedCommand + " error=" + selectedError);
                if (!QueueToggleRow(form, 0) || QueueRowChecked(form, 0) ||
                    QueueSelectedCount(form) != 0 || QueueUpdateEnabled(form))
                    throw new InvalidDataException("Unchecking the row did not clear selection.");
                if (QueueBuildSelectedCommand(form, out selectedCommand, out selectedError) || selectedError.IndexOf("请先勾选", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Empty selection should reject command generation.");
                if (QueueSetRowChecked(form, 2, true) || QueueRowChecked(form, 2) ||
                    QueueToggleRow(form, 3) || QueueRowChecked(form, 3))
                    throw new InvalidDataException("Skipped or invalid-ID rows must not be selectable.");
                QueueSelectAll(form, true);
                if (QueueSelectedCount(form) != 2 || !QueueRowChecked(form, 0) || !QueueRowChecked(form, 1) ||
                    QueueRowChecked(form, 2) || QueueRowChecked(form, 3) || QueueSelectAllState(form) != "Checked" ||
                    !QueueUpdateEnabled(form))
                    throw new InvalidDataException("Select-all did not select exactly the two eligible valid rows.");
                if (QueueSelectionText(form) != "已选 2 / 2 项")
                    throw new InvalidDataException("Select-all selection text mismatch: " + QueueSelectionText(form));
                if (!QueueBuildSelectedCommand(form, out selectedCommand, out selectedError) ||
                    selectedCommand != "update --id QA.Sample.App --id QA.Second.App --json" || !string.IsNullOrEmpty(selectedError))
                    throw new InvalidDataException("Multi-select update command mismatch: " + selectedCommand + " error=" + selectedError);
                PumpEvents(60);
                CaptureQaPage(form, outputDirectory, "qa-11a-queue-selection.png", checkWindow, screenshots, paintIssues);
                if (!QueueToggleRow(form, 1) || QueueSelectedCount(form) != 1 ||
                    QueueSelectAllState(form) != "Indeterminate" ||
                    !QueueBuildSelectedCommand(form, out selectedCommand, out selectedError) ||
                    selectedCommand != "update --id QA.Sample.App --json")
                    throw new InvalidDataException("Partial uncheck did not update indeterminate state/command.");
                string invalidCommand, invalidError;
                bool invalidAccepted = QueueBuildCommandForIds(new string[] { "QA.Good.App", "bad id;rm" }, out invalidCommand, out invalidError);
                if (invalidAccepted || !string.IsNullOrEmpty(invalidCommand) || invalidError.IndexOf("软件 ID 无效或不安全", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Unsafe package ID was not rejected by command builder.");
                if (!QueueSetRowChecked(form, 1, true) || QueueSelectedCount(form) != 2)
                    throw new InvalidDataException("Checking the second eligible row failed.");
                QueueSelectAll(form, false);
                if (QueueSelectedCount(form) != 0 || QueueSelectAllState(form) != "Unchecked" || QueueUpdateEnabled(form))
                    throw new InvalidDataException("Select-all clear did not reset selection state.");
                QueueSelectAll(form, true);
                QueueRefreshAfterOperation(form);
                string refreshedQueueNote = QueueNoteText(form);
                if (QueueSelectedCount(form) != 0 || QueueRowCount(form) != 1 || QueueUpdateEnabled(form) ||
                    QueueSelectAllState(form) != "Unchecked" || refreshedQueueNote.IndexOf("升级操作已结束", StringComparison.Ordinal) < 0 ||
                    refreshedQueueNote.IndexOf("共 1 项待处理", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Queue refresh after operation did not clear selection/reload pending queue: rows=" +
                        QueueRowCount(form) + " selected=" + QueueSelectedCount(form) + " note=" + refreshedQueueNote);
                AddCheck(checks, "queue_selection_automation", true,
                    "check/uncheck/toggle/select-all/non-selectable/invalid-id/command/refresh verified on 4 preview rows");

                // 4c. Partial source failure notice (inline in isolated test mode; no modal).
                nav[0].PerformClick();
                Application.DoEvents();
                File.WriteAllText(cliModeFile, "partial", new UTF8Encoding(false));
                if (File.Exists(cliCallLog)) File.Delete(cliCallLog);
                checkButton = FindVisibleCommandButton(form, "检查更新", null);
                if (checkButton == null) throw new MissingMemberException("Visible 检查更新 button was not found for partial-source test.");
                checkButton.PerformClick();
                bool partialOk = PumpUntil(delegate
                {
                    return pages[1].Visible && !IsFormBusy(form) &&
                        ReadAllTextIfExists(cliCallLog).IndexOf("check --json", StringComparison.OrdinalIgnoreCase) >= 0 &&
                        QueueNoteText(form).IndexOf("部分来源检查失败", StringComparison.Ordinal) >= 0;
                }, 15000);
                if (!partialOk) throw new TimeoutException("Partial source failure notice did not appear.");
                string partialNote = QueueNoteText(form);
                if (partialNote.IndexOf("仅显示可用结果", StringComparison.Ordinal) < 0 ||
                    partialNote.IndexOf("需先在 WinGet 接受来源协议", StringComparison.Ordinal) < 0 ||
                    partialNote.IndexOf("检查超时", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Partial source note is missing actionable detail: " + partialNote);
                string describedErrors = SettingsForm.AutomationDescribeDiscoveryErrors("msstore:agreement_required;winget:timeout");
                if (describedErrors.IndexOf("来源 msstore", StringComparison.Ordinal) < 0 ||
                    describedErrors.IndexOf("检查超时", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Discovery error formatter lacks source detail: " + describedErrors);
                PumpEvents(60);
                CaptureQaPage(form, outputDirectory, "qa-11b-partial-warning.png", checkWindow, screenshots, paintIssues);
                AddCheck(checks, "partial_source_failure_hint", true, "inline=" + partialNote);

                // 5. Simulated check failure: dialog must be shown once and the UI must recover.
                nav[0].PerformClick();
                Application.DoEvents();
                File.WriteAllText(cliModeFile, "fail", new UTF8Encoding(false));
                if (File.Exists(cliCallLog)) File.Delete(cliCallLog);
                checkButton = FindVisibleCommandButton(form, "检查更新", null);
                if (checkButton == null) throw new MissingMemberException("Visible 检查更新 button was not found for failure test.");
                Dictionary<string, int> failButtons = new Dictionary<string, int>();
                failButtons["SilentUpdate"] = 1;
                Dictionary<string, string> failHints = new Dictionary<string, string>();
                failHints["SilentUpdate"] = "QA_SIMULATED_CHECK_FAILURE";
                List<string> failDialogs = new List<string>();
                Stopwatch failWatch = Stopwatch.StartNew();
                using (DialogAutoPump auto = new DialogAutoPump(failButtons, failHints, outputDirectory))
                {
                    TraceFile(outputDirectory, "check failure click begin");
                    checkButton.PerformClick();
                    bool failedOk = PumpUntil(delegate
                    {
                        return !IsFormBusy(form) && auto.Captured.Count >= 1 &&
                            ReadAllTextIfExists(cliCallLog).IndexOf("check --json", StringComparison.OrdinalIgnoreCase) >= 0;
                    }, 15000);
                    failWatch.Stop();
                    failDialogs.AddRange(auto.Captured);
                    TraceFile(outputDirectory, "check failure done ok=" + failedOk + " captured=" + auto.Captured.Count + " busy=" + IsFormBusy(form));
                    if (!failedOk) throw new TimeoutException("Simulated check failure did not show a recoverable dialog.");
                }
                string failText = string.Join("\n", failDialogs.ToArray());
                if (failText.IndexOf("QA_SIMULATED_CHECK_FAILURE", StringComparison.OrdinalIgnoreCase) < 0)
                    throw new InvalidDataException("Check failure dialog did not include backend error: " + failText);
                dialogCaptures.AddRange(failDialogs);
                PumpEvents(120);
                if (IsFormBusy(form) || !AllActionButtonsEnabled(form))
                    throw new InvalidDataException("UI did not recover after check failure: busy=" + IsFormBusy(form));
                timings["checkFailureMs"] = failWatch.Elapsed.TotalMilliseconds;
                AddCheck(checks, "check_failure_simulation", true,
                    string.Format(CultureInfo.InvariantCulture, "dialog={0} elapsed={1:F0}ms", failText.Replace("\r", " ").Replace("\n", " "), failWatch.Elapsed.TotalMilliseconds));

                // 6. Simulated immediate maintenance via update --json and inline Chinese feedback (no raw JSON dialog).
                Dictionary<string, int> updateButtons = new Dictionary<string, int>();
                updateButtons["立即维护"] = 1;
                Dictionary<string, string> updateHints = new Dictionary<string, string>();
                updateHints["立即维护"] = "跳过空闲等待";

                File.WriteAllText(cliModeFile, "update_ok", new UTF8Encoding(false));
                if (File.Exists(cliCallLog)) File.Delete(cliCallLog);
                CommandButton updateButton = FindVisibleCommandButton(form, "立即维护", null);
                if (updateButton == null) throw new MissingMemberException("Visible 立即维护 button was not found.");
                List<string> updateDialogs = new List<string>();
                Stopwatch updateWatch = Stopwatch.StartNew();
                using (DialogAutoPump auto = new DialogAutoPump(updateButtons, updateHints, outputDirectory))
                {
                    TraceFile(outputDirectory, "maintenance success click begin");
                    updateButton.PerformClick();
                    bool updatedOk = PumpUntil(delegate
                    {
                        return !IsFormBusy(form) && auto.Captured.Count >= 1 &&
                            ReadAllTextIfExists(cliCallLog).IndexOf("update --json", StringComparison.OrdinalIgnoreCase) >= 0 &&
                            GetCommandNoticeText(form).IndexOf("维护结果：全部成功", StringComparison.Ordinal) >= 0;
                    }, 20000);
                    updateWatch.Stop();
                    updateDialogs.AddRange(auto.Captured);
                    TraceFile(outputDirectory, "maintenance success done ok=" + updatedOk + " captured=" + auto.Captured.Count +
                        " busy=" + IsFormBusy(form) + " notice=" + GetCommandNoticeText(form).Replace("\r", " ").Replace("\n", " | "));
                    if (!updatedOk) throw new TimeoutException("Simulated maintenance success did not show inline Chinese feedback.");
                }
                if (updateDialogs.Count != 1)
                    throw new InvalidDataException("Maintenance success should show only the confirmation dialog, got " + updateDialogs.Count + " dialog(s).");
                string successNotice = GetCommandNoticeText(form);
                if (successNotice.IndexOf("已处理 1 项：成功 1，失败 0，待处理 0。", StringComparison.Ordinal) < 0 ||
                    successNotice.IndexOf("项目：Sample Updater 成功", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Maintenance success feedback missing Chinese counts/item: " + successNotice);
                if (successNotice.IndexOf("{", StringComparison.Ordinal) >= 0 || successNotice.IndexOf("}", StringComparison.Ordinal) >= 0 ||
                    successNotice.IndexOf("\"Outcome\"", StringComparison.Ordinal) >= 0 || successNotice.IndexOf("\"Items\"", StringComparison.Ordinal) >= 0 ||
                    successNotice.IndexOf("\"", StringComparison.Ordinal) >= 0)
                    throw new InvalidDataException("Maintenance success notice leaked raw JSON: " + successNotice);
                if (GetCommandNoticeColor(form).ToArgb() != Theme.Green.ToArgb())
                    throw new InvalidDataException("Maintenance success notice color should be green: " + GetCommandNoticeColor(form));
                if (detailLabel.Text.IndexOf("维护结果：全部成功", StringComparison.Ordinal) < 0 || statusLabel.Text.IndexOf("维护结果：全部成功", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Maintenance success headline was not reflected in state labels: detail=" + detailLabel.Text + " status=" + statusLabel.Text);
                dialogCaptures.AddRange(updateDialogs);
                timings["maintenanceMs"] = updateWatch.Elapsed.TotalMilliseconds;
                PumpEvents(100);
                CaptureQaPage(form, outputDirectory, "qa-12-after-maintenance.png", checkWindow, screenshots, paintIssues);
                AddCheck(checks, "maintenance_success_feedback", true,
                    string.Format(CultureInfo.InvariantCulture, "dialogs={0} elapsed={1:F0}ms notice={2}", updateDialogs.Count, updateWatch.Elapsed.TotalMilliseconds, successNotice.Replace("\r", " ").Replace("\n", " | ")));

                File.WriteAllText(cliModeFile, "update_partial", new UTF8Encoding(false));
                if (File.Exists(cliCallLog)) File.Delete(cliCallLog);
                updateButton = FindVisibleCommandButton(form, "立即维护", null);
                if (updateButton == null) throw new MissingMemberException("Visible 立即维护 button was not found for partial maintenance.");
                List<string> partialDialogs = new List<string>();
                Stopwatch partialWatch = Stopwatch.StartNew();
                using (DialogAutoPump auto = new DialogAutoPump(updateButtons, updateHints, outputDirectory))
                {
                    TraceFile(outputDirectory, "maintenance partial click begin");
                    updateButton.PerformClick();
                    bool partialMaintenanceOk = PumpUntil(delegate
                    {
                        return !IsFormBusy(form) && auto.Captured.Count >= 1 &&
                            ReadAllTextIfExists(cliCallLog).IndexOf("update --json", StringComparison.OrdinalIgnoreCase) >= 0 &&
                            GetCommandNoticeText(form).IndexOf("维护结果：部分成功", StringComparison.Ordinal) >= 0;
                    }, 20000);
                    partialWatch.Stop();
                    partialDialogs.AddRange(auto.Captured);
                    TraceFile(outputDirectory, "maintenance partial done ok=" + partialMaintenanceOk + " captured=" + auto.Captured.Count +
                        " busy=" + IsFormBusy(form) + " notice=" + GetCommandNoticeText(form).Replace("\r", " ").Replace("\n", " | "));
                    if (!partialMaintenanceOk) throw new TimeoutException("Simulated partial maintenance did not show inline Chinese feedback.");
                }
                if (partialDialogs.Count != 1)
                    throw new InvalidDataException("Partial maintenance should show only the confirmation dialog, got " + partialDialogs.Count + " dialog(s).");
                string partialNotice = GetCommandNoticeText(form);
                if (partialNotice.IndexOf("已处理 2 项：成功 1，失败 1，待处理 1。", StringComparison.Ordinal) < 0 ||
                    partialNotice.IndexOf("跳过：Blocked Tool", StringComparison.Ordinal) < 0 ||
                    partialNotice.IndexOf("机器级安装", StringComparison.Ordinal) < 0 ||
                    partialNotice.IndexOf("Obsidian 失败：模拟安装失败", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Partial maintenance Chinese feedback missing failure/skip detail: " + partialNotice);
                string[] forbiddenPartial = new string[] { "{", "}", "\"Outcome\"", "\"Items\"", "\"Skipped\"", "\"", "全部成功", "最新", "没有可自动更新的软件", "当前无需维护" };
                for (int i = 0; i < forbiddenPartial.Length; i++)
                {
                    if (partialNotice.IndexOf(forbiddenPartial[i], StringComparison.Ordinal) >= 0)
                        throw new InvalidDataException("Partial maintenance notice contained forbidden success/raw text '" + forbiddenPartial[i] + "': " + partialNotice);
                }
                if (GetCommandNoticeColor(form).ToArgb() != Theme.Red.ToArgb())
                    throw new InvalidDataException("Partial maintenance notice color should be red: " + GetCommandNoticeColor(form));
                if (detailLabel.Text.IndexOf("维护结果：部分成功", StringComparison.Ordinal) < 0 || statusLabel.Text.IndexOf("维护结果：部分成功", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Partial maintenance headline was not reflected in state labels: detail=" + detailLabel.Text + " status=" + statusLabel.Text);
                dialogCaptures.AddRange(partialDialogs);
                timings["maintenancePartialMs"] = partialWatch.Elapsed.TotalMilliseconds;
                PumpEvents(100);
                CaptureQaPage(form, outputDirectory, "qa-12b-maintenance-partial.png", checkWindow, screenshots, paintIssues);
                AddCheck(checks, "maintenance_partial_feedback", true,
                    string.Format(CultureInfo.InvariantCulture, "dialogs={0} elapsed={1:F0}ms notice={2}", partialDialogs.Count, partialWatch.Elapsed.TotalMilliseconds, partialNotice.Replace("\r", " ").Replace("\n", " | ")));
                MethodInfo clearNotice = FindMethod(typeof(SettingsForm), "ClearCommandNotice", 0, false);
                if (clearNotice != null) clearNotice.Invoke(form, null);
                MethodInfo refreshAfterNotice = FindMethod(typeof(SettingsForm), "RefreshCurrent", 0, false);
                if (refreshAfterNotice != null) refreshAfterNotice.Invoke(form, null);
                Application.DoEvents();

                // 7. Settings through the real Save/Reload buttons, including external change rollback and reload confirmation.
                nav[3].PerformClick();
                Application.DoEvents();
                NumericUpDown idleBox = FindByAccessibleName(pages[3], "空闲等待（分钟）") as NumericUpDown;
                Label saveNote = GetSaveNote(form, 3);
                if (idleBox == null || saveNote == null) throw new InvalidOperationException("Idle minutes field or save note was not found.");
                idleBox.Value = 33;
                Application.DoEvents();
                if (saveNote.Text.IndexOf("未保存", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Editing idle minutes did not show unsaved indicator: " + saveNote.Text);
                CommandButton saveButton = FindVisibleCommandButton(pages[3], "保存设置", null);
                if (saveButton == null) throw new MissingMemberException("Visible 保存设置 button was not found.");
                Stopwatch saveWatch = Stopwatch.StartNew();
                saveButton.PerformClick();
                bool savedOk = PumpUntil(delegate
                {
                    return !IsFormBusy(form) && (saveNote.Text.IndexOf("已保存", StringComparison.Ordinal) >= 0 || saveNote.Text.IndexOf("保存未完成", StringComparison.Ordinal) >= 0);
                }, 30000);
                saveWatch.Stop();
                if (!savedOk || saveNote.Text.IndexOf("设置已保存", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Settings save through UI failed: note=" + saveNote.Text);
                Dictionary<string, object> savedConfig = JsonUtil.ReadObject(runtime.ConfigPath);
                double savedIdle = JsonUtil.GetDouble(JsonUtil.GetDict(savedConfig, "monitor"), "idleThresholdMinutes", 0);
                if (Math.Abs(savedIdle - 33.0) > 0.01)
                    throw new InvalidDataException("Saved idle threshold mismatch: " + savedIdle);
                timings["settingsSaveMs"] = saveWatch.Elapsed.TotalMilliseconds;

                idleBox = FindByAccessibleName(pages[3], "空闲等待（分钟）") as NumericUpDown;
                if (idleBox == null) throw new InvalidOperationException("Idle minutes field disappeared after save.");
                idleBox.Value = 34;
                Application.DoEvents();
                File.AppendAllText(runtime.ConfigPath, Environment.NewLine, new UTF8Encoding(false));
                Dictionary<string, int> saveErrorButtons = new Dictionary<string, int>();
                saveErrorButtons["SilentUpdate"] = 1;
                Dictionary<string, string> saveErrorHints = new Dictionary<string, string>();
                saveErrorHints["SilentUpdate"] = "配置文件已在其他位置修改";
                List<string> saveErrorDialogs = new List<string>();
                Stopwatch externalWatch = Stopwatch.StartNew();
                using (DialogAutoPump auto = new DialogAutoPump(saveErrorButtons, saveErrorHints, outputDirectory))
                {
                    saveButton.PerformClick();
                    bool externalRejected = PumpUntil(delegate
                    {
                        return !IsFormBusy(form) && auto.Captured.Count >= 1 &&
                            (saveNote.Text.IndexOf("保存未完成", StringComparison.Ordinal) >= 0 || saveNote.Text.IndexOf("已保存", StringComparison.Ordinal) >= 0);
                    }, 30000);
                    externalWatch.Stop();
                    saveErrorDialogs.AddRange(auto.Captured);
                    if (!externalRejected) throw new InvalidDataException("External config change save did not show feedback: note=" + saveNote.Text);
                }
                dialogCaptures.AddRange(saveErrorDialogs);
                if (saveNote.Text.IndexOf("保存未完成", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("External config change was not rejected in UI: note=" + saveNote.Text);
                string saveErrorText = string.Join("\n", saveErrorDialogs.ToArray());
                if (saveErrorText.IndexOf("配置文件已在其他位置修改", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("External config change warning text mismatch: " + saveErrorText);
                double idleAfterExternal = JsonUtil.GetDouble(JsonUtil.GetDict(JsonUtil.ReadObject(runtime.ConfigPath), "monitor"), "idleThresholdMinutes", 0);
                if (Math.Abs(idleAfterExternal - 33.0) > 0.01)
                    throw new InvalidDataException("Rejected external-change save still modified config: " + idleAfterExternal);
                TraceFile(outputDirectory, "settings external reject save=" + saveWatch.ElapsedMilliseconds + "ms reject=" + externalWatch.ElapsedMilliseconds + "ms dialogs=" + saveErrorDialogs.Count);

                CommandButton reloadButton = FindVisibleCommandButton(pages[3], "重新载入", null);
                if (reloadButton == null) throw new MissingMemberException("Visible 重新载入 button was not found.");
                Dictionary<string, int> reloadButtons = new Dictionary<string, int>();
                reloadButtons["重新载入"] = 6;
                Dictionary<string, string> reloadHints = new Dictionary<string, string>();
                reloadHints["重新载入"] = "重新载入会放弃";
                List<string> reloadDialogs = new List<string>();
                Stopwatch reloadWatch = Stopwatch.StartNew();
                using (DialogAutoPump auto = new DialogAutoPump(reloadButtons, reloadHints, outputDirectory))
                {
                    reloadButton.PerformClick();
                    bool reloadedOk = PumpUntil(delegate
                    {
                        return !IsFormBusy(form) && auto.Captured.Count >= 1 && saveNote.Text.IndexOf("周期生效", StringComparison.Ordinal) >= 0;
                    }, 15000);
                    reloadWatch.Stop();
                    reloadDialogs.AddRange(auto.Captured);
                    if (!reloadedOk) throw new TimeoutException("Reload confirmation did not restore the saved settings.");
                }
                dialogCaptures.AddRange(reloadDialogs);
                idleBox = FindByAccessibleName(pages[3], "空闲等待（分钟）") as NumericUpDown;
                if (idleBox == null || idleBox.Value != 33m)
                    throw new InvalidDataException("Reload did not discard unsaved value: " + (idleBox == null ? "missing" : idleBox.Value.ToString(CultureInfo.InvariantCulture)));
                timings["externalRejectMs"] = externalWatch.Elapsed.TotalMilliseconds;
                timings["reloadMs"] = reloadWatch.Elapsed.TotalMilliseconds;
                AddCheck(checks, "settings_ui_save_reload", true,
                    string.Format(CultureInfo.InvariantCulture, "save={0:F0}ms reject={1:F0}ms reload={2:F0}ms", saveWatch.Elapsed.TotalMilliseconds, externalWatch.Elapsed.TotalMilliseconds, reloadWatch.Elapsed.TotalMilliseconds));

                // 8. Load error state, invalid config recovery and bootstrap failure state.
                byte[] configBackup = File.ReadAllBytes(runtime.ConfigPath);
                File.WriteAllText(runtime.ConfigPath, "{ invalid json", new UTF8Encoding(false));
                form.ReloadForAutomation();
                Application.DoEvents();
                saveNote = GetSaveNote(form, 3);
                if (saveNote == null || saveNote.Text.IndexOf("无法载入配置", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Invalid config did not render a load error: " + (saveNote == null ? "missing" : saveNote.Text));
                bool badSave = form.AutomationSaveSettings();
                string badSaveError = form.AutomationLastSaveError ?? "";
                if (badSave || badSaveError.IndexOf("not loaded", StringComparison.OrdinalIgnoreCase) < 0)
                    throw new InvalidDataException("Saving while config is unloaded should fail cleanly: ok=" + badSave + " error=" + badSaveError);
                CaptureQaPage(form, outputDirectory, "qa-13-config-error.png", checkWindow, screenshots, paintIssues);
                File.WriteAllBytes(runtime.ConfigPath, configBackup);
                form.ReloadForAutomation();
                Application.DoEvents();
                saveNote = GetSaveNote(form, 3);
                if (saveNote == null || saveNote.Text.IndexOf("周期生效", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Config recovery failed: " + (saveNote == null ? "missing" : saveNote.Text));
                AddCheck(checks, "config_error_recovery", true, "invalid config blocked save and recovered after restore");

                form.ShowPageForAutomation(0);
                state = JsonUtil.ReadObject(runtime.StatePath);
                state["phase"] = "config_error";
                state["lastPauseReasons"] = new object[0];
                JsonUtil.WriteObjectAtomic(runtime.StatePath, state);
                CommandButton refreshButton2 = FindVisibleCommandButton(form, null, "刷新");
                if (refreshButton2 == null) throw new MissingMemberException("Refresh button was not found after reload.");
                refreshButton2.PerformClick();
                Application.DoEvents();
                if (!string.Equals(phaseLabel.Text, "配置错误", StringComparison.Ordinal) || detailLabel.Text.IndexOf("打开配置文件", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("State config_error did not render expected text: phase=" + phaseLabel.Text + " detail=" + detailLabel.Text);
                CaptureQaPage(form, outputDirectory, "qa-14-state-error.png", checkWindow, screenshots, paintIssues);

                form.OnBootstrapCompleted(false, "QA_SIMULATED_BOOTSTRAP_FAILURE");
                Application.DoEvents();
                if (!string.Equals(phaseLabel.Text, "后台启动失败", StringComparison.Ordinal) || detailLabel.Text.IndexOf("QA_SIMULATED_BOOTSTRAP_FAILURE", StringComparison.Ordinal) < 0)
                    throw new InvalidDataException("Bootstrap failure did not render expected text: phase=" + phaseLabel.Text + " detail=" + detailLabel.Text);
                if (AllActionButtonsEnabled(form))
                    throw new InvalidDataException("Action buttons should be disabled after bootstrap failure.");
                CaptureQaPage(form, outputDirectory, "qa-15-bootstrap-error.png", checkWindow, screenshots, paintIssues);
                form.ReloadForAutomation();
                Application.DoEvents();
                if (!IsFormReady(form) || !AllActionButtonsEnabled(form))
                    throw new InvalidDataException("Form did not recover after bootstrap failure.");
                AddCheck(checks, "error_states_render", true, "config_error, load error and bootstrap failure rendered and recovered");

                form.Hide();
                Application.DoEvents();
                if (form.Visible) throw new InvalidDataException("Settings form did not hide before hidden warning check.");
                MethodInfo warnMethod = FindMethod(typeof(SettingsForm), "Warn", 1, false);
                if (warnMethod == null) throw new MissingMethodException("SettingsForm.Warn was not found.");
                Dictionary<string, int> warnButtons = new Dictionary<string, int>();
                warnButtons["SilentUpdate"] = 1;
                Dictionary<string, string> warnHints = new Dictionary<string, string>();
                warnHints["SilentUpdate"] = "QA_HIDDEN_WARN_VISIBLE";
                List<string> warnDialogs = new List<string>();
                using (DialogAutoPump auto = new DialogAutoPump(warnButtons, warnHints, outputDirectory))
                {
                    warnMethod.Invoke(form, new object[] { "QA_HIDDEN_WARN_VISIBLE：隐藏窗口警告应恢复可见窗口" });
                    warnDialogs.AddRange(auto.Captured);
                }
                bool warningRestored = form.Visible && form.WindowState != FormWindowState.Minimized;
                bool warningCaptured = warnDialogs.Count == 1 && warnDialogs[0].IndexOf("QA_HIDDEN_WARN_VISIBLE", StringComparison.Ordinal) >= 0;
                if (!warningRestored || !warningCaptured)
                    throw new InvalidDataException("Hidden warning was not visible: visible=" + form.Visible + " dialogs=" + warnDialogs.Count);
                AddCheck(checks, "hidden_warning_restores_owner", true, "hidden form restored before showing the warning dialog");

                form.ShowPageForAutomation(0);
                Application.DoEvents();
                MethodInfo readStatusMethod = FindMethod(typeof(SettingsForm), "ReadStatus", 0, false);
                if (readStatusMethod == null) throw new MissingMethodException("SettingsForm.ReadStatus was not found.");
                string originalRoot = runtime.RootPath;
                string badRoot = originalRoot + "\0invalid";
                bool invalidHistoryPathThrows = false;
                try { File.GetLastWriteTimeUtc(Path.Combine(badRoot, "history.json")); }
                catch { invalidHistoryPathThrows = true; }
                try
                {
                    runtime.RootPath = badRoot;
                    try { readStatusMethod.Invoke(form, null); }
                    catch (TargetInvocationException tie)
                    {
                        throw new InvalidDataException("ReadStatus escaped invalid history timestamp: " +
                            (tie.InnerException == null ? tie.Message : tie.InnerException.Message));
                    }
                }
                finally { runtime.RootPath = originalRoot; }
                form.ShowPageForAutomation(0);
                Application.DoEvents();
                if (!invalidHistoryPathThrows)
                    throw new InvalidDataException("Invalid history path did not reproduce a timestamp exception.");
                AddCheck(checks, "history_timestamp_timer_safe", true, "invalid history timestamp stayed contained in ReadStatus");

                string signalDetail;
                bool signalOk = VerifySecondInstanceSignals(out signalDetail);
                AddCheck(checks, "second_instance_tray_silent", signalOk, signalDetail);
                TraceFile(outputDirectory, "second instance signal test ok=" + signalOk + " detail=" + signalDetail);

                state = JsonUtil.ReadObject(runtime.StatePath);
                state["phase"] = "waiting_for_idle";
                state["lastPauseReasons"] = new object[0];
                JsonUtil.WriteObjectAtomic(runtime.StatePath, state);
                refreshButton2 = FindVisibleCommandButton(form, null, "刷新");
                if (refreshButton2 != null) refreshButton2.PerformClick();
                Application.DoEvents();

                // 9. Size, scaling and layout audit across compact/default/wide sizes and every page.
                Size compact = new Size(Theme.P(912), Theme.P(560));
                wideClientSize = FitOnScreen(form, new Size(Theme.P(1300), Theme.P(790)));
                Size[] sizes = new Size[] { compact, initialClientSize, wideClientSize };
                string[] sizeNames = new string[] { "compact", "default", "wide" };
                for (int s = 0; s < sizes.Length; s++)
                {
                    form.ClientSize = sizes[s];
                    Application.DoEvents();
                    PumpEvents(100);
                    for (int i = 0; i < pageFiles.Length; i++)
                    {
                        nav[i].PerformClick();
                        Application.DoEvents();
                        PumpEvents(40);
                        AuditLayout(form, i, sizeNames[s], layoutIssues);
                        if (s == 0 && i == 0)
                        {
                            CaptureQaPage(form, outputDirectory, "qa-16-overview-compact.png", checkWindow, screenshots, paintIssues);
                        }
                        if (s == 0 && i == 3)
                        {
                            CaptureQaPage(form, outputDirectory, "qa-17-schedule-compact.png", checkWindow, screenshots, paintIssues);
                        }
                        if (s == 2 && i == 0)
                        {
                            CaptureQaPage(form, outputDirectory, "qa-18-overview-wide.png", checkWindow, screenshots, paintIssues);
                        }
                    }
                }
                form.ClientSize = initialClientSize;
                Application.DoEvents();
                PumpEvents(100);
                nav[0].PerformClick();
                Application.DoEvents();
                PumpEvents(80);
                AddCheck(checks, "layout_size_audit", layoutIssues.Count == 0,
                    layoutIssues.Count == 0
                        ? string.Format(CultureInfo.InvariantCulture, "7 pages x 3 sizes ok; compact={0}x{1} default={2}x{3} wide={4}x{5}", compact.Width, compact.Height, initialClientSize.Width, initialClientSize.Height, wideClientSize.Width, wideClientSize.Height)
                        : "issues=" + layoutIssues.Count + "; " + string.Join(" ; ", layoutIssues.Take(5).ToArray()));

                // 10. Light/dark theme palette, native theme switch and contrast checks.
                object hostLight = null;
                try
                {
                    using (RegistryKey key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", false))
                        if (key != null) hostLight = key.GetValue("AppsUseLightTheme");
                }
                catch { }
                themeInfo["hostAppsUseLightTheme"] = hostLight == null ? "unknown" : hostLight;
                object initialDarkValue = null;
                TryGetFieldValue(typeof(Theme), "isDark", out initialDarkValue);
                themeInfo["initialIsDark"] = initialDarkValue ?? "unknown";
                themeInfo["initialHighContrast"] = SystemInformation.HighContrast;
                double lightMin;
                string lightDetail;
                bool lightOk = PaletteContrastOk(out lightMin, out lightDetail);
                themeInfo["lightContrastMin"] = lightMin;
                themeInfo["lightContrast"] = lightDetail;
                bool darkOk = false;
                bool darkGridResult = false;
                string darkGridResultDetail = "dark grid test skipped";
                string darkDetail = "dark hooks unavailable";
                double darkMin = 0;
                FieldInfo isDarkField = typeof(Theme).GetField("isDark", BindingFlags.Static | BindingFlags.NonPublic);
                MethodInfo applyPalette = typeof(Theme).GetMethod("ApplyPalette", BindingFlags.Static | BindingFlags.NonPublic);
                MethodInfo snapshotRoles = FindMethod(typeof(Theme), "SnapshotRoles", 0, true);
                MethodInfo refreshTracked = FindMethod(typeof(Theme), "RefreshTracked", 1, true);
                if (isDarkField != null && applyPalette != null)
                {
                    bool originalDark = (bool)isDarkField.GetValue(null);
                    bool darkApplied = false;
                    bool darkPaintOk = false;
                    bool darkGridOk = false;
                    string darkGridDetail = "";
                    string darkError = "";
                    List<string> darkShots = new List<string>();
                    try
                    {
                        Theme.ApplyTheme(form);
                        object lightRoles = snapshotRoles != null ? snapshotRoles.Invoke(null, null) : null;
                        isDarkField.SetValue(null, true);
                        applyPalette.Invoke(null, null);
                        if (lightRoles != null && refreshTracked != null) refreshTracked.Invoke(null, new object[] { lightRoles });
                        else Theme.ApplyTheme(form);
                        form.Refresh();
                        PumpEvents(150);
                        bool darkFlag = (bool)isDarkField.GetValue(null);
                        darkApplied = darkFlag && RelativeLuminance(Theme.Surface) < 0.25 && RelativeLuminance(Theme.Ink) > 0.45 &&
                            form.BackColor.ToArgb() == Theme.Background.ToArgb();
                        double darkMinLocal;
                        darkDetail = "";
                        darkOk = PaletteContrastOk(out darkMinLocal, out darkDetail);
                        darkMin = darkMinLocal;
                        darkGridOk = true;
                        string[] gridNames = new string[] { "recent", "historyGrid", "queueGrid" };
                        for (int g = 0; g < gridNames.Length && darkGridOk; g++)
                        {
                            object gridRaw;
                            if (!TryGetFieldValue(form, gridNames[g], out gridRaw)) continue;
                            DataGridView grid = gridRaw as DataGridView;
                            if (grid == null) continue;
                            for (int r = 0; r < grid.Rows.Count; r++)
                            {
                                Color back = grid.Rows[r].InheritedStyle.BackColor;
                                Color fore = grid.Rows[r].InheritedStyle.ForeColor;
                                if (RelativeLuminance(back) > 0.35 || ContrastRatio(fore, back) < 3.0)
                                {
                                    darkGridOk = false;
                                    darkGridDetail += gridNames[g] + ".row" + r + " bg=" + back.R + "," + back.G + "," + back.B +
                                        " fg=" + fore.R + "," + fore.G + "," + fore.B + "; ";
                                    break;
                                }
                            }
                            Color selectionBack = grid.DefaultCellStyle.SelectionBackColor;
                            if (RelativeLuminance(selectionBack) > 0.35)
                            {
                                darkGridOk = false;
                                darkGridDetail += gridNames[g] + ".selectionBg=" + selectionBack.R + "," + selectionBack.G + "," + selectionBack.B + "; ";
                            }
                        }
                        if (darkGridDetail.Length == 0) darkGridDetail = "grid rows/selection dark";
                        for (int i = 0; i < pageFiles.Length; i++)
                        {
                            nav[i].PerformClick();
                            Application.DoEvents();
                            PumpEvents(90);
                            string name = "qa-dark-" + (i + 1).ToString("00", CultureInfo.InvariantCulture) + "-" + Path.GetFileName(pageFiles[i]).Substring(6);
                            CaptureQaPage(form, outputDirectory, name, checkWindow, screenshots, paintIssues);
                            darkShots.Add(name);
                        }
                        darkPaintOk = true;
                    }
                    catch (Exception ex)
                    {
                        darkError = ex.GetType().Name + ": " + ex.Message;
                        darkOk = false;
                    }
                    finally
                    {
                        try
                        {
                            object darkRoles = snapshotRoles != null ? snapshotRoles.Invoke(null, null) : null;
                            isDarkField.SetValue(null, originalDark);
                            applyPalette.Invoke(null, null);
                            if (darkRoles != null && refreshTracked != null) refreshTracked.Invoke(null, new object[] { darkRoles });
                            else Theme.ApplyTheme(form);
                            form.Refresh();
                            PumpEvents(120);
                        }
                        catch { }
                    }
                    darkOk = darkOk && darkApplied && darkPaintOk && darkError.Length == 0;
                    darkGridResult = darkGridOk;
                    darkGridResultDetail = darkGridDetail;
                    themeInfo["darkApplied"] = darkApplied;
                    themeInfo["darkPaintOk"] = darkPaintOk;
                    themeInfo["darkContrastMin"] = darkMin;
                    themeInfo["darkContrast"] = darkDetail;
                    themeInfo["darkScreenshots"] = darkShots.ToArray();
                    if (darkError.Length > 0) darkDetail += " error=" + darkError;
                    if (!darkApplied) darkDetail += " palette_not_applied_to_form";
                }
                themeInfo["lightContrastOk"] = lightOk;
                themeInfo["darkContrastOk"] = darkOk;
                themeInfo["darkGridOk"] = darkGridResult;
                themeInfo["darkGridDetail"] = darkGridResultDetail;
                AddCheck(checks, "theme_light_dark", lightOk && darkOk,
                    "lightMin=" + lightMin.ToString("F2", CultureInfo.InvariantCulture) + " darkMin=" + darkMin.ToString("F2", CultureInfo.InvariantCulture) +
                    " hostLight=" + (hostLight == null ? "unknown" : hostLight.ToString()) + " dark=" + darkDetail);
                AddCheck(checks, "theme_dark_grid_rows", darkGridResult, darkGridResultDetail);
                AddCheck(checks, "window_paint", paintIssues.Count == 0,
                    paintIssues.Count == 0
                        ? "all captured pages matched actual client paint"
                        : "paintIssues=" + paintIssues.Count + "; " + string.Join(" ; ", paintIssues.Take(5).ToArray()));

                string semanticIssue = VerifyUiSemantics(form);
                AddCheck(checks, "ui_semantic_presentation", string.IsNullOrEmpty(semanticIssue),
                    string.IsNullOrEmpty(semanticIssue) ? "reason labels, outcome colors, progress and queue semantics verified" : semanticIssue);

                Stopwatch repairWatch = Stopwatch.StartNew();
                bool repairCachedFirst = backend.NeedsAdminRepair;
                long repairFirstMs = repairWatch.ElapsedMilliseconds;
                repairWatch.Restart();
                bool repairCachedSecond = backend.NeedsAdminRepair;
                long repairSecondMs = repairWatch.ElapsedMilliseconds;
                repairWatch.Restart();
                bool repairNonBlocking = backend.NeedsAdminRepairNonBlocking;
                long repairNonBlockingMs = repairWatch.ElapsedMilliseconds;
                bool repairProbeOk = repairCachedFirst == repairCachedSecond && repairCachedFirst == repairNonBlocking &&
                    repairSecondMs < 1000 && repairNonBlockingMs < 1000;
                AddCheck(checks, "admin_repair_probe_cached", repairProbeOk, string.Format(CultureInfo.InvariantCulture,
                    "value={0} first={1}ms second={2}ms nonBlocking={3}ms", repairCachedFirst, repairFirstMs, repairSecondMs, repairNonBlockingMs));

                form.ShowPageForAutomation(0);
                Application.DoEvents();
                ok = true;
            }
            catch (Exception ex)
            {
                error = ex.ToString();
                ok = false;
            }
            finally
            {
                try
                {
                    if (cliPath != null && cliBackup != null && File.Exists(cliPath))
                        File.WriteAllBytes(cliPath, cliBackup);
                }
                catch { }
                if (tray != null)
                {
                    try { tray.ExitApplication(); } catch { }
                    PumpEvents(120);
                    try { tray.Dispose(); } catch { }
                }
                try
                {
                    if (backend != null && backend.Runtime.Exists && File.Exists(backend.Runtime.CliScript))
                        backend.RunCli("uninstall", 70);
                }
                catch { }
                AppEnvironment.DeleteRunValue();
            }

            bool allChecks = true;
            foreach (Dictionary<string, object> check in checks)
                if (!(bool)check["ok"]) allChecks = false;
            if (!allChecks && string.IsNullOrEmpty(error)) error = "one or more QA checks failed.";
            ok = ok && allChecks && string.IsNullOrEmpty(error);

            Dictionary<string, object> report = new Dictionary<string, object>();
            report["ok"] = ok;
            report["error"] = error;
            report["version"] = AppEnvironment.AppVersion;
            report["testRoot"] = AppEnvironment.TestRoot;
            report["windowPaint"] = checkWindow;
            report["scale"] = Theme.Scale;
            report["checks"] = checks.ToArray();
            report["screenshots"] = screenshots.ToArray();
            report["dialogs"] = dialogCaptures.ToArray();
            report["layoutIssues"] = layoutIssues.ToArray();
            report["paintIssues"] = paintIssues.ToArray();
            report["timings"] = timings;
            report["theme"] = themeInfo;
            if (!wideClientSize.IsEmpty)
            {
                Dictionary<string, object> wideInfo = new Dictionary<string, object>();
                wideInfo["width"] = wideClientSize.Width;
                wideInfo["height"] = wideClientSize.Height;
                report["wideClientSize"] = wideInfo;
            }
            JsonUtil.WriteObjectAtomic(Path.Combine(outputDirectory, "ui-qa.json"), report);
            return ok ? 0 : 1;
        }

        private static string NormalizePath(string path)
        {
            string full = Path.GetFullPath(path);
            string root = Path.GetPathRoot(full);
            if (!string.IsNullOrEmpty(root) && full.Length > root.Length)
                full = full.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            return full;
        }

        private static bool IsWithin(string path, string root)
        {
            if (string.IsNullOrEmpty(path) || string.IsNullOrEmpty(root)) return false;
            string p = NormalizePath(path);
            string r = NormalizePath(root);
            if (string.Equals(p, r, StringComparison.OrdinalIgnoreCase)) return true;
            string prefix = r.EndsWith("\\", StringComparison.Ordinal) ? r : r + "\\";
            return p.StartsWith(prefix, StringComparison.OrdinalIgnoreCase);
        }

        private static bool IsProtectedPath(string path)
        {
            string full;
            try { full = NormalizePath(path); }
            catch { return true; }
            string root = Path.GetPathRoot(full);
            if (string.IsNullOrEmpty(root) || string.Equals(full, root, StringComparison.OrdinalIgnoreCase)) return true;
            string windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            if (!string.IsNullOrEmpty(windows) && IsWithin(full, windows)) return true;
            string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string common = Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData);
            if (!string.IsNullOrEmpty(local))
            {
                string[] appDirs = new string[]
                {
                    Path.Combine(local, "SilentUpdate"),
                    Path.Combine(local, "Programs", "SilentUpdate"),
                    Path.Combine(local, "Microsoft", "WindowsApps")
                };
                for (int i = 0; i < appDirs.Length; i++)
                    if (IsWithin(full, appDirs[i])) return true;
            }
            if (!string.IsNullOrEmpty(common) && IsWithin(full, Path.Combine(common, "SilentUpdate"))) return true;
            Environment.SpecialFolder[] exactRoots = new Environment.SpecialFolder[]
            {
                Environment.SpecialFolder.LocalApplicationData,
                Environment.SpecialFolder.ApplicationData,
                Environment.SpecialFolder.CommonApplicationData,
                Environment.SpecialFolder.UserProfile
            };
            for (int i = 0; i < exactRoots.Length; i++)
            {
                string special = Environment.GetFolderPath(exactRoots[i]);
                if (!string.IsNullOrEmpty(special) && string.Equals(full, NormalizePath(special), StringComparison.OrdinalIgnoreCase)) return true;
            }
            return false;
        }

        private static bool TryValidateIsolation(out string detail)
        {
            detail = "";
            if (!AppEnvironment.TestMode || string.IsNullOrWhiteSpace(AppEnvironment.TestRoot))
            {
                detail = "self-test requires --test-root for isolation";
                return false;
            }
            string root;
            try { root = NormalizePath(AppEnvironment.TestRoot); }
            catch (Exception ex) { detail = "invalid --test-root: " + ex.Message; return false; }
            if (IsProtectedPath(root))
            {
                detail = "--test-root must be an isolated directory, not a protected path: " + root;
                return false;
            }
            try
            {
                if (Directory.Exists(root) && (File.GetAttributes(root) & FileAttributes.ReparsePoint) != 0)
                {
                    detail = "--test-root must not be a reparse point: " + root;
                    return false;
                }
            }
            catch (Exception ex) { detail = "cannot inspect --test-root: " + ex.Message; return false; }
            detail = root;
            return true;
        }

        private static bool TryValidateOutputDirectory(string directory, out string detail)
        {
            detail = "";
            if (string.IsNullOrWhiteSpace(directory))
            {
                detail = "output directory is required";
                return false;
            }
            string full;
            try { full = NormalizePath(directory); }
            catch (Exception ex) { detail = "invalid output directory: " + ex.Message; return false; }
            if (IsProtectedPath(full))
            {
                detail = "output directory must not overlap a real user or application directory: " + full;
                return false;
            }
            try
            {
                if (Directory.Exists(full) && (File.GetAttributes(full) & FileAttributes.ReparsePoint) != 0)
                {
                    detail = "output directory must not be a reparse point: " + full;
                    return false;
                }
            }
            catch (Exception ex) { detail = "cannot inspect output directory: " + ex.Message; return false; }
            detail = full;
            return true;
        }

        private static bool IsSafeReportPath(string reportPath)
        {
            if (string.IsNullOrWhiteSpace(reportPath)) return false;
            try { return !IsProtectedPath(reportPath); }
            catch { return false; }
        }

        private static void TryWriteGuardReport(string reportPath, string error)
        {
            if (!IsSafeReportPath(reportPath)) return;
            try
            {
                Dictionary<string, object> report = new Dictionary<string, object>();
                report["ok"] = false;
                report["error"] = error ?? "";
                report["version"] = AppEnvironment.AppVersion;
                report["checks"] = new object[0];
                JsonUtil.WriteObjectAtomic(reportPath, report);
            }
            catch { }
        }

        private static void WriteUiSmokeGuardReport(string outputDirectory, string error)
        {
            try
            {
                Dictionary<string, object> report = new Dictionary<string, object>();
                report["ok"] = false;
                report["error"] = error ?? "";
                report["screenshots"] = new string[0];
                report["testRoot"] = AppEnvironment.TestRoot ?? "";
                report["overviewPathText"] = "";
                report["configSavePassed"] = false;
                report["elevationSavePassed"] = false;
                report["elevationRollbackPassed"] = false;
                report["windowPaint"] = false;
                report["scale"] = Theme.Scale;
                JsonUtil.WriteObjectAtomic(Path.Combine(outputDirectory, "ui-smoke.json"), report);
            }
            catch { }
        }

        private static bool TryWriteUiQaGuardReport(string outputDirectory, string error)
        {
            string detail;
            if (!TryValidateOutputDirectory(outputDirectory, out detail)) return false;
            try
            {
                Directory.CreateDirectory(outputDirectory);
                Dictionary<string, object> report = new Dictionary<string, object>();
                report["ok"] = false;
                report["error"] = error ?? "";
                report["version"] = AppEnvironment.AppVersion;
                report["checks"] = new object[0];
                report["screenshots"] = new string[0];
                report["testRoot"] = AppEnvironment.TestRoot ?? "";
                report["windowPaint"] = false;
                report["scale"] = Theme.Scale;
                JsonUtil.WriteObjectAtomic(Path.Combine(outputDirectory, "ui-qa.json"), report);
                return true;
            }
            catch { return false; }
        }

        private static Size FitOnScreen(Form form, Size desired)
        {
            Rectangle area = Screen.FromControl(form).WorkingArea;
            int borderW = Math.Max(0, form.Width - form.ClientSize.Width);
            int borderH = Math.Max(0, form.Height - form.ClientSize.Height);
            int fitW = Math.Max(1, area.Right - form.Left - borderW);
            int fitH = Math.Max(1, area.Bottom - form.Top - borderH);
            Size result = new Size(Math.Min(desired.Width, fitW), Math.Min(desired.Height, fitH));
            int minClientW = Math.Max(1, form.MinimumSize.Width - borderW);
            int minClientH = Math.Max(1, form.MinimumSize.Height - borderH);
            if (result.Width < minClientW) result.Width = minClientW;
            if (result.Height < minClientH) result.Height = minClientH;
            return result;
        }

        private static bool TryGetFieldValue(object target, string name, out object value)
        {
            value = null;
            if (target == null) return false;
            Type type = target is Type ? (Type)target : target.GetType();
            while (type != null)
            {
                FieldInfo field = type.GetField(name, BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic);
                if (field != null)
                {
                    try { value = field.GetValue(target is Type ? null : target); return true; }
                    catch { return false; }
                }
                type = type.BaseType;
            }
            return false;
        }

        private static object GetFieldValue(object target, string name)
        {
            object value;
            if (!TryGetFieldValue(target, name, out value))
                throw new MissingFieldException(target == null ? "(null)" : target.GetType().Name, name);
            return value;
        }

        private static bool FieldBool(object target, string name, bool fallback)
        {
            object value;
            if (!TryGetFieldValue(target, name, out value) || value == null) return fallback;
            try { return Convert.ToBoolean(value, CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }

        private static bool IsEffectivelyVisible(Control control)
        {
            Control current = control;
            while (current != null)
            {
                if (!current.Visible) return false;
                current = current.Parent;
            }
            return control != null;
        }

        private static void CollectControls(Control root, List<Control> output)
        {
            if (root == null || output == null) return;
            foreach (Control child in root.Controls)
            {
                output.Add(child);
                if (child.HasChildren) CollectControls(child, output);
            }
        }

        private static List<CommandButton> GetNavButtons(SettingsForm form)
        {
            object raw;
            if (TryGetFieldValue(form, "nav", out raw) && raw is List<CommandButton>) return (List<CommandButton>)raw;
            List<Control> controls = new List<Control>();
            CollectControls(form, controls);
            List<CommandButton> found = new List<CommandButton>();
            for (int i = 0; i < controls.Count; i++)
            {
                CommandButton button = controls[i] as CommandButton;
                if (button != null && button.Kind == "nav") found.Add(button);
            }
            found.Sort(delegate(CommandButton a, CommandButton b) { return a.Top.CompareTo(b.Top); });
            return found;
        }

        private static List<Canvas> GetPages(SettingsForm form)
        {
            object raw;
            if (TryGetFieldValue(form, "pages", out raw)) return raw as List<Canvas>;
            return null;
        }

        private static string ExpectedPageTitle(SettingsForm form, int index)
        {
            object raw;
            if (TryGetFieldValue(form, "titles", out raw))
            {
                string[] titles = raw as string[];
                if (titles != null && index >= 0 && index < titles.Length) return titles[index];
            }
            List<Canvas> pages = GetPages(form);
            if (pages != null && index >= 0 && index < pages.Count) return pages[index].AccessibleName;
            return "";
        }

        private static CommandButton FindVisibleCommandButton(Control root, string text, string accessibleName)
        {
            List<Control> controls = new List<Control>();
            CollectControls(root, controls);
            for (int i = 0; i < controls.Count; i++)
            {
                CommandButton button = controls[i] as CommandButton;
                if (button == null || !IsEffectivelyVisible(button)) continue;
                if (text != null && !string.Equals(button.Text ?? "", text, StringComparison.Ordinal)) continue;
                if (accessibleName != null && !string.Equals(button.AccessibleName ?? "", accessibleName, StringComparison.Ordinal)) continue;
                return button;
            }
            return null;
        }

        private static Control FindByAccessibleName(Control root, string accessibleName)
        {
            List<Control> controls = new List<Control>();
            CollectControls(root, controls);
            for (int i = 0; i < controls.Count; i++)
            {
                if (string.Equals(controls[i].AccessibleName ?? "", accessibleName, StringComparison.Ordinal)) return controls[i];
            }
            return null;
        }

        private static Label GetSaveNote(SettingsForm form, int pageIndex)
        {
            List<Canvas> pages = GetPages(form);
            if (pages == null || pageIndex < 0 || pageIndex >= pages.Count) return null;
            foreach (Control child in pages[pageIndex].Controls)
            {
                Label label = child as Label;
                if (label != null) return label;
            }
            return null;
        }

        private static bool IsFormReady(SettingsForm form)
        {
            return FieldBool(form, "ready", true);
        }

        private static bool IsFormBusy(SettingsForm form)
        {
            return FieldBool(form, "busy", false);
        }

        private static bool AllActionButtonsEnabled(SettingsForm form)
        {
            object raw;
            if (!TryGetFieldValue(form, "actions", out raw)) return true;
            System.Collections.IEnumerable buttons = raw as System.Collections.IEnumerable;
            if (buttons == null) return true;
            foreach (object item in buttons)
            {
                Button button = item as Button;
                if (button != null && IsEffectivelyVisible(button) && !button.Enabled) return false;
            }
            return true;
        }

        private static void TraceFile(string directory, string message)
        {
            try
            {
                if (string.IsNullOrEmpty(directory)) return;
                File.AppendAllText(Path.Combine(directory, "qa-trace.log"),
                    DateTime.Now.ToString("HH:mm:ss.fff", CultureInfo.InvariantCulture) + " " + message + Environment.NewLine,
                    new UTF8Encoding(false));
            }
            catch { }
        }

        private static string GetCommandNoticeText(SettingsForm form)
        {
            MethodInfo method = FindMethod(typeof(SettingsForm), "get_AutomationCommandNoticeText", 0, false);
            if (method != null)
            {
                try { return method.Invoke(form, null) as string ?? ""; }
                catch { }
            }
            object raw;
            if (TryGetFieldValue(form, "commandNotice", out raw))
            {
                Label label = raw as Label;
                if (label != null && label.Visible) return label.Text ?? "";
            }
            return "";
        }

        private static Color GetCommandNoticeColor(SettingsForm form)
        {
            object raw;
            if (TryGetFieldValue(form, "commandNotice", out raw))
            {
                Label label = raw as Label;
                if (label != null) return label.ForeColor;
            }
            return Color.Empty;
        }

        private static void PumpEvents(int milliseconds)
        {
            Stopwatch watch = Stopwatch.StartNew();
            while (watch.ElapsedMilliseconds < milliseconds)
            {
                Application.DoEvents();
                Thread.Sleep(10);
            }
            Application.DoEvents();
        }

        private static bool PumpUntil(Func<bool> condition, int timeoutMilliseconds)
        {
            Stopwatch watch = Stopwatch.StartNew();
            while (watch.ElapsedMilliseconds < timeoutMilliseconds)
            {
                Application.DoEvents();
                try { if (condition()) return true; } catch { }
                Thread.Sleep(15);
            }
            Application.DoEvents();
            try { return condition(); } catch { return false; }
        }

        private static string ReadAllTextIfExists(string path)
        {
            try { return File.Exists(path) ? File.ReadAllText(path, Encoding.UTF8) : ""; }
            catch { return ""; }
        }

        private delegate bool EnumThreadWindowsProc(IntPtr hWnd, IntPtr lParam);
        private delegate bool EnumChildWindowsProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool EnumThreadWindows(uint dwThreadId, EnumThreadWindowsProc callback, IntPtr lParam);
        [DllImport("user32.dll")]
        private static extern bool EnumChildWindows(IntPtr hWndParent, EnumChildWindowsProc callback, IntPtr lParam);
        [DllImport("kernel32.dll")]
        private static extern uint GetCurrentThreadId();
        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")]
        private static extern IntPtr GetDlgItem(IntPtr hDlg, int nIDDlgItem);
        [DllImport("user32.dll")]
        private static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetClassName(IntPtr hWnd, StringBuilder className, int maxCount);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int maxCount);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowTextLength(IntPtr hWnd);

        private static string ReadWindowText(IntPtr handle)
        {
            try
            {
                int length = GetWindowTextLength(handle);
                if (length <= 0) return "";
                StringBuilder builder = new StringBuilder(length + 2);
                GetWindowText(handle, builder, builder.Capacity);
                return builder.ToString();
            }
            catch { return ""; }
        }

        private static string ReadWindowClassName(IntPtr handle)
        {
            try
            {
                StringBuilder builder = new StringBuilder(128);
                GetClassName(handle, builder, builder.Capacity);
                return builder.ToString();
            }
            catch { return ""; }
        }

        private static List<string> ReadDialogTextParts(IntPtr dialog)
        {
            List<string> parts = new List<string>();
            try
            {
                EnumChildWindows(dialog, delegate(IntPtr child, IntPtr lParam)
                {
                    string cls = ReadWindowClassName(child);
                    if (string.Equals(cls, "Static", StringComparison.OrdinalIgnoreCase))
                    {
                        string text = ReadWindowText(child);
                        if (!string.IsNullOrWhiteSpace(text) && !parts.Contains(text)) parts.Add(text);
                    }
                    return true;
                }, IntPtr.Zero);
            }
            catch { }
            return parts;
        }

        private static IntPtr FindDialogButton(IntPtr dialog, int buttonId)
        {
            List<IntPtr> buttons = new List<IntPtr>();
            try
            {
                EnumChildWindows(dialog, delegate(IntPtr child, IntPtr lParam)
                {
                    if (IsWindowVisible(child) && string.Equals(ReadWindowClassName(child), "Button", StringComparison.OrdinalIgnoreCase))
                        buttons.Add(child);
                    return true;
                }, IntPtr.Zero);
            }
            catch { }
            bool affirmative = buttonId == 1 || buttonId == 6;
            string[] tokens = affirmative
                ? new string[] { "确定", "是", "OK", "Yes" }
                : new string[] { "取消", "否", "Cancel", "No" };
            for (int t = 0; t < tokens.Length; t++)
            {
                for (int i = 0; i < buttons.Count; i++)
                {
                    string text = (ReadWindowText(buttons[i]) ?? "").Replace("&", "").Trim();
                    if (text.StartsWith(tokens[t], StringComparison.OrdinalIgnoreCase)) return buttons[i];
                }
            }
            if (buttons.Count == 1) return buttons[0];
            return buttons.Count > 0 ? buttons[0] : IntPtr.Zero;
        }

        private static void DismissOwnDialogs(Dictionary<string, int> buttons, Dictionary<string, string> bodyHints,
                                              HashSet<IntPtr> handled, List<string> captured, string traceDirectory)
        {
            if (buttons == null || handled == null || captured == null) return;
            uint currentThread = GetCurrentThreadId();
            uint currentProcess = (uint)Process.GetCurrentProcess().Id;
            List<IntPtr> dialogs = new List<IntPtr>();
            try
            {
                EnumThreadWindows(currentThread, delegate(IntPtr hWnd, IntPtr lParam)
                {
                    uint pid;
                    uint tid = GetWindowThreadProcessId(hWnd, out pid);
                    if (pid != currentProcess || tid != currentThread) return true;
                    if (IsWindowVisible(hWnd) && string.Equals(ReadWindowClassName(hWnd), "#32770", StringComparison.Ordinal))
                        dialogs.Add(hWnd);
                    return true;
                }, IntPtr.Zero);
            }
            catch { return; }
            for (int i = 0; i < dialogs.Count; i++)
            {
                IntPtr dialog = dialogs[i];
                if (handled.Contains(dialog)) continue;
                string title = ReadWindowText(dialog);
                int buttonId;
                if (!buttons.TryGetValue(title ?? "", out buttonId)) continue;
                string body = string.Join(" | ", ReadDialogTextParts(dialog).ToArray());
                string expectedHint;
                if (bodyHints != null && bodyHints.TryGetValue(title ?? "", out expectedHint) &&
                    !string.IsNullOrEmpty(expectedHint) && body.IndexOf(expectedHint, StringComparison.Ordinal) < 0)
                    continue;
                handled.Add(dialog);
                captured.Add("[" + title + "] " + body);
                IntPtr button = GetDlgItem(dialog, buttonId);
                if (button == IntPtr.Zero) button = FindDialogButton(dialog, buttonId);
                TraceFile(traceDirectory, "dialog dismissed title=" + title + " requestedButton=" + buttonId +
                    " buttonFound=" + (button != IntPtr.Zero) + " buttonText=" + (button == IntPtr.Zero ? "" : ReadWindowText(button)) + " body=" + body);
                if (button != IntPtr.Zero) PostMessage(button, 0x00F5, IntPtr.Zero, IntPtr.Zero);
                else PostMessage(dialog, 0x0010, IntPtr.Zero, IntPtr.Zero);
            }
        }

        private sealed class DialogAutoPump : IDisposable
        {
            private readonly System.Windows.Forms.Timer timer;
            private readonly Dictionary<string, int> buttons;
            private readonly Dictionary<string, string> bodyHints;
            private readonly HashSet<IntPtr> handled = new HashSet<IntPtr>();
            private readonly string traceDirectory;
            public readonly List<string> Captured = new List<string>();

            public DialogAutoPump(Dictionary<string, int> buttonMap, Dictionary<string, string> hintMap, string traceDir)
            {
                buttons = buttonMap ?? new Dictionary<string, int>();
                bodyHints = hintMap ?? new Dictionary<string, string>();
                traceDirectory = traceDir;
                timer = new System.Windows.Forms.Timer();
                timer.Interval = 70;
                timer.Tick += delegate
                {
                    try { DismissOwnDialogs(buttons, bodyHints, handled, Captured, traceDirectory); }
                    catch { }
                };
                timer.Start();
            }

            public void Dispose()
            {
                try { timer.Stop(); timer.Dispose(); }
                catch { }
            }
        }

        private static void AuditLayout(SettingsForm form, int pageIndex, string sizeName, List<string> issues)
        {
            List<Canvas> pages = GetPages(form);
            if (pages == null || pageIndex < 0 || pageIndex >= pages.Count) return;
            Canvas page = pages[pageIndex];
            string prefix = sizeName + " page=" + pageIndex + " ";
            Point pagePoint = form.PointToClient(page.PointToScreen(Point.Empty));
            Rectangle pageRect = new Rectangle(pagePoint, page.Size);
            if (pageRect.Left < -2 || pageRect.Top < -2 || pageRect.Right > form.ClientSize.Width + 2 || pageRect.Bottom > form.ClientSize.Height + 2)
                issues.Add(prefix + "page outside client: " + pageRect + " client=" + form.ClientSize);
            List<CommandButton> nav = GetNavButtons(form);
            if (nav != null)
            {
                for (int i = 0; i < nav.Count; i++)
                {
                    CommandButton button = nav[i];
                    if (!button.Visible) continue;
                    CheckButtonTextFit(button, prefix + "nav ", issues);
                    Rectangle bounds = new Rectangle(form.PointToClient(button.PointToScreen(Point.Empty)), button.Size);
                    if (bounds.Left < 0 || bounds.Top < 0 || bounds.Right > form.ClientSize.Width || bounds.Bottom > form.ClientSize.Height)
                        issues.Add(prefix + "nav outside client: " + button.Text + " " + bounds);
                    for (int j = i + 1; j < nav.Count; j++)
                    {
                        if (!nav[j].Visible) continue;
                        Rectangle other = new Rectangle(form.PointToClient(nav[j].PointToScreen(Point.Empty)), nav[j].Size);
                        Rectangle overlap = Rectangle.Intersect(bounds, other);
                        if (overlap.Width > 2 && overlap.Height > 2)
                            issues.Add(prefix + "nav overlap: " + button.Text + " / " + nav[j].Text);
                    }
                }
            }
            foreach (Control child in page.Controls)
                if (child.Visible) AuditLayoutControl(form, child, prefix, issues);
            AuditSiblingOverlap(page, prefix, issues);
            AuditSiblingOverlap(form, prefix + "root ", issues);
        }

        private static void AuditLayoutControl(Form form, Control control, string prefix, List<string> issues)
        {
            if (control == null || !control.Visible) return;
            Canvas canvas = control as Canvas;
            if (canvas != null && canvas.AutoScroll)
            {
                CheckControlInsideForm(form, control, prefix, issues);
                return;
            }
            CheckControlInsideForm(form, control, prefix, issues);
            CommandButton button = control as CommandButton;
            if (button != null) CheckButtonTextFit(button, prefix, issues);
            if (control is DataGridView || control is Button || control is Label || control is TextBox ||
                control is ComboBox || control is NumericUpDown || control is DateTimePicker ||
                control is CheckBox || control is ProgressBar || control is ToolStrip) return;
            foreach (Control child in control.Controls) AuditLayoutControl(form, child, prefix, issues);
            AuditSiblingOverlap(control, prefix, issues);
        }

        private static void CheckControlInsideForm(Form form, Control control, string prefix, List<string> issues)
        {
            Point point = form.PointToClient(control.PointToScreen(Point.Empty));
            Rectangle bounds = new Rectangle(point, control.Size);
            if (bounds.Left < -2 || bounds.Top < -2 || bounds.Right > form.ClientSize.Width + 2 || bounds.Bottom > form.ClientSize.Height + 2)
            {
                string text = control.Text ?? "";
                if (text.Length > 24) text = text.Substring(0, 24);
                issues.Add(prefix + control.GetType().Name + " '" + control.Name + "' '" + text + "' outside client: " + bounds + " client=" + form.ClientSize);
            }
        }

        private static void CheckButtonTextFit(CommandButton button, string prefix, List<string> issues)
        {
            if (button == null || string.IsNullOrEmpty(button.Text)) return;
            bool nav = button.Kind == "nav";
            Font font = Theme.Face(nav ? 15 : 14, button.Selected || button.Kind == "primary" || button.Kind == "white");
            int icon = string.IsNullOrEmpty(button.Glyph) ? 0 : Theme.P(nav ? 20 : 17);
            int gap = icon > 0 ? Theme.P(nav ? 13 : 7) : 0;
            int length;
            using (Graphics graphics = Graphics.FromHwnd(IntPtr.Zero))
            {
                TextFormatFlags flags = TextFormatFlags.NoPadding | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix;
                length = TextRenderer.MeasureText(graphics, button.Text, font, Size.Empty, flags).Width;
            }
            int x = nav ? Theme.P(15) : (button.Width - icon - gap - length) / 2;
            if (x < 0 || (nav && x + icon + gap + length > button.Width - Theme.P(2)))
                issues.Add(prefix + "button text clipped: [" + button.Text + "] width=" + button.Width + " x=" + x + " text=" + length + " iconGap=" + (icon + gap));
        }

        private static string DescribeControlForIssue(Control control)
        {
            if (control == null) return "";
            Button button = control as Button;
            if (button != null)
            {
                if (!string.IsNullOrEmpty(button.Text)) return button.Text;
                if (!string.IsNullOrEmpty(button.AccessibleName)) return button.AccessibleName;
                return "icon-button";
            }
            return control.GetType().Name;
        }

        private static void AuditSiblingOverlap(Control parent, string prefix, List<string> issues)
        {
            if (parent == null) return;
            List<Control> interactive = new List<Control>();
            foreach (Control child in parent.Controls)
            {
                if (!child.Visible) continue;
                if (child is Button || child is CheckBox || child is ComboBox || child is NumericUpDown || child is DateTimePicker)
                    interactive.Add(child);
            }
            for (int i = 0; i < interactive.Count; i++)
            {
                for (int j = i + 1; j < interactive.Count; j++)
                {
                    Rectangle overlap = Rectangle.Intersect(interactive[i].Bounds, interactive[j].Bounds);
                    if (overlap.Width > 2 && overlap.Height > 2)
                    {
                        string a = DescribeControlForIssue(interactive[i]);
                        string b = DescribeControlForIssue(interactive[j]);
                        issues.Add(prefix + "overlapping controls in " + parent.GetType().Name + ": [" + a + "] / [" + b + "]");
                    }
                }
                for (int k = 0; k < parent.Controls.Count; k++)
                {
                    Label label = parent.Controls[k] as Label;
                    if (label == null || !label.Visible || string.IsNullOrEmpty(label.Text)) continue;
                    Rectangle overlap = Rectangle.Intersect(interactive[i].Bounds, label.Bounds);
                    if (overlap.Width > 4 && overlap.Height > 4)
                    {
                        string a = DescribeControlForIssue(interactive[i]);
                        string b = label.Text.Length > 20 ? label.Text.Substring(0, 20) : label.Text;
                        issues.Add(prefix + "control overlaps label in " + parent.GetType().Name + ": [" + a + "] / [" + b + "] bounds=" + overlap);
                    }
                }
            }
        }

        private static double SrgbChannel(double value)
        {
            value = value / 255.0;
            return value <= 0.03928 ? value / 12.92 : Math.Pow((value + 0.055) / 1.055, 2.4);
        }

        private static double RelativeLuminance(Color color)
        {
            return 0.2126 * SrgbChannel(color.R) + 0.7152 * SrgbChannel(color.G) + 0.0722 * SrgbChannel(color.B);
        }

        private static double ContrastRatio(Color foreground, Color background)
        {
            double a = RelativeLuminance(foreground);
            double b = RelativeLuminance(background);
            double light = Math.Max(a, b), dark = Math.Min(a, b);
            return (light + 0.05) / (dark + 0.05);
        }

        private static bool PaletteContrastOk(out double minimum, out string detail)
        {
            minimum = 100.0;
            StringBuilder builder = new StringBuilder();
            KeyValuePair<string, Color>[] foregrounds = new KeyValuePair<string, Color>[]
            {
                new KeyValuePair<string, Color>("ink", Theme.Ink),
                new KeyValuePair<string, Color>("muted", Theme.Muted),
                new KeyValuePair<string, Color>("blue", Theme.Blue),
                new KeyValuePair<string, Color>("green", Theme.Green),
                new KeyValuePair<string, Color>("red", Theme.Red),
                new KeyValuePair<string, Color>("amber", Theme.Amber)
            };
            Color surface = Theme.Surface;
            for (int i = 0; i < foregrounds.Length; i++)
            {
                double ratio = ContrastRatio(foregrounds[i].Value, surface);
                if (ratio < minimum) minimum = ratio;
                if (builder.Length > 0) builder.Append(" ");
                builder.Append(foregrounds[i].Key).Append("=").Append(ratio.ToString("F2", CultureInfo.InvariantCulture));
            }
            double accent = ContrastRatio(Theme.OnAccent, Theme.Primary);
            if (accent < minimum) minimum = accent;
            builder.Append(" accent=").Append(accent.ToString("F2", CultureInfo.InvariantCulture));
            detail = builder.ToString();
            return minimum >= 4.5;
        }

        private const string QaCliStubScript = @"param(
    [string]$Command = '',
    [Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$testRoot = Split-Path -Parent (Split-Path -Parent $root)
$fixture = Join-Path $testRoot 'qa-fixture'
if (-not (Test-Path -LiteralPath $fixture)) { [void](New-Item -ItemType Directory -Path $fixture -Force) }
$modeFile = Join-Path $fixture 'cli-mode.txt'
$logFile = Join-Path $fixture 'cli-calls.log'
$mode = 'preview'
if (Test-Path -LiteralPath $modeFile) { $mode = (Get-Content -LiteralPath $modeFile -Raw).Trim() }
$allArgs = @($Command) + @($Rest)
$joined = ($allArgs -join ' ').Trim()
if (-not [string]::IsNullOrEmpty($joined)) { Add-Content -LiteralPath $logFile -Value ($mode + '|' + $joined) -Encoding UTF8 }
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
function Set-QaControl([bool]$paused) {
    $controlPath = Join-Path $root 'control.json'
    if (-not (Test-Path -LiteralPath $controlPath)) { $control = [pscustomobject]@{} }
    else { $control = Get-Content -LiteralPath $controlPath -Raw -Encoding UTF8 | ConvertFrom-Json }
    $now = (Get-Date).ToUniversalTime().ToString('o')
    $control.manualPaused = $paused
    if ($paused) {
        $control.pausedAtUtc = $now
        $control.pauseReason = 'manual'
        $control.pauseUntilUtc = $null
    } else {
        $control.pausedAtUtc = $null
        $control.pauseReason = $null
        $control.pauseUntilUtc = $null
    }
    $control.updatedAtUtc = $now
    $control | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $controlPath -Encoding UTF8
}
if ($Command -eq 'pause') {
    Set-QaControl $true
    [Console]::Out.WriteLine('QA_SIMULATED_PAUSE_OK')
    exit 0
}
if ($Command -eq 'resume') {
    Set-QaControl $false
    [Console]::Out.WriteLine('QA_SIMULATED_RESUME_OK')
    exit 0
}
if ($Command -eq 'check') {
    if ($mode -eq 'fail') {
        [Console]::Error.WriteLine('QA_SIMULATED_CHECK_FAILURE')
        exit 1
    }
    if ($mode -eq 'partial') {
        [Console]::Out.WriteLine('{""DiscoverySucceeded"":true,""DiscoveryErrorText"":""msstore:agreement_required;winget:timeout"",""All"":[{""Name"":""Partial App"",""Id"":""QA.Partial.App"",""Version"":""1.0"",""Available"":""1.1"",""Eligible"":true,""Source"":""winget"",""Reason"":"""",""ReasonCode"":""""},{""Name"":""Blocked Tool"",""Id"":""QA.Blocked.App"",""Version"":""2.0"",""Available"":""2.1"",""Eligible"":false,""Source"":""winget"",""Reason"":""机器级安装"",""ReasonCode"":""scope_machine""}],""Eligible"":[{""Name"":""Partial App"",""Id"":""QA.Partial.App""}],""Skipped"":[{""Name"":""Blocked Tool"",""Id"":""QA.Blocked.App""}]}')
        exit 0
    }
    [Console]::Out.WriteLine('{""DiscoverySucceeded"":true,""Warning"":"""",""All"":[{""Name"":""Sample Updater"",""Id"":""QA.Sample.App"",""Version"":""1.0.0"",""Available"":""1.1.0"",""Eligible"":true,""Source"":""winget"",""Reason"":"""",""ReasonCode"":"""",""InstallerTypes"":""exe"",""Scope"":""user""},{""Name"":""Blocked Tool"",""Id"":""QA.Blocked.App"",""Version"":""2.0.0"",""Available"":""2.1.0"",""Eligible"":false,""Source"":""winget"",""Reason"":""机器级安装"",""ReasonCode"":""scope_machine"",""InstallerTypes"":""msi"",""Scope"":""machine""}],""Eligible"":[{""Name"":""Sample Updater"",""Id"":""QA.Sample.App""}],""Skipped"":[{""Name"":""Blocked Tool"",""Id"":""QA.Blocked.App""}]}')
    exit 0
}
if ($Command -eq 'update') {
    if ($mode -eq 'update_fail') {
        [Console]::Error.WriteLine('QA_SIMULATED_UPDATE_FAILURE')
        exit 1
    }
    $statePath = Join-Path $root 'state.json'
    $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $state.phase = 'idle'
    $state.lastPauseReasons = @()
    if ($null -ne $state.monitor) {
        $state.monitor.running = $true
        $state.monitor.lastHeartbeatAt = (Get-Date).ToUniversalTime().ToString('o')
    }
    $state | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $statePath -Encoding UTF8
    if ($mode -eq 'update_partial') {
        [Console]::Out.WriteLine('{""Success"":false,""Outcome"":""partial_success"",""Processed"":2,""Succeeded"":1,""Failed"":1,""Pending"":1,""Reasons"":[],""Skipped"":[{""Name"":""Blocked Tool"",""ReasonCode"":""scope_machine"",""Reason"":""""}],""Items"":[{""Name"":""Sample Updater"",""Status"":""success"",""ErrorText"":""""},{""Name"":""Obsidian"",""Status"":""failed"",""ErrorText"":""模拟安装失败""}]}')
        exit 1
    }
    [Console]::Out.WriteLine('{""Success"":true,""Outcome"":""completed"",""Processed"":1,""Succeeded"":1,""Failed"":0,""Pending"":0,""Reasons"":[],""Skipped"":[],""Items"":[{""Name"":""Sample Updater"",""Status"":""success"",""ErrorText"":""""}]}')
    exit 0
}
exit 0";

        private static string VerifyUiSemantics(SettingsForm form)
        {
            MethodInfo reasonLabel = FindMethod(typeof(SettingsForm), "ReasonLabel", 1, false);
            MethodInfo buildFeedback = FindMethod(typeof(SettingsForm), "BuildUpdateFeedback", 3, false);
            MethodInfo formatProgress = FindMethod(typeof(SettingsForm), "FormatUpdateProgressText", 1, false);
            MethodInfo showQueue = FindMethod(typeof(SettingsForm), "ShowQueue", 1, false);
            if (reasonLabel == null || buildFeedback == null || formatProgress == null || showQueue == null)
                return "semantic presentation methods were not found.";
            string[] codes = new string[]
            {
                "version_unverified_stale_arp", "needs_manual_review", "unknown_id", "source_mismatch",
                "source_unverified", "ambiguous_source", "ambiguous_candidate", "downgrade_blocked",
                "version_downgrade", "version_unparseable", "version_not_changed", "not_eligible",
                "invalid_candidate", "discovery_partial_failure"
            };
            for (int i = 0; i < codes.Length; i++)
            {
                string label = Convert.ToString(reasonLabel.Invoke(form, new object[] { codes[i] }));
                if (string.IsNullOrEmpty(label) || string.Equals(label, codes[i], StringComparison.OrdinalIgnoreCase) ||
                    label.IndexOf("其他安全或维护条件", StringComparison.Ordinal) >= 0)
                    return "reason label missing for " + codes[i] + ": " + label;
            }
            string manualLabel = Convert.ToString(reasonLabel.Invoke(form, new object[] { "needs_manual_review" }));
            if (manualLabel.IndexOf("自动重试", StringComparison.Ordinal) < 0)
                return "needs_manual_review reason label mismatch: " + manualLabel;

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
            reasonTextItem["ReasonText"] = "安装程序返回理由";
            Dictionary<string, object> codeItem = new Dictionary<string, object>();
            codeItem["Name"] = "StaleApp";
            codeItem["Status"] = "failed";
            codeItem["ErrorText"] = "";
            codeItem["ReasonCode"] = "version_unverified_stale_arp";
            data["Items"] = new object[] { reasonTextItem, codeItem };
            CliResult result = new CliResult();
            result.ExitCode = 1;
            object feedback = buildFeedback.Invoke(form, new object[] { data, false, result });
            string feedbackText = Convert.ToString(feedback.GetType().GetField("Text").GetValue(feedback));
            Color feedbackColor = (Color)feedback.GetType().GetField("Color").GetValue(feedback);
            if (feedbackColor.ToArgb() != Theme.Red.ToArgb()) return "partial_success feedback should be red: " + feedbackColor;
            if (feedbackText.IndexOf("部分成功", StringComparison.Ordinal) < 0 ||
                feedbackText.IndexOf("安全检查未通过", StringComparison.Ordinal) >= 0 ||
                feedbackText.IndexOf("安装程序返回理由", StringComparison.Ordinal) < 0 ||
                feedbackText.IndexOf("ARP", StringComparison.Ordinal) < 0 ||
                feedbackText.IndexOf("version_unverified_stale_arp", StringComparison.Ordinal) >= 0)
                return "partial_success feedback text missing reason fallback: " + feedbackText.Replace("\r", " ").Replace("\n", " | ");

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
            object skippedFeedback = buildFeedback.Invoke(form, new object[] { skippedData, false, result });
            Color skippedColor = (Color)skippedFeedback.GetType().GetField("Color").GetValue(skippedFeedback);
            string skippedText = Convert.ToString(skippedFeedback.GetType().GetField("Text").GetValue(skippedFeedback));
            if (skippedColor.ToArgb() == Theme.Green.ToArgb() || skippedText.IndexOf("全部被跳过", StringComparison.Ordinal) < 0)
                return "no_updates AllSkipped must not be green or claim updates: " + skippedText.Replace("\r", " ").Replace("\n", " | ");

            Dictionary<string, object> blockedData = new Dictionary<string, object>();
            blockedData["Outcome"] = "blocked";
            blockedData["Processed"] = 0;
            blockedData["Failed"] = 0;
            blockedData["Reasons"] = new object[] { "cpu_high" };
            blockedData["Items"] = new object[0];
            object blockedFeedback = buildFeedback.Invoke(form, new object[] { blockedData, false, result });
            string blockedText = Convert.ToString(blockedFeedback.GetType().GetField("Text").GetValue(blockedFeedback));
            if (blockedText.IndexOf("未开始", StringComparison.Ordinal) < 0)
                return "blocked processed=0 must be shown as not started: " + blockedText.Replace("\r", " ").Replace("\n", " | ");

            Dictionary<string, object> blockedPartial = new Dictionary<string, object>();
            blockedPartial["Outcome"] = "blocked";
            blockedPartial["Processed"] = 1;
            blockedPartial["Failed"] = 1;
            blockedPartial["Reasons"] = new object[0];
            blockedPartial["Items"] = new object[0];
            object blockedPartialFeedback = buildFeedback.Invoke(form, new object[] { blockedPartial, false, result });
            string blockedPartialText = Convert.ToString(blockedPartialFeedback.GetType().GetField("Text").GetValue(blockedPartialFeedback));
            Color blockedPartialColor = (Color)blockedPartialFeedback.GetType().GetField("Color").GetValue(blockedPartialFeedback);
            if (blockedPartialText.IndexOf("未开始", StringComparison.Ordinal) >= 0 ||
                blockedPartialText.IndexOf("安全检查未通过", StringComparison.Ordinal) >= 0 ||
                blockedPartialColor.ToArgb() != Theme.Red.ToArgb())
                return "blocked with failures must not be shown as safety-not-started: " + blockedPartialText.Replace("\r", " ").Replace("\n", " | ");

            CliProgress packageEnd = new CliProgress();
            packageEnd.Event = "package_end";
            packageEnd.Status = "failed";
            packageEnd.ErrorText = "raw-output";
            packageEnd.ReasonText = "本地化原因";
            packageEnd.Verification = "none";
            string packageText = Convert.ToString(formatProgress.Invoke(form, new object[] { packageEnd }));
            if (packageText.IndexOf("本地化原因", StringComparison.Ordinal) < 0 ||
                packageText.IndexOf("未能核实安装后版本", StringComparison.Ordinal) < 0 ||
                packageText.IndexOf("raw-output", StringComparison.Ordinal) >= 0)
                return "package_end progress should prefer reasonText and note verification=none: " + packageText;
            CliProgress partialEnd = new CliProgress();
            partialEnd.Event = "update_end";
            partialEnd.Outcome = "partial_success";
            partialEnd.Processed = 2;
            partialEnd.Failed = 1;
            string partialProgress = Convert.ToString(formatProgress.Invoke(form, new object[] { partialEnd }));
            if (partialProgress.IndexOf("失败", StringComparison.Ordinal) < 0 ||
                partialProgress.IndexOf("正在整理结果", StringComparison.Ordinal) >= 0 ||
                partialProgress.IndexOf("安全检查未通过", StringComparison.Ordinal) >= 0)
                return "update_end partial_success progress text mismatch: " + partialProgress;

            FieldInfo showPreviewField = typeof(SettingsForm).GetField("showPreview", BindingFlags.Instance | BindingFlags.NonPublic);
            if (showPreviewField != null) showPreviewField.SetValue(form, false);
            List<Dictionary<string, object>> rows = new List<Dictionary<string, object>>();
            Dictionary<string, object> manual = new Dictionary<string, object>();
            manual["Id"] = "Vendor.Manual";
            manual["Name"] = "Manual App";
            manual["FromVersion"] = "1.0";
            manual["ToVersion"] = "1.1";
            manual["Status"] = "needs_manual_review";
            manual["LastErrorText"] = "连续多次版本未变化";
            manual["NextEligibleAtUtc"] = "";
            rows.Add(manual);
            Dictionary<string, object> failed = new Dictionary<string, object>();
            failed["Id"] = "Vendor.Failed";
            failed["Name"] = "Failed App";
            failed["FromVersion"] = "1.0";
            failed["ToVersion"] = "1.1";
            failed["Status"] = "failed";
            failed["LastErrorText"] = "模拟失败原因";
            failed["NextEligibleAtUtc"] = DateTime.UtcNow.AddHours(1).ToString("o");
            rows.Add(failed);
            showQueue.Invoke(form, new object[] { rows });
            Application.DoEvents();
            DataGridView grid = GetQueueGrid(form);
            if (grid == null || grid.Rows.Count != 2) return "queue grid did not render semantic test rows.";
            string manualStatus = Convert.ToString(grid.Rows[0].Cells[4].Value);
            string manualReason = Convert.ToString(grid.Rows[0].Cells[5].Value);
            string failedReason = Convert.ToString(grid.Rows[1].Cells[5].Value);
            if (manualStatus.IndexOf("需人工确认", StringComparison.Ordinal) < 0 ||
                manualReason.IndexOf("已暂停自动重试", StringComparison.Ordinal) < 0 ||
                manualReason.IndexOf("连续多次版本未变化", StringComparison.Ordinal) < 0)
                return "queue needs_manual_review row display mismatch: status=" + manualStatus + " reason=" + manualReason;
            if (failedReason.IndexOf("模拟失败原因", StringComparison.Ordinal) < 0)
                return "queue failed row missing LastErrorText: " + failedReason;
            return "";
        }

        private static void AddCheck(List<Dictionary<string, object>> checks, string name, bool ok, string detail)
        {
            Dictionary<string, object> check = new Dictionary<string, object>();
            check["name"] = name;
            check["ok"] = ok;
            check["detail"] = detail ?? "";
            checks.Add(check);
        }
    }
}
