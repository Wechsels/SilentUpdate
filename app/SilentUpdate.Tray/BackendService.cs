using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Security.Principal;
using System.Text;
using System.Threading;

namespace SilentUpdateTray
{
    internal sealed class CliResult
    {
        public int ExitCode;
        public string Output = "";
        public string Error = "";
        public bool TimedOut;
        public bool Success { get { return !TimedOut && ExitCode == 0; } }

        public string Combined
        {
            get
            {
                string value = (Output ?? "").Trim();
                string error = (Error ?? "").Trim();
                if (value.Length > 0 && error.Length > 0) return value + Environment.NewLine + error;
                return value.Length > 0 ? value : error;
            }
        }
    }

    internal static class IntegrityGuard
    {
        public const int MediumIntegrityRid = 8192;
        public const string TestOverrideEnvVar = "SILENTUPDATE_TEST_INTEGRITY_RID";
        public const string RestrictedMessage = "当前启动环境受限（低完整性），无法部署后台组件。请从资源管理器正常启动 SilentUpdate，不要通过受限终端或低权限工具运行。";
        public const string TempUnavailableMessage = "临时目录不可用或不可写，无法部署后台组件。请检查当前用户对临时目录的写入权限，或从资源管理器正常启动 SilentUpdate 后重试。";

        public static int GetEffectiveIntegrityRid()
        {
            if (AppEnvironment.TestMode)
            {
                string forced = Environment.GetEnvironmentVariable(TestOverrideEnvVar);
                int injected;
                if (!string.IsNullOrEmpty(forced) && int.TryParse(forced, out injected)) return injected;
            }
            return NativeMethods.GetCurrentProcessIntegrityRid();
        }

        public static bool IsRestricted()
        {
            int rid = GetEffectiveIntegrityRid();
            return rid > 0 && rid < MediumIntegrityRid;
        }

        public static string Describe()
        {
            int rid = GetEffectiveIntegrityRid();
            if (rid <= 0) return "integrityRid=unknown";
            return "integrityRid=" + rid + (rid < MediumIntegrityRid ? " (below Medium)" : " (Medium or higher)");
        }
    }

    internal sealed class BackendService
    {
        internal static Func<bool, CliResult> TestElevationOverride;
        private readonly object runtimeLock = new object();
        private RuntimeInfo runtime;

        public BackendService()
        {
            runtime = LocateRuntime();
        }

        public RuntimeInfo RefreshRuntime()
        {
            RuntimeInfo info = LocateRuntime();
            lock (runtimeLock) runtime = info;
            return info;
        }

        public bool IsElevationEnabled()
        {
            RuntimeInfo info = Runtime;
            return IsElevationEnabledAt(info == null ? null : info.ConfigPath);
        }

        internal static bool IsElevationEnabledAt(string configPath)
        {
            try
            {
                if (string.IsNullOrEmpty(configPath) || !File.Exists(configPath)) return false;
                Dictionary<string, object> config = JsonUtil.ReadObject(configPath);
                Dictionary<string, object> elevation = JsonUtil.GetDict(config, "elevation");
                return elevation != null && JsonUtil.GetBool(elevation, "enabled", false);
            }
            catch { return false; }
        }

        public RuntimeInfo Runtime
        {
            get
            {
                lock (runtimeLock) return runtime;
            }
        }

        public RuntimeInfo LocateRuntime()
        {
            string legacy = Path.Combine(Path.Combine(AppEnvironment.ProgramDataRoot, "SilentUpdate"), "install.json");
            string preferred = Path.Combine(Path.Combine(AppEnvironment.LocalAppDataRoot, "SilentUpdate"), "install.json");
            RuntimeInfo info = TryReadRuntime(Path.GetDirectoryName(legacy), true);
            if (info != null) return info;
            info = TryReadRuntime(Path.GetDirectoryName(preferred), false);
            if (info != null) return info;

            RuntimeInfo fallback = new RuntimeInfo();
            fallback.RootPath = Path.GetDirectoryName(preferred);
            fallback.TaskName = AppEnvironment.TaskName;
            fallback.Exists = false;
            fallback.Version = "";
            return fallback;
        }

        private RuntimeInfo TryReadRuntime(string root, bool legacy)
        {
            try
            {
                string installPath = Path.Combine(root, "install.json");
                if (!File.Exists(installPath)) return null;
                Dictionary<string, object> data = JsonUtil.ReadObject(installPath);
                if (!string.Equals(JsonUtil.GetString(data, "product", ""), "SilentUpdate", StringComparison.OrdinalIgnoreCase)) return null;
                RuntimeInfo info = new RuntimeInfo();
                info.RootPath = root;
                info.Version = JsonUtil.GetString(data, "version", "");
                info.TaskName = JsonUtil.GetString(data, "taskName", AppEnvironment.TaskName);
                info.Exists = true;
                info.Legacy = legacy;
                return info;
            }
            catch
            {
                return null;
            }
        }

        private static bool IsRuntimeReady(RuntimeInfo info)
        {
            if (info == null || !info.Exists || string.IsNullOrEmpty(info.RootPath)) return false;
            try
            {
                return File.Exists(info.InstallJsonPath) && File.Exists(info.CliScript) && File.Exists(info.ConfigPath)
                    && File.Exists(Path.Combine(info.ScriptsPath, "set-monitor.ps1"));
            }
            catch
            {
                return false;
            }
        }

        public bool EnsureBackend(bool autoStart, bool force, Action<string> log)
        {
            if (IntegrityGuard.IsRestricted())
            {
                string message = IntegrityGuard.RestrictedMessage;
                AppEnvironment.WriteTrayLog("bootstrap blocked: " + message + " | " + IntegrityGuard.Describe());
                log(message);
                return false;
            }
            RuntimeInfo info = LocateRuntime();
            bool ready = IsRuntimeReady(info);
            bool versionMatches = ready && string.Equals(info.Version, AppEnvironment.AppVersion, StringComparison.OrdinalIgnoreCase);
            bool adminModeEnabled = IsElevationEnabled();
            bool processElevated = ElevationHelper.IsProcessElevated();
            bool needInstall = force || !versionMatches;
            if (!needInstall && autoStart && !IsMonitorAlive() && !TaskExists(info.TaskName))
            {
                // In admin mode the Highest/Limited task is owned by the elevated helper; do not repair it non-elevated.
                if (!(adminModeEnabled && !processElevated)) needInstall = true;
            }
            if (needInstall && adminModeEnabled && !processElevated)
            {
                log("管理员模式已开启，后台组件的安装或修复需要管理员权限。请重新保存管理员模式设置以请求 Windows 授权。");
                return false;
            }

            if (needInstall)
            {
                log("正在解压并安装 SilentUpdate 后台组件...");
                CliResult install = InstallEmbedded(info.RootPath, log);
                if (!install.Success)
                {
                    log("后台组件安装失败：" + install.Combined);
                    return false;
                }
                info = LocateRuntime();
                if (!IsRuntimeReady(info))
                {
                    log("后台运行时未就绪：" + info.RootPath);
                    return false;
                }
            }
            lock (runtimeLock) runtime = info;

            if (!string.IsNullOrEmpty(AppEnvironment.UiSmokeDirectory)) return true;
            CliResult auto = ApplyAutoStart(autoStart, log);
            if (!auto.Success)
            {
                log("应用开机自启设置时出现警告：" + auto.Combined);
            }
            else if (adminModeEnabled && !processElevated)
            {
                string metadataError;
                if (autoStart && !TaskExists(info.TaskName))
                {
                    log("管理员模式已开启，但未检测到后台计划任务；请重新保存管理员模式设置以请求管理员授权。");
                }
                else if (!VerifyInstallMetadata(info, adminModeEnabled, out metadataError))
                {
                    log("管理员模式任务状态提示：" + metadataError);
                }
            }
            return true;
        }

        internal CliResult InstallEmbedded(string runtimeRoot, Action<string> log)
        {
            // The deployment target must never contain the source or the child process TEMP.
            string tempRoot = AppEnvironment.TestMode ? AppEnvironment.TestRoot : Path.GetTempPath();
            string temp = Path.Combine(tempRoot, ".bootstrap-" + System.Diagnostics.Process.GetCurrentProcess().Id + "-" + Guid.NewGuid().ToString("N"));
            try
            {
                Directory.CreateDirectory(tempRoot);
                Directory.CreateDirectory(temp);
                string zipPath = Path.Combine(temp, "payload.zip");
                using (Stream resource = Assembly.GetExecutingAssembly().GetManifestResourceStream("SilentUpdate.Payload.zip"))
                {
                    if (resource == null)
                    {
                        return Failure("可执行文件未包含后台组件资源。");
                    }
                    using (FileStream file = File.Create(zipPath))
                    {
                        resource.CopyTo(file);
                    }
                }
                string payloadDir = Path.Combine(temp, "payload");
                Directory.CreateDirectory(payloadDir);
                ZipFile.ExtractToDirectory(zipPath, payloadDir);
                string installer = Path.Combine(payloadDir, "install.ps1");
                if (!File.Exists(installer))
                {
                    return Failure("后台组件包缺少 install.ps1。");
                }

                string user = Environment.UserDomainName + "\\" + Environment.UserName;
                string args = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " + Quote(installer)
                    + " -RuntimeRoot " + Quote(runtimeRoot)
                    + " -CommandDirectory " + Quote(AppEnvironment.CommandDirectory)
                    + " -TaskName " + Quote(AppEnvironment.TaskName)
                    + " -UserId " + Quote(user) + " -SkipStart";
                if (AppEnvironment.TestMode)
                {
                    // Scheduler integration is tested separately with an isolated task.
                    args += " -NoTask";
                }
                log("正在注册计划任务和命令入口...");
                return ProcessRunner.Run(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe"), args, 90000);
            }
            catch (Exception ex)
            {
                string message = IsAccessDenied(ex) ? IntegrityGuard.TempUnavailableMessage + " 详细信息：" + ex.Message : ex.Message;
                AppEnvironment.WriteTrayLog("bootstrap temp error: " + message);
                return Failure(message);
            }
            finally
            {
                try
                {
                    if (Directory.Exists(temp) && (File.GetAttributes(temp) & FileAttributes.ReparsePoint) == 0)
                        Directory.Delete(temp, true);
                }
                catch { }
            }
        }

        private static bool IsAccessDenied(Exception ex)
        {
            for (Exception current = ex; current != null; current = current.InnerException)
            {
                if (current is UnauthorizedAccessException || current is System.Security.SecurityException || current is IOException) return true;
            }
            return false;
        }

        public CliResult RunCli(string command, int timeoutSeconds)
        {
            RuntimeInfo info = Runtime;
            if (!File.Exists(info.CliScript))
            {
                return Failure("后台命令脚本不存在：" + info.CliScript);
            }
            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
            string args = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " + Quote(info.CliScript) + " " + command;
            return ProcessRunner.RunUtf8(powershell, args, timeoutSeconds * 1000);
        }

        public void RunCliAsync(string command, int timeoutSeconds, Action<CliResult> callback)
        {
            Thread thread = new Thread(delegate()
            {
                CliResult result = RunCli(command, timeoutSeconds);
                callback(result);
            });
            thread.IsBackground = true;
            thread.Start();
        }

        public CliResult ApplyAutoStart(bool enabled, Action<string> log)
        {
            bool adminMode = IsElevationEnabled();
            bool elevated = ElevationHelper.IsProcessElevated();
            if (adminMode && !elevated)
            {
                // The Highest/Limited task is maintained by the elevated helper; never call set-monitor non-elevated here.
                if (!enabled) AppEnvironment.DeleteRunValue();
                if (enabled)
                {
                    try
                    {
                        string stable = EnsureStableCopy();
                        AppEnvironment.SetRunValue("\"" + stable + "\" --tray");
                    }
                    catch (Exception ex)
                    {
                        return Failure("写入开机自启失败：" + ex.Message);
                    }
                }
                CliResult skipped = new CliResult();
                skipped.ExitCode = 0;
                skipped.Output = "管理员模式下后台计划任务由管理员授权助手维护。";
                return skipped;
            }

            // Verify the task's action against this runtime before starting or disabling it.
            string script = Path.Combine(Runtime.ScriptsPath, "set-monitor.ps1");
            var task = ProcessRunner.Run(Path.Combine(Environment.SystemDirectory, "WindowsPowerShell\\v1.0\\powershell.exe"),
                "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " + Quote(script) +
                (enabled ? " enable" : " disable"), 30000);
            if (!enabled) AppEnvironment.DeleteRunValue();
            if (!task.Success) return task;
            string stateError;
            if (!VerifyMonitorTaskState(enabled, out stateError))
            {
                return Failure(stateError);
            }
            if (enabled)
            {
                try
                {
                    string stable = EnsureStableCopy();
                    AppEnvironment.SetRunValue("\"" + stable + "\" --tray");
                }
                catch (Exception ex)
                {
                    return Failure("写入开机自启失败：" + ex.Message);
                }
            }
            return task;
        }

        private bool VerifyMonitorTaskState(bool enabled, out string error)
        {
            error = null;
            string taskName = Runtime.TaskName;
            if (string.IsNullOrEmpty(taskName)) taskName = AppEnvironment.TaskName;
            string script = "$ErrorActionPreference = 'Stop'; "
                + "$t = @(Get-ScheduledTask -TaskName " + PsSingleQuote(taskName) + " -TaskPath '\\' -ErrorAction SilentlyContinue) | Select-Object -First 1; "
                + "if ($null -eq $t) { Write-Output 'absent' } else { Write-Output ('enabled=' + [bool]$t.Settings.Enabled) }";
            string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
            CliResult query = ProcessRunner.Run(powershell,
                "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded, 15000);
            if (!query.Success)
            {
                error = "无法验证计划任务状态：" + query.Combined;
                return false;
            }
            string output = (query.Output ?? "").Trim();
            if (string.Equals(output, "absent", StringComparison.OrdinalIgnoreCase))
            {
                if (enabled)
                {
                    error = "启用开机自启后未找到计划任务：" + taskName;
                    return false;
                }
                return true;
            }
            if (output.StartsWith("enabled=", StringComparison.OrdinalIgnoreCase))
            {
                bool taskEnabled = string.Equals(output, "enabled=True", StringComparison.OrdinalIgnoreCase);
                if (enabled && !taskEnabled)
                {
                    error = "开机自启计划任务未处于启用状态：" + taskName;
                    return false;
                }
                if (!enabled && taskEnabled)
                {
                    error = "开机自启计划任务未能停用：" + taskName;
                    return false;
                }
                return true;
            }
            error = "无法识别计划任务状态：" + output;
            return false;
        }

        public CliResult ApplyElevation(bool enabled, Action<string> log)
        {
            string token = Guid.NewGuid().ToString("N");
            if (AppEnvironment.TestMode) return ApplyElevationTestMode(enabled, log, token);
            return ApplyElevationReal(enabled, log, token);
        }

        private CliResult ApplyElevationTestMode(bool enabled, Action<string> log, string token)
        {
            if (TestElevationOverride != null) return TestElevationOverride(enabled);
            if (log != null) log(enabled ? "正在模拟应用管理员模式设置..." : "正在模拟关闭管理员模式设置...");
            string resultPath = AppEnvironment.ElevationResultPath;
            try { if (File.Exists(resultPath)) File.Delete(resultPath); } catch { }
            bool ok = false;
            bool elevated = true;
            string message = "管理员模式设置已应用。";
            int code = 1;
            try
            {
                RuntimeInfo current = LocateRuntime();
                string root = string.IsNullOrEmpty(current.RootPath) ? Runtime.RootPath : current.RootPath;
                CliResult install = InstallEmbedded(root, delegate(string text) { if (log != null) log(text); });
                if (!install.Success)
                {
                    throw new InvalidOperationException("安装后台组件失败：" + FirstNonEmpty(install.Combined, "退出码 " + install.ExitCode));
                }
                RefreshRuntime();
                RuntimeInfo refreshed = Runtime;
                if (!refreshed.Exists)
                {
                    throw new InvalidOperationException("后台运行时未就绪：" + refreshed.RootPath);
                }
                string metadataError;
                if (!VerifyInstallMetadata(refreshed, enabled, out metadataError)) throw new InvalidOperationException(metadataError);
                TraySettings tray = TraySettings.Load();
                if (tray.AutoStart)
                {
                    string stable = EnsureStableCopy();
                    AppEnvironment.SetRunValue("\"" + stable + "\" --tray");
                }
                else
                {
                    AppEnvironment.DeleteRunValue();
                }
                ok = true;
                code = 0;
            }
            catch (Exception ex)
            {
                elevated = false;
                string detail = (ex.Message ?? "").Trim();
                message = detail.Length == 0 ? "应用管理员模式设置失败。" : detail;
            }
            WriteElevationReport(resultPath, ok, message, code, elevated, enabled, token, true);
            if (!ok) return Failure(message);
            CliResult verified = ValidateElevationReport(resultPath, enabled, token, 0);
            if (!verified.Success) return verified;
            return verified;
        }

        private CliResult ApplyElevationReal(bool enabled, Action<string> log, string token)
        {
            string resultPath = AppEnvironment.ElevationResultPath;
            try { if (File.Exists(resultPath)) File.Delete(resultPath); } catch { }
            if (log != null) log("正在请求 Windows 管理员授权...");
            ProcessStartInfo start = new ProcessStartInfo();
            start.FileName = AppEnvironment.CurrentExePath;
            start.Arguments = "--elevated-apply --elevation-token " + token;
            start.UseShellExecute = true;
            start.Verb = "runas";
            start.WindowStyle = ProcessWindowStyle.Hidden;
            Process process = null;
            try
            {
                process = Process.Start(start);
                if (process == null) return Failure("无法启动管理员授权进程。");
            }
            catch (Exception ex)
            {
                if (IsUacCancelled(ex)) return Failure(ElevationHelper.CancelledMessage);
                return Failure("无法请求管理员授权：" + ex.Message);
            }
            int processExit;
            using (process)
            {
                if (!process.WaitForExit(120000))
                {
                    try { process.Kill(); } catch { }
                    return Failure("等待管理员授权操作超时，设置未更改。");
                }
                try { processExit = process.ExitCode; }
                catch (Exception ex) { return Failure("无法读取管理员授权进程结果：" + ex.Message); }
            }
            CliResult verified = ValidateElevationReport(resultPath, enabled, token, processExit);
            if (!verified.Success) return verified;
            RuntimeInfo refreshed = RefreshRuntime();
            string metadataError;
            if (!VerifyInstallMetadata(refreshed, enabled, out metadataError))
            {
                return Failure(metadataError);
            }
            return verified;
        }

        private static bool IsUacCancelled(Exception ex)
        {
            for (Exception current = ex; current != null; current = current.InnerException)
            {
                Win32Exception win32 = current as Win32Exception;
                if (win32 != null && win32.NativeErrorCode == 1223) return true;
                if (current is OperationCanceledException) return true;
            }
            return false;
        }

        internal static void WriteElevationReport(string path, bool ok, string message, int exitCode, bool elevated, bool enabled, string token, bool testMode)
        {
            try
            {
                Dictionary<string, object> report = new Dictionary<string, object>();
                report["schemaVersion"] = 1;
                report["ok"] = ok;
                report["message"] = message ?? "";
                report["exitCode"] = exitCode;
                report["elevated"] = elevated;
                report["enabled"] = enabled;
                report["token"] = token ?? "";
                report["testMode"] = testMode;
                report["finishedAtUtc"] = DateTime.UtcNow.ToString("o");
                JsonUtil.WriteObjectAtomic(path, report);
            }
            catch (Exception ex)
            {
                AppEnvironment.WriteTrayLog("elevation report write failed: " + ex);
            }
        }

        private static CliResult ValidateElevationReport(string path, bool enabled, string token, int processExit)
        {
            if (!File.Exists(path))
            {
                return Failure(processExit == 0 ? "管理员授权操作未返回结果文件。" : "管理员授权操作失败（退出码 " + processExit + "）。");
            }
            Dictionary<string, object> report;
            try { report = JsonUtil.ReadObject(path); }
            catch { return Failure("管理员授权结果文件无效。"); }
            bool ok = JsonUtil.GetBool(report, "ok", false);
            int exitCode = JsonUtil.GetInt(report, "exitCode", -1);
            bool elevated = JsonUtil.GetBool(report, "elevated", false);
            bool reportEnabled = JsonUtil.GetBool(report, "enabled", false);
            string reportToken = JsonUtil.GetString(report, "token", "");
            string message = JsonUtil.GetString(report, "message", "");
            if (!string.Equals(reportToken, token, StringComparison.Ordinal))
            {
                return Failure("管理员授权结果校验失败，设置未更改。");
            }
            if (processExit != 0 || !ok || exitCode != 0 || !elevated || reportEnabled != enabled)
            {
                if (!string.IsNullOrEmpty(message)) return Failure(message);
                return Failure("管理员授权操作失败（退出码 " + (processExit != 0 ? processExit : exitCode) + "）。");
            }
            CliResult success = new CliResult();
            success.ExitCode = 0;
            success.Output = string.IsNullOrEmpty(message) ? "管理员模式设置已应用。" : message;
            return success;
        }

        internal static bool VerifyInstallMetadata(RuntimeInfo info, bool enabled, out string error)
        {
            error = null;
            if (info == null || !info.Exists)
            {
                error = "后台运行时元数据不存在。";
                return false;
            }
            Dictionary<string, object> metadata;
            try { metadata = JsonUtil.ReadObject(info.InstallJsonPath); }
            catch (Exception ex)
            {
                error = "无法读取后台运行时元数据：" + ex.Message;
                return false;
            }
            string expected = enabled ? "Highest" : "Limited";
            string runLevel = JsonUtil.GetString(metadata, "runLevel", "");
            bool elevated = JsonUtil.GetBool(metadata, "elevated", false);
            if (!string.Equals(runLevel, expected, StringComparison.OrdinalIgnoreCase) || elevated != enabled)
            {
                error = "后台任务权限元数据不符合预期（runLevel=" + runLevel + "，elevated=" + elevated + "）。";
                return false;
            }
            return true;
        }

        private static string FirstNonEmpty(string value, string fallback)
        {
            string trimmed = (value ?? "").Trim();
            return trimmed.Length > 0 ? trimmed : fallback;
        }

        public string EnsureStableCopy()
        {
            string current = Path.GetFullPath(AppEnvironment.CurrentExePath);
            string stable = Path.GetFullPath(AppEnvironment.StableExePath);
            if (string.Equals(current, stable, StringComparison.OrdinalIgnoreCase))
            {
                NativeMethods.RemoveZoneIdentifier(stable);
                return stable;
            }
            Directory.CreateDirectory(Path.GetDirectoryName(stable));
            File.Copy(current, stable, true);
            // The stable copy is explicitly created by this trusted project; do not inherit MOTW from the launch copy.
            NativeMethods.RemoveZoneIdentifier(stable);
            return stable;
        }

        public bool TaskExists(string taskName)
        {
            CliResult result = ProcessRunner.Run(SchtasksPath, "/Query /TN " + Quote("\\" + taskName), 10000);
            return !result.TimedOut && result.ExitCode == 0;
        }

        private bool IsMonitorAlive()
        {
            try
            {
                RuntimeInfo info = LocateRuntime();
                if (!info.Exists) return false;
                Dictionary<string, object> state = JsonUtil.ReadObject(info.StatePath);
                Dictionary<string, object> monitor = JsonUtil.GetDict(state, "monitor");
                if (monitor == null || !JsonUtil.GetBool(monitor, "running", false)) return false;
                int pid = JsonUtil.GetInt(monitor, "processId", 0);
                if (pid <= 0) return false;
                using (Process process = Process.GetProcessById(pid))
                {
                    return process != null && !process.HasExited;
                }
            }
            catch
            {
                return false;
            }
        }

        public CliResult UninstallBackend()
        {
            CliResult result = RunCli("uninstall", 70);
            if (!result.Success)
            {
                AppEnvironment.WriteTrayLog("Backend uninstall failed (exit " + result.ExitCode + "); keeping tray settings and program files.");
                return result;
            }

            RuntimeInfo remaining = LocateRuntime();
            if (remaining.Exists)
            {
                result.ExitCode = 1;
                result.Error = ((result.Error ?? "") + Environment.NewLine + "Backend runtime is still registered after uninstall: " + remaining.RootPath).Trim();
                AppEnvironment.WriteTrayLog("Backend uninstall did not remove runtime; keeping tray settings and program files.");
                return result;
            }

            AppEnvironment.DeleteRunValue();
            try
            {
                if (File.Exists(AppEnvironment.SettingsPath)) File.Delete(AppEnvironment.SettingsPath);
            }
            catch { }

            string current = Path.GetFullPath(AppEnvironment.CurrentExePath);
            string stable = Path.GetFullPath(AppEnvironment.StableExePath);
            if (!string.Equals(current, stable, StringComparison.OrdinalIgnoreCase))
            {
                try { if (File.Exists(stable)) File.Delete(stable); } catch { }
                try
                {
                    string stableDirectory = Path.GetFullPath(AppEnvironment.StableDirectory);
                    if (Directory.Exists(stableDirectory) && Directory.GetFileSystemEntries(stableDirectory).Length == 0)
                    {
                        Directory.Delete(stableDirectory, false);
                    }
                }
                catch { }
            }
            else
            {
                ScheduleSelfDelete(stable);
            }
            return result;
        }

        private void ScheduleSelfDelete(string stableExe)
        {
            try
            {
                string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
                string command = "Start-Sleep -Milliseconds 1200; Remove-Item -LiteralPath " + PsSingleQuote(stableExe) + " -Force -ErrorAction SilentlyContinue; "
                    + "if ((Test-Path -LiteralPath " + PsSingleQuote(AppEnvironment.StableDirectory) + ") -and -not (Get-ChildItem -LiteralPath " + PsSingleQuote(AppEnvironment.StableDirectory) + " -Force -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath " + PsSingleQuote(AppEnvironment.StableDirectory) + " -Force -ErrorAction SilentlyContinue }";
                string args = "-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -Command " + Quote(command);
                ProcessStartInfo start = new ProcessStartInfo(powershell, args);
                start.UseShellExecute = false;
                start.CreateNoWindow = true;
                start.WindowStyle = ProcessWindowStyle.Hidden;
                Process.Start(start);
            }
            catch { }
        }

        private static string SchtasksPath
        {
            get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\schtasks.exe"); }
        }

        public static string Quote(string value)
        {
            if (value == null) value = "";
            if (value.Length > 0 && value.IndexOfAny(new char[] { ' ', '\t', '"' }) < 0) return value;
            return "\"" + value.Replace("\"", "\\\"") + "\"";
        }

        private static string PsSingleQuote(string value)
        {
            return "'" + (value ?? "").Replace("'", "''") + "'";
        }

        private static CliResult Failure(string message)
        {
            CliResult result = new CliResult();
            result.ExitCode = 1;
            result.Error = message;
            return result;
        }
    }

    internal static class ElevationHelper
    {
        public const string ElevatedApplyArgument = "--elevated-apply";
        public const string ElevationTokenArgument = "--elevation-token";
        public const string CancelledMessage = "已取消管理员授权，设置未更改。";
        public const string SuccessMessage = "管理员模式设置已应用。";
        public const string NotElevatedMessage = "未获得管理员权限，无法应用管理员模式设置。";

        public static bool IsProcessElevated()
        {
            try
            {
                using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
                {
                    WindowsPrincipal principal = new WindowsPrincipal(identity);
                    return principal.IsInRole(WindowsBuiltInRole.Administrator);
                }
            }
            catch { return false; }
        }

        private static bool IsValidToken(string value)
        {
            if (string.IsNullOrEmpty(value) || value.Length != 32) return false;
            for (int i = 0; i < value.Length; i++)
            {
                char c = value[i];
                bool hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
                if (!hex) return false;
            }
            return true;
        }

        private static bool IsValidInvocation(string[] args, out string token)
        {
            token = "";
            if (args == null || args.Length == 0) return false;
            if (args[0] != ElevatedApplyArgument) return false;
            if (args.Length == 1) return true;
            if (args.Length == 3 && args[1] == ElevationTokenArgument && IsValidToken(args[2]))
            {
                token = args[2];
                return true;
            }
            return false;
        }

        public static int Run(string[] args)
        {
            string token;
            if (!IsValidInvocation(args, out token)) return 1;
            // Never accept test roots, extra paths or environment overrides in the elevated helper.
            if (AppEnvironment.TestMode) return 1;

            string resultPath = AppEnvironment.ElevationResultPath;
            try { if (File.Exists(resultPath)) File.Delete(resultPath); } catch { }

            bool elevated = IsProcessElevated();
            if (!elevated)
            {
                BackendService.WriteElevationReport(resultPath, false, NotElevatedMessage, 1, false, false, token, false);
                return 1;
            }

            bool ok = false;
            bool enabled = false;
            string message = SuccessMessage;
            int code = 1;
            try
            {
                BackendService service = new BackendService();
                RuntimeInfo info = service.LocateRuntime();
                if (info == null || string.IsNullOrEmpty(info.RootPath))
                {
                    throw new InvalidOperationException("无法确定后台组件目录。");
                }
                enabled = BackendService.IsElevationEnabledAt(info.ConfigPath);
                AppEnvironment.WriteTrayLog("elevation helper started enabled=" + enabled + " root=" + info.RootPath);
                if (IntegrityGuard.IsRestricted())
                {
                    throw new InvalidOperationException(IntegrityGuard.RestrictedMessage);
                }
                CliResult install = service.InstallEmbedded(info.RootPath, delegate(string text)
                {
                    AppEnvironment.WriteTrayLog("elevation helper install: " + text);
                });
                if (!install.Success)
                {
                    string detail = (install.Combined ?? "").Trim();
                    if (detail.Length == 0) detail = "退出码 " + install.ExitCode;
                    throw new InvalidOperationException("安装后台组件失败：" + detail);
                }
                service.RefreshRuntime();
                RuntimeInfo refreshed = service.Runtime;
                if (refreshed == null || !refreshed.Exists)
                {
                    throw new InvalidOperationException("后台运行时未就绪。");
                }
                enabled = BackendService.IsElevationEnabledAt(refreshed.ConfigPath);
                string metadataError;
                if (!BackendService.VerifyInstallMetadata(refreshed, enabled, out metadataError))
                {
                    throw new InvalidOperationException(metadataError);
                }
                TraySettings tray = TraySettings.Load();
                CliResult auto = service.ApplyAutoStart(tray.AutoStart, delegate(string text)
                {
                    AppEnvironment.WriteTrayLog("elevation helper autostart: " + text);
                });
                if (!auto.Success)
                {
                    string detail = (auto.Combined ?? "").Trim();
                    if (detail.Length == 0) detail = "退出码 " + auto.ExitCode;
                    throw new InvalidOperationException("应用开机自启设置失败：" + detail);
                }
                ok = true;
                code = 0;
                message = SuccessMessage;
            }
            catch (Exception ex)
            {
                ok = false;
                code = 1;
                string detail = (ex.Message ?? "").Trim();
                message = detail.Length == 0 ? "应用管理员模式设置失败。" : "应用管理员模式设置失败：" + detail;
                AppEnvironment.WriteTrayLog("elevation helper failed: " + ex);
            }
            BackendService.WriteElevationReport(resultPath, ok, message, code, true, enabled, token, false);
            return code;
        }
    }

    internal static class ProcessRunner
    {
        public static CliResult Run(string fileName, string arguments, int timeoutMilliseconds)
        {
            return RunCore(fileName, arguments, timeoutMilliseconds, Encoding.Default, false);
        }

        public static CliResult RunUtf8(string fileName, string arguments, int timeoutMilliseconds)
        {
            return RunCore(fileName, arguments, timeoutMilliseconds, new UTF8Encoding(false), true);
        }

        private static CliResult RunCore(string fileName, string arguments, int timeoutMilliseconds, Encoding outputEncoding, bool markUtf8)
        {
            CliResult result = new CliResult();
            StringBuilder stdout = new StringBuilder();
            StringBuilder stderr = new StringBuilder();
            try
            {
                ProcessStartInfo start = new ProcessStartInfo(fileName, arguments);
                start.UseShellExecute = false;
                start.CreateNoWindow = true;
                start.WindowStyle = ProcessWindowStyle.Hidden;
                start.RedirectStandardOutput = true;
                start.RedirectStandardError = true;
                start.StandardOutputEncoding = outputEncoding ?? Encoding.Default;
                start.StandardErrorEncoding = outputEncoding ?? Encoding.Default;
                if (markUtf8) start.EnvironmentVariables["SILENTUPDATE_UTF8"] = "1";
                try
                {
                    string processTemp = AppEnvironment.TestMode ? Path.Combine(AppEnvironment.TestRoot, ".process-temp") : Path.GetTempPath();
                    Directory.CreateDirectory(processTemp);
                    start.EnvironmentVariables["TEMP"] = processTemp;
                    start.EnvironmentVariables["TMP"] = processTemp;
                    if (AppEnvironment.TestMode) start.EnvironmentVariables["SILENTUPDATE_DEBUG"] = "1";
                }
                catch { }
                using (Process process = new Process())
                {
                    process.StartInfo = start;
                    process.OutputDataReceived += delegate(object sender, DataReceivedEventArgs e)
                    {
                        if (e.Data != null) stdout.AppendLine(e.Data);
                    };
                    process.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e)
                    {
                        if (e.Data != null) stderr.AppendLine(e.Data);
                    };
                    process.Start();
                    process.BeginOutputReadLine();
                    process.BeginErrorReadLine();
                    if (!process.WaitForExit(timeoutMilliseconds))
                    {
                        result.TimedOut = true;
                        result.ExitCode = 124;
                    }
                    else
                    {
                        process.WaitForExit();
                        result.ExitCode = process.ExitCode;
                    }
                }
            }
            catch (Exception ex)
            {
                result.ExitCode = 1;
                stderr.AppendLine(ex.Message);
            }
            result.Output = stdout.ToString();
            result.Error = stderr.ToString();
            return result;
        }
    }
}
