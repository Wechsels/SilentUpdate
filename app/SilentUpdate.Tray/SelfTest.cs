using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    internal static class SelfTest
    {
        public static int Run(string reportPath)
        {
            List<Dictionary<string, object>> checks = new List<Dictionary<string, object>>();
            AddCheck(checks, "test_environment", AppEnvironment.TestMode, "self-test requires --test-root for isolation");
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
            BackendService backend = new BackendService();
            SettingsForm form = null;
            try
            {
                if (!AppEnvironment.TestMode) throw new InvalidOperationException("UI smoke test requires --test-root.");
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
                form.ClientSize = new Size(Theme.P(1300), Theme.P(790));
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
            JsonUtil.WriteObjectAtomic(Path.Combine(outputDirectory, "ui-smoke.json"), report);
            return ok ? 0 : 1;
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
