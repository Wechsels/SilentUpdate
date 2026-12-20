using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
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

    internal sealed class BackendService
    {
        private readonly object runtimeLock = new object();
        private RuntimeInfo runtime;

        public BackendService()
        {
            runtime = LocateRuntime();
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
            RuntimeInfo info = LocateRuntime();
            bool ready = IsRuntimeReady(info);
            bool versionMatches = ready && string.Equals(info.Version, AppEnvironment.AppVersion, StringComparison.OrdinalIgnoreCase);
            bool needInstall = force || !versionMatches;
            if (!needInstall && autoStart && !IsMonitorAlive() && !TaskExists(info.TaskName))
            {
                needInstall = true;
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
            return true;
        }

        private CliResult InstallEmbedded(string runtimeRoot, Action<string> log)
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
                return Failure(ex.Message);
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
            // Verify the task's action against this runtime before starting or disabling it.
            string script = Path.Combine(Runtime.ScriptsPath, "set-monitor.ps1");
            var task = ProcessRunner.Run(Path.Combine(Environment.SystemDirectory, "WindowsPowerShell\\v1.0\\powershell.exe"),
                "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " + Quote(script) +
                (enabled ? " enable" : " disable"), 30000);
            if (!enabled) AppEnvironment.DeleteRunValue();
            if (!task.Success) return task;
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
