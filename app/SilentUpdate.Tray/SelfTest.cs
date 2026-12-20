using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Reflection;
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
            AddCheck(checks, "version", AppEnvironment.AppVersion == "1.1.0", "version=" + AppEnvironment.AppVersion);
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

        public static int RunUiSmoke(string outputDirectory)
        {
            bool ok = false;
            string error = "";
            string overviewPathText = "";
            bool configSavePassed = false;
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
                form = new SettingsForm(backend, null, settings);
                form.StartPosition = FormStartPosition.Manual;
                form.Location = new Point(40, 40);
                form.Show();
                Application.DoEvents();
                form.ReloadForAutomation();
                overviewPathText = form.AutomationOverviewPathText;
                System.Threading.Thread.Sleep(250);
                Application.DoEvents();

                string[] names = new string[] { "01-overview.png", "02-general-safety.png", "03-update-policy.png", "04-history-logs.png", "05-about.png" };
                if (form.AutomationPageCount < names.Length) throw new InvalidOperationException("Unexpected page count: " + form.AutomationPageCount);
                for (int i = 0; i < names.Length; i++)
                {
                    form.ShowPageForAutomation(i);
                    System.Threading.Thread.Sleep(180);
                    Application.DoEvents();
                    string imagePath = Path.Combine(outputDirectory, names[i]);
                    using (Bitmap bitmap = new Bitmap(form.Width, form.Height))
                    {
                        form.DrawToBitmap(bitmap, new Rectangle(0, 0, form.Width, form.Height));
                        bitmap.Save(imagePath, ImageFormat.Png);
                    }
                    screenshots.Add(names[i]);
                }

                form.Size = new Size(1000, 680);
                string[] compactNames = new string[] { "06-overview-compact.png", "07-general-compact.png" };
                for (int i = 0; i < compactNames.Length; i++)
                {
                    form.ShowPageForAutomation(i);
                    form.Size = new Size(1000, 680);
                    System.Threading.Thread.Sleep(180);
                    Application.DoEvents();
                    using (Bitmap bitmap = new Bitmap(form.Width, form.Height))
                    {
                        form.DrawToBitmap(bitmap, new Rectangle(0, 0, form.Width, form.Height));
                        bitmap.Save(Path.Combine(outputDirectory, compactNames[i]), ImageFormat.Png);
                    }
                    screenshots.Add(compactNames[i]);
                }
                form.ShowPageForAutomation(0);
                form.Size = new Size(1400, 880);
                System.Threading.Thread.Sleep(180);
                Application.DoEvents();
                using (Bitmap wide = new Bitmap(form.Width, form.Height))
                {
                    form.DrawToBitmap(wide, new Rectangle(0, 0, form.Width, form.Height));
                    wide.Save(Path.Combine(outputDirectory, "08-overview-wide.png"), ImageFormat.Png);
                }
                screenshots.Add("08-overview-wide.png");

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
                    SampleEntry("skipped", "Microsoft.Edge", "Microsoft Edge", "159.0.4402.55", "159.0.4402.70", "", "scope_machine", "机器级安装需要管理员权限，已跳过以避免 UAC 打扰", -120),
                    SampleEntry("failed", "Vendor.Demo.App", "Demo App", "1.4.0", "1.5.0", "1.4.0", "winget_failed", "模拟错误摘要：无法静默升级", -70),
                    SampleEntry("success", "Vendor.Sample.Tool", "Sample Tool", "2.1.0", "2.2.0", "2.2.0", "", "更新成功", -30)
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
                maintenance["succeeded"] = 1;
                maintenance["failed"] = 1;
                maintenance["pending"] = 1;
                maintenance["reasons"] = new object[0];
                state["phase"] = "waiting_for_idle";
                state["lastFullRunDate"] = DateTime.Now.ToString("yyyy-MM-dd");
                state["lastMaintenance"] = maintenance;
                JsonUtil.WriteObjectAtomic(runtime.StatePath, state);

                Directory.CreateDirectory(runtime.LogsPath);
                string logPath = Path.Combine(runtime.LogsPath, "silentupdate.log");
                StringBuilder logs = new StringBuilder();
                logs.AppendLine(DateTime.Now.AddMinutes(-5).ToString("yyyy-MM-dd HH:mm:ss zzz") + " [INFO] [monitor_started] 后台监控已启动 | process_id=4242");
                logs.AppendLine(DateTime.Now.AddMinutes(-4).ToString("yyyy-MM-dd HH:mm:ss zzz") + " [INFO] [maintenance_start] 开始维护评估 | trigger=automatic work=full");
                logs.AppendLine(DateTime.Now.AddMinutes(-3).ToString("yyyy-MM-dd HH:mm:ss zzz") + " [INFO] [package_success] 单个软件更新成功 | package_id=Vendor.Sample.Tool from=2.1.0 after=2.2.0");
                logs.AppendLine(DateTime.Now.AddMinutes(-2).ToString("yyyy-MM-dd HH:mm:ss zzz") + " [WARN] [package_failed] 单个软件更新失败，隔离并继续后续项目 | package_id=Vendor.Demo.App error_code=winget_failed");
                logs.AppendLine(DateTime.Now.AddMinutes(-2).ToString("yyyy-MM-dd HH:mm:ss zzz") + " [INFO] [maintenance_complete] 维护执行结束 | outcome=partial_success processed=3 succeeded=1 failed=1 pending=1");
                File.AppendAllText(logPath, logs.ToString(), new UTF8Encoding(false));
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
            entry["name"] = name;
            entry["fromVersion"] = from;
            entry["toVersion"] = to;
            entry["afterVersion"] = after;
            entry["status"] = status;
            entry["reasonCode"] = code;
            entry["reason"] = reason;
            entry["exitCodeHex"] = status == "failed" ? "0x8A150001" : "";
            return entry;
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
