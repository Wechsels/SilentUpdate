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
        public readonly List<CliProgress> Progress = new List<CliProgress>();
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

    internal sealed class CliProgress
    {
        public string Event = "";
        public string PackageId = "";
        public string Name = "";
        public string Phase = "";
        public string Message = "";
        public string Status = "";
        public string ErrorCode = "";
        public string ErrorText = "";
        public string Outcome = "";
        public string Reason = "";
        public string FromVersion = "";
        public string ToVersion = "";
        public string AfterVersion = "";
        public bool Indeterminate = true;
        public int? Percent = null;
        public int Index = 0;
        public int Total = 0;
        public int Processed = 0;
        public int Succeeded = 0;
        public int Failed = 0;
        public int Pending = 0;
        public string Raw = "";

        public bool HasPercent { get { return !Indeterminate && Percent.HasValue; } }
    }

    internal static class CliProgressProtocol
    {
        public const string Prefix = "SU-PROGRESS ";

        public static bool IsProgressLine(string line)
        {
            if (string.IsNullOrEmpty(line)) return false;
            return line.TrimStart().StartsWith(Prefix, StringComparison.Ordinal);
        }

        public static bool TryParse(string line, out CliProgress progress)
        {
            progress = null;
            if (!IsProgressLine(line)) return false;
            string trimmed = line.TrimStart();
            string payload = trimmed.Substring(Prefix.Length).Trim();
            if (payload.Length == 0) return false;
            Dictionary<string, object> data;
            try
            {
                data = JsonUtil.ParseObject(payload);
            }
            catch
            {
                return false;
            }
            if (data == null || data.Count == 0) return false;
            string eventName = (JsonUtil.GetString(data, "event", "") ?? "").Trim().ToLowerInvariant();
            if (eventName.Length == 0) return false;
            CliProgress item = new CliProgress();
            item.Event = eventName;
            item.Raw = trimmed;
            item.PackageId = JsonUtil.GetString(data, "packageId", "");
            item.Name = JsonUtil.GetString(data, "name", "");
            item.Phase = JsonUtil.GetString(data, "phase", "").Trim().ToLowerInvariant();
            item.Message = JsonUtil.GetString(data, "message", "");
            item.Status = JsonUtil.GetString(data, "status", "").Trim().ToLowerInvariant();
            item.ErrorCode = JsonUtil.GetString(data, "errorCode", "");
            item.ErrorText = JsonUtil.GetString(data, "errorText", "");
            item.Outcome = JsonUtil.GetString(data, "outcome", "").Trim().ToLowerInvariant();
            item.Reason = JsonUtil.GetString(data, "reason", "");
            item.FromVersion = JsonUtil.GetString(data, "fromVersion", "");
            item.ToVersion = JsonUtil.GetString(data, "toVersion", "");
            item.AfterVersion = JsonUtil.GetString(data, "afterVersion", "");
            item.Index = JsonUtil.GetInt(data, "index", 0);
            item.Total = JsonUtil.GetInt(data, "total", 0);
            item.Processed = JsonUtil.GetInt(data, "processed", 0);
            item.Succeeded = JsonUtil.GetInt(data, "succeeded", 0);
            item.Failed = JsonUtil.GetInt(data, "failed", 0);
            item.Pending = JsonUtil.GetInt(data, "pending", 0);
            int percent = -1;
            object rawPercent = JsonUtil.GetAny(data, "percent", null);
            if (rawPercent != null)
            {
                try { percent = Convert.ToInt32(rawPercent, System.Globalization.CultureInfo.InvariantCulture); }
                catch { percent = -1; }
            }
            bool hasValidPercent = percent >= 0 && percent <= 100;
            item.Percent = hasValidPercent ? (int?)percent : null;
            bool declaredIndeterminate = JsonUtil.GetBool(data, "indeterminate", !hasValidPercent);
            item.Indeterminate = declaredIndeterminate || !hasValidPercent;
            if (item.Indeterminate) item.Percent = null;
            progress = item;
            return true;
        }
    }

    internal sealed class MonitorTaskSnapshot
    {
        public bool Exists;
        public bool Owned;
        public bool Enabled;
        public string RunLevel = "";
        public string State = "";
        public string UserId = "";
        public string LogonType = "";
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
        private volatile bool needsAdminRepair;
        private int repairInProgress;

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

        internal bool NeedsAdminRepair
        {
            get
            {
                RuntimeInfo info = LocateRuntime();
                if (info == null) return false;
                if (ElevationHelper.IsProcessElevated()) return false;
                if (HasAdminRepairMarker(info.RootPath)) return true;
                bool adminEnabled = IsElevationEnabledAt(info.ConfigPath);
                if (!adminEnabled && !info.Exists) return false;
                if (!IsRuntimeReady(info)) return adminEnabled;
                if (!string.Equals(info.Version, AppEnvironment.AppVersion, StringComparison.OrdinalIgnoreCase)) return adminEnabled;
                string metadataError;
                if (!VerifyInstallMetadata(info, adminEnabled, out metadataError)) return true;
                return needsAdminRepair;
            }
        }

        internal CliResult RepairAdminBackend(Action<string> log)
        {
            if (!NeedsAdminRepair)
            {
                CliResult noRepair = new CliResult();
                noRepair.ExitCode = 0;
                noRepair.Output = "后台组件无需管理员修复。";
                return noRepair;
            }
            if (Interlocked.CompareExchange(ref repairInProgress, 1, 0) != 0)
            {
                return Failure("管理员模式后台组件正在修复，请稍候。");
            }
            try
            {
                if (log == null) log = delegate(string message) { };
                CliResult result = ApplyElevation(IsElevationEnabled(), log);
                if (result == null || !result.Success)
                {
                    return result ?? Failure("管理员模式后台组件修复失败。");
                }
                RefreshRuntime();
                if (!AppEnvironment.TestMode)
                {
                    TraySettings tray = TraySettings.Load();
                    if (!EnsureBackend(tray.AutoStart, false, log))
                    {
                        return Failure("管理员授权已完成，但后台组件仍未就绪，请重试或查看日志。");
                    }
                }
                else
                {
                    needsAdminRepair = false;
                    RuntimeInfo info = LocateRuntime();
                    if (info != null) ClearAdminRepairMarker(info.RootPath);
                }
                CliResult success = new CliResult();
                success.ExitCode = 0;
                success.Output = "管理员模式后台组件已修复。";
                return success;
            }
            finally
            {
                Interlocked.Exchange(ref repairInProgress, 0);
            }
        }

        private void ClearAdminRepairIfFilesHealthy()
        {
            RuntimeInfo info = LocateRuntime();
            if (!IsRuntimeReady(info)) return;
            if (!string.Equals(info.Version, AppEnvironment.AppVersion, StringComparison.OrdinalIgnoreCase)) return;
            string metadataError;
            if (!VerifyInstallMetadata(info, IsElevationEnabledAt(info.ConfigPath), out metadataError)) return;
            needsAdminRepair = false;
        }

        internal static bool IsHighestRunLevel(string runLevel)
        {
            return string.Equals(runLevel, "Highest", StringComparison.OrdinalIgnoreCase)
                || string.Equals(runLevel, "HighestAvailable", StringComparison.OrdinalIgnoreCase);
        }

        internal static bool IsExactMonitorTaskName(string taskName)
        {
            if (string.IsNullOrWhiteSpace(taskName)) return false;
            if (!string.Equals(taskName, taskName.Trim(), StringComparison.Ordinal)) return false;
            if (taskName.IndexOfAny(new char[] { '*', '?', '[', ']', '\\', '/' }) >= 0) return false;
            foreach (char c in taskName)
            {
                if (char.IsControl(c)) return false;
            }
            return true;
        }

        internal static string AdminRepairMarkerPath(string runtimeRoot)
        {
            if (string.IsNullOrWhiteSpace(runtimeRoot)) return "";
            return Path.Combine(runtimeRoot, "admin-repair-required.txt");
        }

        internal static bool HasAdminRepairMarker(string runtimeRoot)
        {
            try
            {
                string path = AdminRepairMarkerPath(runtimeRoot);
                return path.Length > 0 && File.Exists(path);
            }
            catch { return false; }
        }

        internal static void WriteAdminRepairMarker(string runtimeRoot, string reason)
        {
            try
            {
                string path = AdminRepairMarkerPath(runtimeRoot);
                if (path.Length == 0) return;
                Directory.CreateDirectory(runtimeRoot);
                File.WriteAllText(path, reason ?? "", new UTF8Encoding(false));
            }
            catch { }
        }

        internal static void ClearAdminRepairMarker(string runtimeRoot)
        {
            try
            {
                string path = AdminRepairMarkerPath(runtimeRoot);
                if (path.Length > 0 && File.Exists(path)) File.Delete(path);
            }
            catch { }
        }

        internal static bool TryReadOriginalAdminMetadata(RuntimeInfo info, out string runLevel, out bool elevated)
        {
            runLevel = null;
            elevated = false;
            try
            {
                if (info == null || string.IsNullOrEmpty(info.InstallJsonPath) || !File.Exists(info.InstallJsonPath)) return false;
                Dictionary<string, object> metadata = JsonUtil.ReadObject(info.InstallJsonPath);
                string value = JsonUtil.GetString(metadata, "runLevel", "");
                if (string.IsNullOrEmpty(value)) return false;
                runLevel = value;
                elevated = JsonUtil.GetBool(metadata, "elevated", IsHighestRunLevel(value));
                return true;
            }
            catch { return false; }
        }

        internal static void RestoreOriginalAdminMetadata(RuntimeInfo info, string runLevel, bool elevated, out string error)
        {
            error = null;
            try
            {
                if (info == null || string.IsNullOrEmpty(info.InstallJsonPath)) throw new InvalidOperationException("后台运行时元数据路径不可用。");
                Dictionary<string, object> metadata;
                metadata = File.Exists(info.InstallJsonPath) ? JsonUtil.ReadObject(info.InstallJsonPath) : new Dictionary<string, object>();
                metadata["runLevel"] = string.IsNullOrEmpty(runLevel) ? "Limited" : runLevel;
                metadata["elevated"] = elevated;
                JsonUtil.WriteObjectAtomic(info.InstallJsonPath, metadata);
            }
            catch (Exception ex)
            {
                error = ex.Message;
            }
        }

        internal static bool TryCaptureMonitorTaskSnapshot(string taskName, string runtimeRoot, out MonitorTaskSnapshot snapshot, out string error)
        {
            snapshot = null;
            error = null;
            if (string.IsNullOrEmpty(taskName)) taskName = AppEnvironment.TaskName;
            if (!IsExactMonitorTaskName(taskName))
            {
                error = "计划任务名称无效或包含通配符，拒绝查询：" + taskName;
                return false;
            }
            try
            {
                string expected = Path.GetFullPath(Path.Combine(runtimeRoot, "scripts", "start-hidden.vbs"));
                string wscript = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\wscript.exe");
                string expectedArguments = "//B //Nologo \"" + expected + "\"";
                string script = "$ErrorActionPreference = 'Stop'; "
                    + "$name = " + PsSingleQuote(taskName) + "; "
                    + "if ([string]::IsNullOrWhiteSpace($name) -or $name.IndexOfAny([char[]]@('*','?','[',']')) -ge 0) { throw 'Invalid monitor task name.' }; "
                    + "$tasks = @(Get-ScheduledTask -TaskName $name -TaskPath '\\' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -eq $name -and $_.TaskPath -eq '\\' }); "
                    + "if ($tasks.Count -gt 1) { throw 'Ambiguous monitor task name.' }; "
                    + "$t = if ($tasks.Count -eq 1) { $tasks[0] } else { $null }; "
                    + "if ($null -eq $t) { Write-Output 'absent' } else { "
                    + "$actions = @($t.Actions); "
                    + "$owned = ($actions.Count -eq 1 -and ([string]$actions[0].Execute).Equals(" + PsSingleQuote(wscript) + ", [StringComparison]::OrdinalIgnoreCase) -and ([string]$actions[0].Arguments).Trim().Equals(" + PsSingleQuote(expectedArguments) + ", [StringComparison]::OrdinalIgnoreCase)); "
                    + "Write-Output ('exists=1;owned=' + [bool]$owned + ';enabled=' + [bool]$t.Settings.Enabled + ';runLevel=' + [string]$t.Principal.RunLevel + ';state=' + [string]$t.State + ';userId=' + [string]$t.Principal.UserId + ';logonType=' + [string]$t.Principal.LogonType) }";
                string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
                string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
                CliResult query = ProcessRunner.Run(powershell,
                    "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded, 15000);
                if (!query.Success)
                {
                    error = "无法读取原计划任务状态：" + query.Combined;
                    return false;
                }
                string output = (query.Output ?? "").Trim();
                snapshot = new MonitorTaskSnapshot();
                if (string.Equals(output, "absent", StringComparison.OrdinalIgnoreCase)) return true;
                Dictionary<string, string> values = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                foreach (string part in output.Split(';'))
                {
                    int index = part.IndexOf('=');
                    if (index > 0) values[part.Substring(0, index)] = part.Substring(index + 1);
                }
                string existsText;
                if (!values.TryGetValue("exists", out existsText) || existsText != "1")
                {
                    error = "无法识别原计划任务状态：" + output;
                    return false;
                }
                snapshot.Exists = true;
                string ownText;
                snapshot.Owned = values.TryGetValue("owned", out ownText) && string.Equals(ownText, "True", StringComparison.OrdinalIgnoreCase);
                string enabledText;
                snapshot.Enabled = values.TryGetValue("enabled", out enabledText) && string.Equals(enabledText, "True", StringComparison.OrdinalIgnoreCase);
                string value;
                if (values.TryGetValue("runLevel", out value)) snapshot.RunLevel = value;
                if (values.TryGetValue("state", out value)) snapshot.State = value;
                if (values.TryGetValue("userId", out value)) snapshot.UserId = value;
                if (values.TryGetValue("logonType", out value)) snapshot.LogonType = value;
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }

        internal static bool RestoreMonitorTaskSnapshot(string taskName, string runtimeRoot, MonitorTaskSnapshot original, out string error)
        {
            error = null;
            if (!IsExactMonitorTaskName(taskName))
            {
                error = "计划任务名称无效或包含通配符，拒绝恢复：" + taskName;
                return false;
            }
            try
            {
                if (original == null) { error = "原计划任务状态不可用。"; return false; }
                string expected = Path.GetFullPath(Path.Combine(runtimeRoot, "scripts", "start-hidden.vbs"));
                string wscript = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\wscript.exe");
                string expectedArguments = "//B //Nologo \"" + expected + "\"";
                string runLevel = IsHighestRunLevel(original.RunLevel) ? "Highest" : "Limited";
                string userId = string.IsNullOrWhiteSpace(original.UserId) ? (Environment.UserDomainName + "\\" + Environment.UserName) : original.UserId;
                string logonType = string.IsNullOrWhiteSpace(original.LogonType) ? "Interactive" : original.LogonType;
                if (string.Equals(logonType, "InteractiveToken", StringComparison.OrdinalIgnoreCase)) logonType = "Interactive";
                string wantEnabled = original.Enabled ? "$true" : "$false";
                string script = "$ErrorActionPreference = 'Stop'; "
                    + "$name = " + PsSingleQuote(taskName) + "; "
                    + "if ([string]::IsNullOrWhiteSpace($name) -or $name.IndexOfAny([char[]]@('*','?','[',']')) -ge 0) { throw 'Invalid monitor task name; refusing rollback.' }; "
                    + "$tasks = @(Get-ScheduledTask -TaskName $name -TaskPath '\\' -ErrorAction Stop | Where-Object { $_.TaskName -eq $name -and $_.TaskPath -eq '\\' }); "
                    + "if ($tasks.Count -ne 1) { throw 'Monitor task name is missing or ambiguous; refusing rollback.' }; "
                    + "$t = $tasks[0]; "
                    + "$actions = @($t.Actions); "
                    + "$owned = ($actions.Count -eq 1 -and ([string]$actions[0].Execute).Equals(" + PsSingleQuote(wscript) + ", [StringComparison]::OrdinalIgnoreCase) -and ([string]$actions[0].Arguments).Trim().Equals(" + PsSingleQuote(expectedArguments) + ", [StringComparison]::OrdinalIgnoreCase)); "
                    + "if (-not $owned) { throw 'Monitor task ownership check failed; refusing to rollback.' }; "
                    + "if (-not ([string]$t.Principal.RunLevel).Equals(" + PsSingleQuote(runLevel) + ", [StringComparison]::OrdinalIgnoreCase)) { "
                    + "$principal = New-ScheduledTaskPrincipal -UserId " + PsSingleQuote(userId) + " -LogonType " + PsSingleQuote(logonType) + " -RunLevel " + PsSingleQuote(runLevel) + "; "
                    + "Set-ScheduledTask -TaskName " + PsSingleQuote(taskName) + " -TaskPath '\\' -Principal $principal -ErrorAction Stop | Out-Null; "
                    + "$t = Get-ScheduledTask -TaskName " + PsSingleQuote(taskName) + " -TaskPath '\\' -ErrorAction Stop | Select-Object -First 1 }; "
                    + "if (" + wantEnabled + " -and -not [bool]$t.Settings.Enabled) { Enable-ScheduledTask -TaskName " + PsSingleQuote(taskName) + " -TaskPath '\\' -ErrorAction Stop | Out-Null }; "
                    + "if (-not " + wantEnabled + " -and [bool]$t.Settings.Enabled) { Disable-ScheduledTask -TaskName " + PsSingleQuote(taskName) + " -TaskPath '\\' -ErrorAction Stop | Out-Null }; "
                    + "Write-Output 'restored'";
                string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
                string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
                CliResult rollback = ProcessRunner.Run(powershell,
                    "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded, 30000);
                if (!rollback.Success)
                {
                    error = FirstNonEmpty(rollback.Combined, "退出码 " + rollback.ExitCode);
                    return false;
                }
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }

        internal static bool RollbackElevationHelperFailure(
            RuntimeInfo info,
            string taskName,
            MonitorTaskSnapshot originalTask,
            bool snapshotOk,
            string snapshotError,
            string originalRunValue,
            string originalMetadataRunLevel,
            bool? originalMetadataElevated,
            bool preserveRepairMarker,
            out string detail)
        {
            List<string> problems = new List<string>();
            bool taskAndMetadataRestored = false;
            if (!snapshotOk)
            {
                problems.Add("无法确认原计划任务归属：" + FirstNonEmpty(snapshotError, "状态查询失败"));
            }
            else if (originalTask == null || !originalTask.Exists)
            {
                problems.Add("原计划任务不存在，无法恢复原有启用状态和运行级别");
            }
            else if (!originalTask.Owned)
            {
                problems.Add("原计划任务不属于本程序，拒绝恢复其启用状态和运行级别");
            }
            else
            {
                string restoreError;
                if (!RestoreMonitorTaskSnapshot(taskName, info == null ? null : info.RootPath, originalTask, out restoreError))
                {
                    problems.Add("恢复原计划任务失败：" + FirstNonEmpty(restoreError, "未知错误"));
                }
                else
                {
                    taskAndMetadataRestored = true;
                    string runLevel = originalMetadataRunLevel;
                    bool elevated = originalMetadataElevated.HasValue ? originalMetadataElevated.Value : IsHighestRunLevel(originalTask.RunLevel);
                    if (string.IsNullOrEmpty(runLevel))
                    {
                        bool highest = IsHighestRunLevel(originalTask.RunLevel);
                        runLevel = highest ? "Highest" : "Limited";
                        elevated = highest;
                    }
                    else if (!originalMetadataElevated.HasValue)
                    {
                        elevated = IsHighestRunLevel(runLevel);
                    }
                    string metadataError;
                    RestoreOriginalAdminMetadata(info, runLevel, elevated, out metadataError);
                    if (!string.IsNullOrEmpty(metadataError))
                    {
                        taskAndMetadataRestored = false;
                        problems.Add("恢复后台权限元数据失败：" + metadataError);
                    }
                }
            }
            try
            {
                if (originalRunValue == null) AppEnvironment.DeleteRunValue();
                else AppEnvironment.SetRunValue(originalRunValue);
            }
            catch (Exception ex)
            {
                problems.Add("恢复开机自启注册表值失败：" + ex.Message);
            }
            if (taskAndMetadataRestored && problems.Count == 0)
            {
                if (info != null && !preserveRepairMarker) ClearAdminRepairMarker(info.RootPath);
                detail = "ok";
                return true;
            }
            string combined = problems.Count > 0 ? string.Join("；", problems.ToArray()) : "原计划任务状态未恢复";
            if (info != null) WriteAdminRepairMarker(info.RootPath, combined);
            detail = combined;
            return false;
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
            needsAdminRepair = false;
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
                needsAdminRepair = true;
                string suspendedMarker = Path.Combine(info.RootPath, "monitor.suspended");
                if (File.Exists(suspendedMarker))
                {
                    // Restore a backend that the previous full exit suspended, even while the runtime
                    // still awaits an elevated repair. Otherwise reopening the tray would leave it stopped.
                    CliResult resume = RunMonitorControl(info, "resume");
                    if (!resume.Success)
                    {
                        AppEnvironment.WriteTrayLog("admin resume failed: " + FirstNonEmpty(resume.Combined, "退出码 " + resume.ExitCode));
                    }
                    else
                    {
                        string resumeTask = string.IsNullOrEmpty(info.TaskName) ? Runtime.TaskName : info.TaskName;
                        bool verifyResumeTask = !AppEnvironment.TestMode || TaskExists(resumeTask);
                        if (verifyResumeTask)
                        {
                            string resumeStartError;
                            if (!EnsureExistingMonitorTaskRunning(out resumeStartError))
                            {
                                AppEnvironment.WriteTrayLog("admin resume task start failed: " + resumeStartError);
                            }
                        }
                    }
                }
                log("管理员模式已开启，后台组件的安装或修复需要管理员权限。请点击界面上的修复按钮以请求 Windows 授权。");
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
            if (File.Exists(Path.Combine(info.RootPath, "monitor.suspended")))
            {
                CliResult resume = RunMonitorControl(info, "resume");
                if (!resume.Success)
                {
                    log("未能恢复后台维护：" + FirstNonEmpty(resume.Combined, "退出码 " + resume.ExitCode));
                    return false;
                }
            }
            CliResult auto = ApplyAutoStart(autoStart, log);
            if (!auto.Success)
            {
                log("应用开机自启设置时出现警告：" + auto.Combined);
                if (adminModeEnabled && !processElevated)
                {
                    needsAdminRepair = true;
                    if (!AppEnvironment.TestMode)
                    {
                        log("管理员模式已开启，但后台计划任务或自启设置需要管理员授权修复；请点击界面上的修复按钮以请求 Windows 授权。");
                        return false;
                    }
                }
            }
            else if (adminModeEnabled && !processElevated)
            {
                string metadataError;
                if (!VerifyInstallMetadata(info, adminModeEnabled, out metadataError))
                {
                    needsAdminRepair = true;
                    log("管理员模式任务状态提示：" + metadataError + " 请点击界面上的修复按钮以请求 Windows 授权。");
                    if (!AppEnvironment.TestMode) return false;
                }
            }
            if (!needsAdminRepair)
            {
                RuntimeInfo current = LocateRuntime();
                if (current != null) ClearAdminRepairMarker(current.RootPath);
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
            return RunCliCore(command, timeoutSeconds, null);
        }

        private static bool IsUpdateCliCommand(string command)
        {
            if (string.IsNullOrEmpty(command)) return false;
            string trimmed = command.TrimStart();
            return trimmed.Equals("update", StringComparison.OrdinalIgnoreCase) ||
                   trimmed.StartsWith("update ", StringComparison.OrdinalIgnoreCase) ||
                   trimmed.StartsWith("update\t", StringComparison.OrdinalIgnoreCase);
        }

        private CliResult RunCliCore(string command, int timeoutSeconds, Action<CliProgress> progress)
        {
            RuntimeInfo info = Runtime;
            if (!File.Exists(info.CliScript))
            {
                return Failure("后台命令脚本不存在：" + info.CliScript);
            }
            string effectiveCommand = command ?? "";
            if (progress != null && IsUpdateCliCommand(effectiveCommand) &&
                effectiveCommand.IndexOf("--progress", StringComparison.OrdinalIgnoreCase) < 0)
            {
                effectiveCommand = effectiveCommand.TrimEnd() + " --progress";
            }
            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
            string args = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " + Quote(info.CliScript) + " " + effectiveCommand;
            return ProcessRunner.RunUtf8(powershell, args, timeoutSeconds * 1000, progress);
        }

        public void RunCliAsync(string command, int timeoutSeconds, Action<CliResult> callback)
        {
            RunCliAsync(command, timeoutSeconds, callback, null);
        }

        public void RunCliAsync(string command, int timeoutSeconds, Action<CliResult> callback, Action<CliProgress> progress)
        {
            Thread thread = new Thread(delegate()
            {
                CliResult result;
                try
                {
                    result = RunCliCore(command, timeoutSeconds, progress);
                }
                catch (Exception ex)
                {
                    result = Failure("无法启动操作：" + ex.Message);
                }
                if (callback != null) callback(result);
            });
            thread.IsBackground = true;
            thread.Start();
        }

        private static bool SupportsDiscreteSuspend(RuntimeInfo info)
        {
            try
            {
                if (info == null || string.IsNullOrEmpty(info.RootPath)) return false;
                string script = Path.Combine(info.ScriptsPath, "set-monitor.ps1");
                string monitor = Path.Combine(info.RootPath, "modules\\SilentUpdate\\Private\\Monitor.ps1");
                if (!File.Exists(script) || !File.Exists(monitor)) return false;
                string scriptText = File.ReadAllText(script);
                string monitorText = File.ReadAllText(monitor);
                return scriptText.IndexOf("monitor.suspended", StringComparison.OrdinalIgnoreCase) >= 0
                    && scriptText.IndexOf("'suspend'", StringComparison.OrdinalIgnoreCase) >= 0
                    && monitorText.IndexOf("Test-SUMonitorSuspended", StringComparison.OrdinalIgnoreCase) >= 0;
            }
            catch
            {
                return false;
            }
        }

        private static CliResult RunLegacyMonitorControl(RuntimeInfo info, string mode)
        {
            string manifest = Path.Combine(info.RootPath, "modules\\SilentUpdate\\SilentUpdate.psd1");
            if (!File.Exists(manifest))
            {
                return Failure("旧版后台组件缺少模块清单，无法安全停止：" + manifest);
            }
            string root = info.RootPath;
            string marker = Path.Combine(root, "monitor.suspended");
            bool suspend = string.Equals(mode, "suspend", StringComparison.OrdinalIgnoreCase);
            string script = "$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'; "
                + "Import-Module -Name " + PsSingleQuote(manifest) + " -Force; "
                + "Initialize-SUEnvironment -RootPath " + PsSingleQuote(root) + "; "
                + "$marker = " + PsSingleQuote(marker) + "; "
                + "$global:SULegacyStampFromMarker = ''; $global:SULegacyOwnedStamp = ''; $global:SULegacyOutcome = ''; ";
            if (suspend)
            {
                // 2.2.0 has no monitor.suspended support: use its own stopRequested protocol, which
                // also lets an in-flight installer finish before both service locks become free.
                // The marker stores the timestamp we own so retries and resume never overwrite or
                // clear a stop request raised by install/uninstall or another process.
                script += "if ([IO.File]::Exists($marker)) { try { $global:SULegacyStampFromMarker = ([IO.File]::ReadAllText($marker)).Trim() } catch { $global:SULegacyStampFromMarker = '' } }; "
                    + "[void](Update-SUControl -Mutate { "
                    + "param($c) "
                    + "if ($c.stopRequested) { "
                    + "if ($global:SULegacyStampFromMarker -and [string]$c.stopRequestedAtUtc -eq $global:SULegacyStampFromMarker) { $global:SULegacyOutcome = 'own'; $global:SULegacyOwnedStamp = $global:SULegacyStampFromMarker } "
                    + "else { $global:SULegacyOutcome = 'external' } "
                    + "} else { "
                    + "$stamp = [DateTime]::UtcNow.ToString('o'); "
                    + "$c.stopRequested = $true; $c.stopRequestedAtUtc = $stamp; "
                    + "$global:SULegacyOutcome = 'set'; $global:SULegacyOwnedStamp = $stamp "
                    + "} }); "
                    + "if ($global:SULegacyOutcome -eq 'set') { "
                    + "try { [IO.File]::WriteAllText($marker, $global:SULegacyOwnedStamp, (New-Object Text.UTF8Encoding($false))) } "
                    + "catch { "
                    + "try { [void](Update-SUControl -Mutate { param($c) if ($c.stopRequested -and [string]$c.stopRequestedAtUtc -eq $global:SULegacyOwnedStamp) { $c.stopRequested = $false; $c.stopRequestedAtUtc = $null } }) } catch { }; "
                    + "try { if ([IO.File]::Exists($marker) -and ([IO.File]::ReadAllText($marker)).Trim() -eq '') { [IO.File]::Delete($marker) } } catch { }; "
                    + "throw } "
                    + "} elseif ($global:SULegacyOutcome -eq 'external') { "
                    + "[IO.File]::WriteAllText($marker, '', (New-Object Text.UTF8Encoding($false))) "
                    + "}; "
                    + "if (-not (Wait-SUServiceQuiescent -RuntimeRoot " + PsSingleQuote(root) + " -TimeoutSeconds 15)) { exit 3 }";
            }
            else
            {
                // Clear only the stop request whose timestamp is recorded in our marker.
                script += "if ([IO.File]::Exists($marker)) { "
                    + "try { $global:SULegacyStampFromMarker = ([IO.File]::ReadAllText($marker)).Trim() } catch { $global:SULegacyStampFromMarker = '' }; "
                    + "[void](Update-SUControl -Mutate { "
                    + "param($c) "
                    + "if ($global:SULegacyStampFromMarker -and $c.stopRequested -and [string]$c.stopRequestedAtUtc -eq $global:SULegacyStampFromMarker) { "
                    + "$c.stopRequested = $false; $c.stopRequestedAtUtc = $null "
                    + "} }); "
                    + "[IO.File]::Delete($marker) "
                    + "}";
            }
            string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
            return ProcessRunner.Run(powershell,
                "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded, 30000);
        }

        private static CliResult RunMonitorControl(RuntimeInfo info, string mode)
        {
            if (string.Equals(mode, "suspend", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(mode, "resume", StringComparison.OrdinalIgnoreCase))
            {
                if (!SupportsDiscreteSuspend(info)) return RunLegacyMonitorControl(info, mode);
            }
            string script = Path.Combine(info.ScriptsPath, "set-monitor.ps1");
            return ProcessRunner.Run(Path.Combine(Environment.SystemDirectory, "WindowsPowerShell\\v1.0\\powershell.exe"),
                "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " + Quote(script) + " " + mode, 30000);
        }

        public CliResult SuspendBackend()
        {
            RuntimeInfo info = LocateRuntime();
            return info.Exists ? RunMonitorControl(info, "suspend") : new CliResult { ExitCode = 0 };
        }

        public CliResult ApplyAutoStart(bool enabled, Action<string> log)
        {
            bool adminMode = IsElevationEnabled();
            bool elevated = ElevationHelper.IsProcessElevated();
            if (adminMode && !elevated)
            {
                // The Highest/Limited task is maintained by the elevated helper; never register,
                // re-enable or elevate the task from this non-elevated process. It is still safe to
                // verify the existing explicitly authorized task and trigger it through Task Scheduler.
                if (!enabled)
                {
                    AppEnvironment.DeleteRunValue();
                    string disableError;
                    if (!VerifyMonitorTaskState(false, out disableError))
                    {
                        needsAdminRepair = true;
                        return Failure("管理员模式下停用后台计划任务需要管理员权限：" + disableError +
                            " 请点击界面上的修复按钮以请求 Windows 授权。");
                    }
                    ClearAdminRepairIfFilesHealthy();
                    CliResult skippedDisabled = new CliResult();
                    skippedDisabled.ExitCode = 0;
                    skippedDisabled.Output = "管理员模式下后台计划任务由管理员授权助手维护。";
                    return skippedDisabled;
                }
                string taskName = Runtime.TaskName;
                if (string.IsNullOrEmpty(taskName)) taskName = AppEnvironment.TaskName;
                bool verifyTask = !AppEnvironment.TestMode || TaskExists(taskName);
                if (verifyTask)
                {
                    string taskStateError;
                    if (!VerifyMonitorTaskState(true, out taskStateError))
                    {
                        needsAdminRepair = true;
                        return Failure("管理员模式下后台计划任务不可用：" + taskStateError +
                            " 请点击界面上的修复按钮以请求 Windows 授权。");
                    }
                }
                try
                {
                    string stable = EnsureStableCopy();
                    AppEnvironment.SetRunValue("\"" + stable + "\" --tray");
                }
                catch (Exception ex)
                {
                    return Failure("写入开机自启失败：" + ex.Message);
                }
                if (verifyTask)
                {
                    string startError;
                    if (!EnsureExistingMonitorTaskRunning(out startError))
                    {
                        needsAdminRepair = true;
                        return Failure(startError);
                    }
                }
                ClearAdminRepairIfFilesHealthy();
                CliResult skipped = new CliResult();
                skipped.ExitCode = 0;
                skipped.Output = "管理员模式下后台计划任务由管理员授权助手维护。";
                return skipped;
            }

            // Verify the task's action against this runtime before starting or disabling it.
            CliResult task = RunMonitorControl(Runtime, enabled ? "enable" : "disable");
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

        private bool TryGetMonitorTaskState(string taskName, out bool exists, out bool enabled, out string state, out string runLevel, out string error)
        {
            exists = false;
            enabled = false;
            state = "";
            runLevel = "";
            error = null;
            if (string.IsNullOrEmpty(taskName)) taskName = AppEnvironment.TaskName;
            if (!IsExactMonitorTaskName(taskName))
            {
                error = "计划任务名称无效或包含通配符，拒绝查询：" + taskName;
                return false;
            }
            string script = "$ErrorActionPreference = 'Stop'; "
                + "$name = " + PsSingleQuote(taskName) + "; "
                + "if ([string]::IsNullOrWhiteSpace($name) -or $name.IndexOfAny([char[]]@('*','?','[',']')) -ge 0) { throw 'Invalid monitor task name.' }; "
                + "$tasks = @(Get-ScheduledTask -TaskName $name -TaskPath '\\' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -eq $name -and $_.TaskPath -eq '\\' }); "
                + "if ($tasks.Count -gt 1) { throw 'Ambiguous monitor task name.' }; "
                + "$t = if ($tasks.Count -eq 1) { $tasks[0] } else { $null }; "
                + "if ($null -eq $t) { Write-Output 'absent' } else { Write-Output ('enabled=' + [bool]$t.Settings.Enabled + ';state=' + [string]$t.State + ';runLevel=' + [string]$t.Principal.RunLevel) }";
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
                return true;
            }
            if (output.StartsWith("enabled=", StringComparison.OrdinalIgnoreCase))
            {
                string[] parts = output.Split(';');
                enabled = string.Equals(parts[0], "enabled=True", StringComparison.OrdinalIgnoreCase);
                for (int i = 1; i < parts.Length; i++)
                {
                    if (parts[i].StartsWith("state=", StringComparison.OrdinalIgnoreCase))
                        state = parts[i].Substring("state=".Length);
                    else if (parts[i].StartsWith("runLevel=", StringComparison.OrdinalIgnoreCase))
                        runLevel = parts[i].Substring("runLevel=".Length);
                }
                exists = true;
                return true;
            }
            error = "无法识别计划任务状态：" + output;
            return false;
        }

        private bool VerifyMonitorTaskState(bool enabled, out string error)
        {
            bool exists;
            bool taskEnabled;
            string state;
            string runLevel;
            if (!TryGetMonitorTaskState(Runtime.TaskName, out exists, out taskEnabled, out state, out runLevel, out error)) return false;
            if (!exists)
            {
                if (enabled)
                {
                    error = "启用开机自启后未找到计划任务：" + Runtime.TaskName;
                    return false;
                }
                return true;
            }
            if (enabled && !taskEnabled)
            {
                error = "开机自启计划任务未处于启用状态：" + Runtime.TaskName;
                return false;
            }
            if (!enabled && taskEnabled)
            {
                error = "开机自启计划任务未能停用：" + Runtime.TaskName;
                return false;
            }
            return true;
        }

        private bool EnsureExistingMonitorTaskRunning(out string error)
        {
            error = null;
            string taskName = Runtime.TaskName;
            if (string.IsNullOrEmpty(taskName)) taskName = AppEnvironment.TaskName;
            if (!IsExactMonitorTaskName(taskName))
            {
                error = "计划任务名称无效或包含通配符，拒绝启动：" + taskName;
                return false;
            }
            if (IsMonitorAlive()) return true;
            bool exists;
            bool taskEnabled;
            string state;
            string runLevel;
            if (!TryGetMonitorTaskState(taskName, out exists, out taskEnabled, out state, out runLevel, out error))
            {
                error = "无法读取管理员模式计划任务状态：" + error;
                return false;
            }
            if (!exists || !taskEnabled)
            {
                error = "管理员模式计划任务不存在或未启用：" + taskName;
                return false;
            }
            if (!IsHighestRunLevel(runLevel))
            {
                error = "管理员模式计划任务未以最高权限运行：" + taskName;
                return false;
            }
            if (string.Equals(state, "Running", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(state, "Queued", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            CliResult started = ProcessRunner.Run(SchtasksPath, "/Run /TN " + Quote("\\" + taskName), 15000);
            if (!started.Success)
            {
                string detail = FirstNonEmpty(started.Combined, "退出码 " + started.ExitCode);
                error = "启动现有管理员模式后台计划任务失败：" + detail;
                AppEnvironment.WriteTrayLog("start existing monitor task failed: " + error);
                return false;
            }
            AppEnvironment.WriteTrayLog("start existing monitor task requested: " + taskName);
            return true;
        }

        public CliResult ApplyElevation(bool enabled, Action<string> log)
        {
            string token = Guid.NewGuid().ToString("N");
            CliResult result = AppEnvironment.TestMode
                ? ApplyElevationTestMode(enabled, log, token)
                : ApplyElevationReal(enabled, log, token);
            if (result != null && result.Success)
            {
                needsAdminRepair = false;
                RuntimeInfo info = LocateRuntime();
                if (info != null) ClearAdminRepairMarker(info.RootPath);
            }
            return result;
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
                string message = current.Message ?? "";
                if (message.IndexOf("canceled", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    message.IndexOf("cancelled", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    message.IndexOf("1223", StringComparison.Ordinal) >= 0) return true;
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
            if (!IsExactMonitorTaskName(taskName)) return false;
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
            // Only isolated tests can lower this, and only to the safer standard-user path.
            if (AppEnvironment.SimulateStandardUser) return false;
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
            RuntimeInfo info = null;
            string helperTaskName = null;
            MonitorTaskSnapshot originalTask = null;
            bool snapshotOk = false;
            string snapshotError = null;
            string originalRunValue = null;
            string originalMetadataRunLevel = null;
            bool originalMetadataElevated = false;
            bool hasOriginalMetadata = false;
            bool hadRepairMarker = false;
            bool installCompleted = false;
            try
            {
                BackendService service = new BackendService();
                info = service.LocateRuntime();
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
                helperTaskName = string.IsNullOrEmpty(info.TaskName) ? AppEnvironment.TaskName : info.TaskName;
                snapshotOk = BackendService.TryCaptureMonitorTaskSnapshot(helperTaskName, info.RootPath, out originalTask, out snapshotError);
                originalRunValue = AppEnvironment.GetRunValue();
                hasOriginalMetadata = BackendService.TryReadOriginalAdminMetadata(info, out originalMetadataRunLevel, out originalMetadataElevated);
                hadRepairMarker = BackendService.HasAdminRepairMarker(info.RootPath);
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
                installCompleted = true;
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
                BackendService.ClearAdminRepairMarker(refreshed.RootPath);
                ok = true;
                code = 0;
                message = SuccessMessage;
            }
            catch (Exception ex)
            {
                ok = false;
                code = 1;
                string detail = (ex.Message ?? "").Trim();
                if (installCompleted && info != null)
                {
                    string rollbackDetail;
                    bool rolledBack = BackendService.RollbackElevationHelperFailure(
                        info,
                        string.IsNullOrEmpty(helperTaskName) ? AppEnvironment.TaskName : helperTaskName,
                        originalTask,
                        snapshotOk,
                        snapshotError,
                        originalRunValue,
                        originalMetadataRunLevel,
                        hasOriginalMetadata ? (bool?)originalMetadataElevated : null,
                        hadRepairMarker,
                        out rollbackDetail);
                    if (rolledBack)
                    {
                        detail += "；已恢复原有后台计划任务状态与开机自启设置。";
                    }
                    else
                    {
                        detail += "；无法安全恢复原有后台计划任务状态：" + rollbackDetail + "。请点击界面上的修复按钮以管理员权限修复。";
                    }
                }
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
            return RunCore(fileName, arguments, timeoutMilliseconds, Encoding.Default, false, null);
        }

        public static CliResult RunUtf8(string fileName, string arguments, int timeoutMilliseconds)
        {
            return RunCore(fileName, arguments, timeoutMilliseconds, new UTF8Encoding(false), true, null);
        }

        public static CliResult RunUtf8(string fileName, string arguments, int timeoutMilliseconds, Action<CliProgress> progress)
        {
            return RunCore(fileName, arguments, timeoutMilliseconds, new UTF8Encoding(false), true, progress);
        }

        private static void HandleCapturedLine(string line, bool isError, StringBuilder stdout, StringBuilder stderr,
            CliResult result, Action<CliProgress> progress, object progressGate)
        {
            if (line == null) return;
            string[] parts = line.Split(new char[] { '\r', '\n' }, StringSplitOptions.None);
            for (int i = 0; i < parts.Length; i++)
            {
                string part = parts[i];
                if (CliProgressProtocol.IsProgressLine(part))
                {
                    CliProgress parsed;
                    if (CliProgressProtocol.TryParse(part, out parsed))
                    {
                        lock (progressGate)
                        {
                            result.Progress.Add(parsed);
                            if (progress != null)
                            {
                                try { progress(parsed); }
                                catch { }
                            }
                        }
                    }
                    continue;
                }
                if (parts.Length > 1 && part.Length == 0) continue;
                if (isError) stderr.AppendLine(part);
                else stdout.AppendLine(part);
            }
        }

        private static CliResult RunCore(string fileName, string arguments, int timeoutMilliseconds, Encoding outputEncoding, bool markUtf8, Action<CliProgress> progress)
        {
            CliResult result = new CliResult();
            StringBuilder stdout = new StringBuilder();
            StringBuilder stderr = new StringBuilder();
            object progressGate = new object();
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
                        HandleCapturedLine(e.Data, false, stdout, stderr, result, progress, progressGate);
                    };
                    process.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e)
                    {
                        HandleCapturedLine(e.Data, true, stdout, stderr, result, progress, progressGate);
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
