using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Security.AccessControl;
using System.Security.Cryptography;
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
        public string ReasonText = "";
        public string Outcome = "";
        public string Reason = "";
        public string Verification = "";
        public bool Success = false;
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
        public int SkippedCount = 0;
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
            item.ReasonText = JsonUtil.GetString(data, "reasonText", "");
            item.Outcome = JsonUtil.GetString(data, "outcome", "").Trim().ToLowerInvariant();
            item.Reason = JsonUtil.GetString(data, "reason", "");
            item.Verification = (JsonUtil.GetString(data, "verification", "") ?? "").Trim().ToLowerInvariant();
            item.Success = JsonUtil.GetBool(data, "success", false);
            item.FromVersion = JsonUtil.GetString(data, "fromVersion", "");
            item.ToVersion = JsonUtil.GetString(data, "toVersion", "");
            item.AfterVersion = JsonUtil.GetString(data, "afterVersion", "");
            item.Index = JsonUtil.GetInt(data, "index", 0);
            item.Total = JsonUtil.GetInt(data, "total", 0);
            item.Processed = JsonUtil.GetInt(data, "processed", 0);
            item.Succeeded = JsonUtil.GetInt(data, "succeeded", 0);
            item.Failed = JsonUtil.GetInt(data, "failed", 0);
            item.Pending = JsonUtil.GetInt(data, "pending", 0);
            item.SkippedCount = JsonUtil.GetInt(data, "skippedCount", 0);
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

    internal static class PathAclGuard
    {
        internal const long WriteMask =
            (long)FileSystemRights.WriteData |
            (long)FileSystemRights.AppendData |
            (long)FileSystemRights.WriteExtendedAttributes |
            (long)FileSystemRights.WriteAttributes |
            (long)FileSystemRights.Delete |
            (long)FileSystemRights.DeleteSubdirectoriesAndFiles |
            (long)FileSystemRights.ChangePermissions |
            (long)FileSystemRights.TakeOwnership;

        internal const long ContentWriteMask =
            (long)FileSystemRights.WriteData |
            (long)FileSystemRights.AppendData |
            (long)FileSystemRights.WriteExtendedAttributes |
            (long)FileSystemRights.WriteAttributes |
            (long)FileSystemRights.ChangePermissions |
            (long)FileSystemRights.TakeOwnership;

        public static bool IsTrustedSid(SecurityIdentifier sid)
        {
            if (sid == null) return false;
            try
            {
                return sid.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid) ||
                    sid.IsWellKnown(WellKnownSidType.LocalSystemSid);
            }
            catch { return false; }
        }

        private static SecurityIdentifier GetCurrentUserSid()
        {
            try { return WindowsIdentity.GetCurrent().User; }
            catch { return null; }
        }

        private static FileSystemSecurity ReadSecurity(string path, bool isDirectory)
        {
            AccessControlSections sections = AccessControlSections.Access | AccessControlSections.Owner;
            if (isDirectory) return new DirectoryInfo(path).GetAccessControl(sections);
            return new FileInfo(path).GetAccessControl(sections);
        }

        private static bool IsOwnerTrusted(FileSystemSecurity security)
        {
            try
            {
                SecurityIdentifier owner = security.GetOwner(typeof(SecurityIdentifier)) as SecurityIdentifier;
                return IsTrustedSid(owner);
            }
            catch { return false; }
        }

        private static bool IsReadOnlyPathProtected(string path, bool isDirectory, bool requireProtected)
        {
            try
            {
                if (!File.Exists(path) && !Directory.Exists(path)) return false;
                FileSystemSecurity security = ReadSecurity(path, isDirectory);
                if (requireProtected && !security.AreAccessRulesProtected) return false;
                if (!IsOwnerTrusted(security)) return false;
                foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
                {
                    if (rule.AccessControlType != AccessControlType.Allow) continue;
                    long rights = ((long)rule.FileSystemRights) & WriteMask;
                    if (rights == 0) continue;
                    SecurityIdentifier sid = rule.IdentityReference as SecurityIdentifier;
                    if (IsTrustedSid(sid)) continue;
                    return false;
                }
                return true;
            }
            catch { return false; }
        }

        private static bool IsRuntimeRootProtected(string path)
        {
            try
            {
                if (!Directory.Exists(path)) return false;
                FileSystemSecurity security = ReadSecurity(path, true);
                if (!security.AreAccessRulesProtected) return false;
                if (!IsOwnerTrusted(security)) return false;
                SecurityIdentifier user = GetCurrentUserSid();
                foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
                {
                    if (rule.AccessControlType != AccessControlType.Allow) continue;
                    long rights = ((long)rule.FileSystemRights) & WriteMask;
                    if (rights == 0) continue;
                    SecurityIdentifier sid = rule.IdentityReference as SecurityIdentifier;
                    if (IsTrustedSid(sid)) continue;
                    bool allowed = false;
                    if (user != null && sid != null && sid.Equals(user))
                    {
                        bool inheritOnly = (rule.PropagationFlags & PropagationFlags.InheritOnly) != 0;
                        bool objectOnly = (rule.InheritanceFlags & InheritanceFlags.ObjectInherit) != 0 &&
                            (rule.InheritanceFlags & InheritanceFlags.ContainerInherit) == 0;
                        if (inheritOnly && objectOnly)
                        {
                            allowed = true;
                        }
                        else if (rule.InheritanceFlags == InheritanceFlags.None &&
                            (rights & ~((long)FileSystemRights.WriteData)) == 0)
                        {
                            allowed = true;
                        }
                    }
                    if (!allowed) return false;
                }
                return true;
            }
            catch { return false; }
        }

        private static bool IsTreeReadOnlyProtected(string root, bool requireExists)
        {
            if (!Directory.Exists(root))
            {
                return !requireExists;
            }
            Stack<string> stack = new Stack<string>();
            stack.Push(root);
            while (stack.Count > 0)
            {
                string current = stack.Pop();
                FileAttributes attributes;
                try { attributes = File.GetAttributes(current); }
                catch { return false; }
                if ((attributes & FileAttributes.ReparsePoint) != 0) return false;
                bool isDirectory = (attributes & FileAttributes.Directory) != 0;
                if (!IsReadOnlyPathProtected(current, isDirectory, true)) return false;
                if (isDirectory)
                {
                    try
                    {
                        foreach (string child in Directory.GetFileSystemEntries(current))
                        {
                            stack.Push(child);
                        }
                    }
                    catch { return false; }
                }
            }
            return true;
        }

        public static bool IsRuntimeAdminProtected(string runtimeRoot)
        {
            try
            {
                if (string.IsNullOrEmpty(runtimeRoot)) return false;
                string root = Path.GetFullPath(runtimeRoot).TrimEnd('\\');
                if (!IsRuntimeRootProtected(root)) return false;
                if (!IsTreeReadOnlyProtected(Path.Combine(root, "scripts"), true)) return false;
                if (!IsTreeReadOnlyProtected(Path.Combine(root, "modules"), true)) return false;
                if (!IsTreeReadOnlyProtected(Path.Combine(root, "resources"), false)) return false;
                string installJson = Path.Combine(root, "install.json");
                if (File.Exists(installJson) && !IsReadOnlyPathProtected(installJson, false, true)) return false;
                return true;
            }
            catch { return false; }
        }

        public static bool IsReportDirectoryProtected(string directory)
        {
            try
            {
                if (string.IsNullOrEmpty(directory) || !Directory.Exists(directory)) return false;
                FileSystemSecurity security = ReadSecurity(directory, true);
                if (!security.AreAccessRulesProtected) return false;
                if (!IsOwnerTrusted(security)) return false;
                SecurityIdentifier user = GetCurrentUserSid();
                foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
                {
                    if (rule.AccessControlType != AccessControlType.Allow) continue;
                    long contentWrite = ((long)rule.FileSystemRights) & ContentWriteMask;
                    long anyWrite = ((long)rule.FileSystemRights) & WriteMask;
                    if (anyWrite == 0) continue;
                    SecurityIdentifier sid = rule.IdentityReference as SecurityIdentifier;
                    if (IsTrustedSid(sid)) continue;
                    if (user != null && sid != null && sid.Equals(user) && contentWrite == 0) continue;
                    return false;
                }
                return true;
            }
            catch { return false; }
        }

        public static bool IsReportFileProtected(string path)
        {
            try
            {
                if (string.IsNullOrEmpty(path) || !File.Exists(path)) return false;
                FileSystemSecurity security = ReadSecurity(path, false);
                if (!IsOwnerTrusted(security)) return false;
                SecurityIdentifier user = GetCurrentUserSid();
                foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
                {
                    if (rule.AccessControlType != AccessControlType.Allow) continue;
                    long anyWrite = ((long)rule.FileSystemRights) & WriteMask;
                    if (anyWrite == 0) continue;
                    SecurityIdentifier sid = rule.IdentityReference as SecurityIdentifier;
                    if (IsTrustedSid(sid)) continue;
                    if (user != null && sid != null && sid.Equals(user) && (anyWrite & ContentWriteMask) == 0) continue;
                    return false;
                }
                return true;
            }
            catch { return false; }
        }

        public static bool IsAdminOnlyDirectoryProtected(string directory)
        {
            try
            {
                if (string.IsNullOrEmpty(directory) || !Directory.Exists(directory)) return false;
                FileSystemSecurity security = ReadSecurity(directory, true);
                if (!security.AreAccessRulesProtected) return false;
                if (!IsOwnerTrusted(security)) return false;
                foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
                {
                    SecurityIdentifier sid = rule.IdentityReference as SecurityIdentifier;
                    if (!IsTrustedSid(sid)) return false;
                }
                return true;
            }
            catch { return false; }
        }

        public static bool TryCreateAdminOnlyDirectory(string path, out string error)
        {
            error = null;
            try
            {
                if (Directory.Exists(path) || File.Exists(path))
                {
                    error = "目标目录已存在。";
                    return false;
                }
                SecurityIdentifier admin = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
                SecurityIdentifier system = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
                InheritanceFlags inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
                DirectorySecurity security = new DirectorySecurity();
                security.SetAccessRuleProtection(true, false);
                security.AddAccessRule(new FileSystemAccessRule(admin, FileSystemRights.FullControl, inherit, PropagationFlags.None, AccessControlType.Allow));
                security.AddAccessRule(new FileSystemAccessRule(system, FileSystemRights.FullControl, inherit, PropagationFlags.None, AccessControlType.Allow));
                try { security.SetOwner(admin); }
                catch (Exception ex)
                {
                    error = "无法设置私有目录所有者：" + ex.Message;
                    return false;
                }
                Directory.CreateDirectory(path, security);
                if (!IsAdminOnlyDirectoryProtected(path))
                {
                    error = "私有目录 ACL 校验失败。";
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

        public static bool TryCreateProtectedDirectory(string path, out string error)
        {
            error = null;
            try
            {
                if (Directory.Exists(path) || File.Exists(path))
                {
                    error = "目标目录已存在。";
                    return false;
                }
                SecurityIdentifier admin = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
                SecurityIdentifier system = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
                SecurityIdentifier user = GetCurrentUserSid();
                if (user == null)
                {
                    error = "无法确定当前用户标识。";
                    return false;
                }
                InheritanceFlags inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
                DirectorySecurity security = new DirectorySecurity();
                security.SetAccessRuleProtection(true, false);
                security.AddAccessRule(new FileSystemAccessRule(admin, FileSystemRights.FullControl, inherit, PropagationFlags.None, AccessControlType.Allow));
                security.AddAccessRule(new FileSystemAccessRule(system, FileSystemRights.FullControl, inherit, PropagationFlags.None, AccessControlType.Allow));
                security.AddAccessRule(new FileSystemAccessRule(user, FileSystemRights.ReadAndExecute, inherit, PropagationFlags.None, AccessControlType.Allow));
                security.AddAccessRule(new FileSystemAccessRule(user, FileSystemRights.DeleteSubdirectoriesAndFiles, InheritanceFlags.None, PropagationFlags.None, AccessControlType.Allow));
                security.AddAccessRule(new FileSystemAccessRule(user, FileSystemRights.Delete, InheritanceFlags.None, PropagationFlags.None, AccessControlType.Allow));
                try { security.SetOwner(admin); }
                catch (Exception ex)
                {
                    error = "无法设置结果目录所有者：" + ex.Message;
                    return false;
                }
                Directory.CreateDirectory(path, security);
                if (!IsReportDirectoryProtected(path))
                {
                    error = "结果目录 ACL 校验失败。";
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
        private const int TaskConsistencyCacheMilliseconds = 5000;
        private readonly object taskConsistencyCacheLock = new object();
        private string taskConsistencyCacheKey;
        private bool taskConsistencyCacheHasValue;
        private bool taskConsistencyCacheConsistent = true;
        private long taskConsistencyCacheStamp;
        private int taskConsistencyRefreshInProgress;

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

        internal static bool IsExpectedAdminRuntimeRoot(string root)
        {
            try
            {
                if (string.IsNullOrEmpty(root)) return false;
                string expected = Path.GetFullPath(Path.Combine(AppEnvironment.ProgramDataRoot, "SilentUpdate")).TrimEnd('\\');
                string actual = Path.GetFullPath(root).TrimEnd('\\');
                return string.Equals(actual, expected, StringComparison.OrdinalIgnoreCase);
            }
            catch { return false; }
        }

        internal static bool VerifyRuntimeTaskConsistency(RuntimeInfo info, bool adminMode, out string error)
        {
            error = null;
            if (info == null) { error = "后台运行时信息不可用。"; return false; }
            string taskName = string.IsNullOrEmpty(info.TaskName) ? AppEnvironment.TaskName : info.TaskName;
            MonitorTaskSnapshot snapshot;
            string snapshotError;
            if (!TryCaptureMonitorTaskSnapshot(taskName, info.RootPath, out snapshot, out snapshotError))
            {
                error = "无法读取计划任务状态：" + FirstNonEmpty(snapshotError, "状态查询失败");
                return false;
            }
            if (snapshot == null || !snapshot.Exists)
            {
                if (adminMode && !AppEnvironment.TestMode)
                {
                    error = "管理员模式计划任务不存在：" + taskName;
                    return false;
                }
                return true;
            }
            if (!snapshot.Owned)
            {
                error = "计划任务动作指向本程序后台目录之外：" + taskName;
                return false;
            }
            string expectedRunLevel = adminMode ? "Highest" : "Limited";
            if (!string.Equals(snapshot.RunLevel, expectedRunLevel, StringComparison.OrdinalIgnoreCase))
            {
                error = "计划任务运行级别与配置不一致（任务=" + snapshot.RunLevel + "，期望=" + expectedRunLevel + "）：" + taskName;
                return false;
            }
            if (adminMode && !AppEnvironment.TestMode)
            {
                if (!IsExpectedAdminRuntimeRoot(info.RootPath))
                {
                    error = "管理员模式后台目录不在受保护位置：" + info.RootPath;
                    return false;
                }
                if (!PathAclGuard.IsRuntimeAdminProtected(info.RootPath))
                {
                    error = "管理员模式后台目录 ACL 未受保护：" + info.RootPath;
                    return false;
                }
            }
            return true;
        }

        internal bool NeedsAdminRepair
        {
            get { return EvaluateNeedsAdminRepair(false); }
        }

        // UI-thread safe read: never waits for the scheduled-task query. It returns the
        // last cached answer (or the existing flag as fallback) and refreshes on a worker thread.
        internal bool NeedsAdminRepairNonBlocking
        {
            get { return EvaluateNeedsAdminRepair(true); }
        }

        private bool EvaluateNeedsAdminRepair(bool nonBlocking)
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
            bool taskConsistent = true;
            if (!adminEnabled)
            {
                taskConsistent = ResolveTaskConsistency(info, false, nonBlocking);
            }
            else if (!ElevationHelper.IsProcessElevated())
            {
                taskConsistent = ResolveTaskConsistency(info, true, nonBlocking);
            }
            if (!taskConsistent) return true;
            return needsAdminRepair;
        }

        private bool ResolveTaskConsistency(RuntimeInfo info, bool adminEnabled, bool nonBlocking)
        {
            string key = BuildTaskConsistencyCacheKey(info, adminEnabled);
            bool hasCached = false;
            bool cached = true;
            bool startRefresh = false;
            lock (taskConsistencyCacheLock)
            {
                bool keyMatches = taskConsistencyCacheHasValue &&
                    string.Equals(taskConsistencyCacheKey, key, StringComparison.Ordinal);
                if (keyMatches && ElapsedMilliseconds(taskConsistencyCacheStamp) < TaskConsistencyCacheMilliseconds)
                {
                    return taskConsistencyCacheConsistent;
                }
                if (keyMatches)
                {
                    hasCached = true;
                    cached = taskConsistencyCacheConsistent;
                }
                if (nonBlocking)
                {
                    startRefresh = Interlocked.CompareExchange(ref taskConsistencyRefreshInProgress, 1, 0) == 0;
                }
            }
            if (!nonBlocking)
            {
                string error;
                bool fresh = VerifyRuntimeTaskConsistency(info, adminEnabled, out error);
                StoreTaskConsistency(key, fresh);
                return fresh;
            }
            if (startRefresh)
            {
                ThreadPool.QueueUserWorkItem(delegate
                {
                    try
                    {
                        string error;
                        bool fresh = VerifyRuntimeTaskConsistency(info, adminEnabled, out error);
                        StoreTaskConsistency(key, fresh);
                    }
                    catch { }
                    finally
                    {
                        Interlocked.Exchange(ref taskConsistencyRefreshInProgress, 0);
                    }
                });
            }
            // Before the first background query completes, treat the task as consistent
            // so existing repair markers/needsAdminRepair flag semantics stay in control.
            return hasCached ? cached : true;
        }

        private void StoreTaskConsistency(string key, bool consistent)
        {
            lock (taskConsistencyCacheLock)
            {
                taskConsistencyCacheKey = key;
                taskConsistencyCacheConsistent = consistent;
                taskConsistencyCacheHasValue = true;
                taskConsistencyCacheStamp = Stopwatch.GetTimestamp();
            }
        }

        private static string BuildTaskConsistencyCacheKey(RuntimeInfo info, bool adminEnabled)
        {
            string installStamp = "";
            try
            {
                if (info != null && !string.IsNullOrEmpty(info.InstallJsonPath) && File.Exists(info.InstallJsonPath))
                    installStamp = File.GetLastWriteTimeUtc(info.InstallJsonPath).Ticks.ToString(CultureInfo.InvariantCulture);
            }
            catch { }
            string configStamp = "";
            try
            {
                if (info != null && !string.IsNullOrEmpty(info.ConfigPath) && File.Exists(info.ConfigPath))
                    configStamp = File.GetLastWriteTimeUtc(info.ConfigPath).Ticks.ToString(CultureInfo.InvariantCulture);
            }
            catch { }
            return (info == null ? "" : (info.RootPath ?? "")) + "|" +
                (info == null ? "" : (info.TaskName ?? "")) + "|" +
                (adminEnabled ? "1" : "0") + "|" +
                (info == null ? "" : (info.Version ?? "")) + "|" +
                installStamp + "|" + configStamp;
        }

        private static long ElapsedMilliseconds(long startTimestamp)
        {
            long elapsed = Stopwatch.GetTimestamp() - startTimestamp;
            if (elapsed <= 0) return 0;
            return elapsed * 1000L / Stopwatch.Frequency;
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
            bool adminEnabled = IsElevationEnabledAt(info.ConfigPath);
            string metadataError;
            if (!VerifyInstallMetadata(info, adminEnabled, out metadataError)) return;
            string taskError;
            if (!VerifyRuntimeTaskConsistency(info, adminEnabled, out taskError)) return;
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

        internal static string AdminRepairMarkerUserPath()
        {
            try
            {
                return Path.Combine(AppEnvironment.SettingsDirectory, "admin-repair-required.txt");
            }
            catch { return ""; }
        }

        internal static bool HasAdminRepairMarker(string runtimeRoot)
        {
            try
            {
                string path = AdminRepairMarkerPath(runtimeRoot);
                if (path.Length > 0 && File.Exists(path)) return true;
                string userPath = AdminRepairMarkerUserPath();
                if (userPath.Length > 0 && File.Exists(userPath)) return true;
                return false;
            }
            catch { return false; }
        }

        internal static void WriteAdminRepairMarker(string runtimeRoot, string reason)
        {
            try
            {
                string path = AdminRepairMarkerPath(runtimeRoot);
                if (path.Length > 0)
                {
                    try
                    {
                        Directory.CreateDirectory(runtimeRoot);
                        File.WriteAllText(path, reason ?? "", new UTF8Encoding(false));
                    }
                    catch { }
                }
                string userPath = AdminRepairMarkerUserPath();
                if (userPath.Length > 0)
                {
                    try
                    {
                        Directory.CreateDirectory(Path.GetDirectoryName(userPath));
                        File.WriteAllText(userPath, reason ?? "", new UTF8Encoding(false));
                    }
                    catch { }
                }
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
            try
            {
                string userPath = AdminRepairMarkerUserPath();
                if (userPath.Length > 0 && File.Exists(userPath)) File.Delete(userPath);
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

        internal static bool RestoreMonitorTaskSnapshot(string taskName, string runtimeRoot, MonitorTaskSnapshot original, string installedRuntimeRoot, out string error)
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
                string installedArguments = "";
                if (!string.IsNullOrEmpty(installedRuntimeRoot) &&
                    !string.Equals(Path.GetFullPath(installedRuntimeRoot), Path.GetFullPath(runtimeRoot), StringComparison.OrdinalIgnoreCase))
                {
                    installedArguments = "//B //Nologo \"" + Path.GetFullPath(Path.Combine(installedRuntimeRoot, "scripts", "start-hidden.vbs")) + "\"";
                }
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
                    + "$currentArgs = if ($actions.Count -eq 1) { ([string]$actions[0].Arguments).Trim() } else { '' }; "
                    + "$currentExecute = if ($actions.Count -eq 1) { [string]$actions[0].Execute } else { '' }; "
                    + "$origArgs = " + PsSingleQuote(expectedArguments) + "; "
                    + "$installedArgs = " + PsSingleQuote(installedArguments) + "; "
                    + "$matchesOrig = ($currentExecute.Equals(" + PsSingleQuote(wscript) + ", [StringComparison]::OrdinalIgnoreCase) -and $currentArgs.Equals($origArgs, [StringComparison]::OrdinalIgnoreCase)); "
                    + "$matchesInstalled = ($installedArgs.Length -gt 0 -and $currentExecute.Equals(" + PsSingleQuote(wscript) + ", [StringComparison]::OrdinalIgnoreCase) -and $currentArgs.Equals($installedArgs, [StringComparison]::OrdinalIgnoreCase)); "
                    + "if (-not $matchesOrig -and -not $matchesInstalled) { throw 'Monitor task ownership check failed; refusing to rollback.' }; "
                    + "$needAction = -not $matchesOrig; "
                    + "$needPrincipal = -not ([string]$t.Principal.RunLevel).Equals(" + PsSingleQuote(runLevel) + ", [StringComparison]::OrdinalIgnoreCase); "
                    + "if ($needAction -or $needPrincipal) { "
                    + "$setParams = @{ TaskName = $name; TaskPath = '\\' }; "
                    + "if ($needAction) { $setParams.Action = New-ScheduledTaskAction -Execute " + PsSingleQuote(wscript) + " -Argument $origArgs }; "
                    + "if ($needPrincipal) { $setParams.Principal = New-ScheduledTaskPrincipal -UserId " + PsSingleQuote(userId) + " -LogonType " + PsSingleQuote(logonType) + " -RunLevel " + PsSingleQuote(runLevel) + " }; "
                    + "Set-ScheduledTask @setParams -ErrorAction Stop | Out-Null; "
                    + "$t = Get-ScheduledTask -TaskName $name -TaskPath '\\' -ErrorAction Stop | Select-Object -First 1 }; "
                    + "if (" + wantEnabled + " -and -not [bool]$t.Settings.Enabled) { Enable-ScheduledTask -TaskName $name -TaskPath '\\' -ErrorAction Stop | Out-Null }; "
                    + "if (-not " + wantEnabled + " -and [bool]$t.Settings.Enabled) { Disable-ScheduledTask -TaskName $name -TaskPath '\\' -ErrorAction Stop | Out-Null }; "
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

        internal static bool TryRemoveOwnedMonitorTask(string taskName, string runtimeRoot, string installedRuntimeRoot, out string error)
        {
            error = null;
            if (!IsExactMonitorTaskName(taskName))
            {
                error = "计划任务名称无效或包含通配符，拒绝清理：" + taskName;
                return false;
            }
            try
            {
                string expected = string.IsNullOrEmpty(runtimeRoot) ? "" : Path.GetFullPath(Path.Combine(runtimeRoot, "scripts", "start-hidden.vbs"));
                string expectedArguments = expected.Length > 0 ? "//B //Nologo \"" + expected + "\"" : "";
                string installedArguments = "";
                if (!string.IsNullOrEmpty(installedRuntimeRoot))
                {
                    string installed = Path.GetFullPath(Path.Combine(installedRuntimeRoot, "scripts", "start-hidden.vbs"));
                    if (!string.Equals(installed, expected, StringComparison.OrdinalIgnoreCase))
                    {
                        installedArguments = "//B //Nologo \"" + installed + "\"";
                    }
                }
                string wscript = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\wscript.exe");
                string script = "$ErrorActionPreference = 'Stop'; "
                    + "$name = " + PsSingleQuote(taskName) + "; "
                    + "if ([string]::IsNullOrWhiteSpace($name) -or $name.IndexOfAny([char[]]@('*','?','[',']')) -ge 0) { throw 'Invalid monitor task name.' }; "
                    + "$tasks = @(Get-ScheduledTask -TaskName $name -TaskPath '\\' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -eq $name -and $_.TaskPath -eq '\\' }); "
                    + "if ($tasks.Count -gt 1) { throw 'Ambiguous monitor task name.' }; "
                    + "if ($tasks.Count -eq 0) { Write-Output 'absent'; exit 0 }; "
                    + "$t = $tasks[0]; "
                    + "$actions = @($t.Actions); "
                    + "$currentArgs = if ($actions.Count -eq 1) { ([string]$actions[0].Arguments).Trim() } else { '' }; "
                    + "$currentExecute = if ($actions.Count -eq 1) { [string]$actions[0].Execute } else { '' }; "
                    + "$origArgs = " + PsSingleQuote(expectedArguments) + "; "
                    + "$installedArgs = " + PsSingleQuote(installedArguments) + "; "
                    + "$owned = ($currentExecute.Equals(" + PsSingleQuote(wscript) + ", [StringComparison]::OrdinalIgnoreCase) -and (($origArgs.Length -gt 0 -and $currentArgs.Equals($origArgs, [StringComparison]::OrdinalIgnoreCase)) -or ($installedArgs.Length -gt 0 -and $currentArgs.Equals($installedArgs, [StringComparison]::OrdinalIgnoreCase)))); "
                    + "if (-not $owned) { throw 'Monitor task ownership check failed.' }; "
                    + "Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop; "
                    + "Write-Output 'removed'";
                string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
                string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
                CliResult result = ProcessRunner.Run(powershell,
                    "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded, 30000);
                if (!result.Success)
                {
                    error = FirstNonEmpty(result.Combined, "退出码 " + result.ExitCode);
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
            string installedRuntimeRoot,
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
                string removeError;
                if (!TryRemoveOwnedMonitorTask(taskName, info == null ? null : info.RootPath, installedRuntimeRoot, out removeError))
                {
                    problems.Add("清理新建计划任务失败：" + FirstNonEmpty(removeError, "未知错误"));
                }
                else
                {
                    taskAndMetadataRestored = true;
                    bool hasOriginalMetadataFile = info != null && !string.IsNullOrEmpty(info.InstallJsonPath) && File.Exists(info.InstallJsonPath);
                    if (hasOriginalMetadataFile || !string.IsNullOrEmpty(originalMetadataRunLevel))
                    {
                        string runLevel = string.IsNullOrEmpty(originalMetadataRunLevel) ? "Limited" : originalMetadataRunLevel;
                        bool elevated = originalMetadataElevated.HasValue ? originalMetadataElevated.Value : IsHighestRunLevel(runLevel);
                        string metadataError;
                        RestoreOriginalAdminMetadata(info, runLevel, elevated, out metadataError);
                        if (!string.IsNullOrEmpty(metadataError))
                        {
                            taskAndMetadataRestored = false;
                            problems.Add("恢复后台权限元数据失败：" + metadataError);
                        }
                    }
                }
            }
            else if (!originalTask.Owned)
            {
                problems.Add("原计划任务不属于本程序，拒绝恢复其启用状态和运行级别");
            }
            else
            {
                string restoreError;
                if (!RestoreMonitorTaskSnapshot(taskName, info == null ? null : info.RootPath, originalTask, installedRuntimeRoot, out restoreError))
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
            if (HasAdminRepairMarker(info.RootPath))
            {
                needsAdminRepair = true;
                log("检测到上次管理员修复尚未完成，后台任务或权限可能仍不一致；请点击界面上的修复按钮以请求 Windows 授权。");
                if (!AppEnvironment.TestMode) return false;
            }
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
                WriteAdminRepairMarker(info.RootPath, "管理员模式后台组件需要管理员授权修复。");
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
            adminModeEnabled = IsElevationEnabledAt(info.ConfigPath);

            bool requiresProtectedRuntime = !processElevated && !AppEnvironment.TestMode &&
                (adminModeEnabled || IsExpectedAdminRuntimeRoot(info.RootPath));
            if (requiresProtectedRuntime)
            {
                string protectionError = null;
                if (adminModeEnabled && !IsExpectedAdminRuntimeRoot(info.RootPath))
                {
                    protectionError = "管理员模式后台目录必须位于受保护的系统目录：" + info.RootPath;
                }
                else if (!PathAclGuard.IsRuntimeAdminProtected(info.RootPath))
                {
                    protectionError = (adminModeEnabled ? "管理员模式后台目录权限未受保护，需要管理员授权修复：" : "后台目录权限未受保护，需要管理员授权修复：") + info.RootPath;
                }
                if (protectionError != null)
                {
                    needsAdminRepair = true;
                    WriteAdminRepairMarker(info.RootPath, protectionError);
                    log(protectionError + " 请点击界面上的修复按钮以请求 Windows 授权。");
                    return false;
                }
            }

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
                string autoDetail = FirstNonEmpty(auto.Combined, "退出码 " + auto.ExitCode);
                log("应用开机自启设置时出现警告：" + autoDetail);
                needsAdminRepair = true;
                WriteAdminRepairMarker(info.RootPath, "应用开机自启设置失败：" + autoDetail);
                if (!AppEnvironment.TestMode)
                {
                    log("后台计划任务或开机自启设置需要管理员授权修复；请点击界面上的修复按钮以请求 Windows 授权。");
                    return false;
                }
            }
            string metadataError;
            string taskStateError;
            if (!VerifyInstallMetadata(info, adminModeEnabled, out metadataError))
            {
                needsAdminRepair = true;
                WriteAdminRepairMarker(info.RootPath, metadataError);
                log("后台运行时元数据状态异常：" + metadataError + " 请点击界面上的修复按钮以请求 Windows 授权。");
                if (!AppEnvironment.TestMode) return false;
            }
            if (!VerifyRuntimeTaskConsistency(info, adminModeEnabled, out taskStateError))
            {
                needsAdminRepair = true;
                WriteAdminRepairMarker(info.RootPath, taskStateError);
                log("后台计划任务状态与当前配置不一致：" + taskStateError + " 请点击界面上的修复按钮以请求 Windows 授权。");
                if (!AppEnvironment.TestMode) return false;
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
            return InstallEmbedded(runtimeRoot, null, null, log, null);
        }

        internal CliResult InstallEmbedded(string runtimeRoot, string seedConfigPath, string seedDataRoot, Action<string> log)
        {
            return InstallEmbedded(runtimeRoot, seedConfigPath, seedDataRoot, log, null);
        }

        private static string Sha256Hex(Stream stream)
        {
            using (SHA256 sha = SHA256.Create())
            {
                byte[] hash = sha.ComputeHash(stream);
                StringBuilder builder = new StringBuilder(hash.Length * 2);
                for (int i = 0; i < hash.Length; i++) builder.Append(hash[i].ToString("x2"));
                return builder.ToString();
            }
        }

        private static bool VerifyExtractedPayload(string zipPath, string payloadDir, out string error)
        {
            error = null;
            try
            {
                string rootFull = Path.GetFullPath(payloadDir).TrimEnd('\\') + "\\";
                HashSet<string> expected = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                using (FileStream file = File.OpenRead(zipPath))
                using (ZipArchive archive = new ZipArchive(file, ZipArchiveMode.Read))
                {
                    foreach (ZipArchiveEntry entry in archive.Entries)
                    {
                        if (entry == null || string.IsNullOrEmpty(entry.Name)) continue;
                        string relative = entry.FullName.Replace('/', '\\').TrimStart('\\');
                        string full = Path.GetFullPath(Path.Combine(payloadDir, relative));
                        if (!full.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase))
                        {
                            error = "压缩包条目路径非法：" + entry.FullName;
                            return false;
                        }
                        if (!File.Exists(full))
                        {
                            error = "缺少解压文件：" + relative;
                            return false;
                        }
                        string expectedHash;
                        using (Stream entryStream = entry.Open()) { expectedHash = Sha256Hex(entryStream); }
                        string actualHash;
                        using (FileStream extracted = File.OpenRead(full)) { actualHash = Sha256Hex(extracted); }
                        if (!string.Equals(expectedHash, actualHash, StringComparison.OrdinalIgnoreCase))
                        {
                            error = "文件校验失败：" + relative;
                            return false;
                        }
                        expected.Add(full);
                    }
                }
                foreach (string diskFile in Directory.GetFiles(payloadDir, "*", SearchOption.AllDirectories))
                {
                    string full = Path.GetFullPath(diskFile);
                    if (!expected.Contains(full))
                    {
                        error = "检测到多余文件：" + full;
                        return false;
                    }
                }
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }

        internal CliResult InstallEmbedded(string runtimeRoot, string seedConfigPath, string seedDataRoot, Action<string> log, string taskNameOverride, string previousRuntimeRoot = null)
        {
            // Elevated installs must never load scripts from a user-writable directory.
            bool elevatedInstall = ElevationHelper.IsProcessElevated() && !AppEnvironment.TestMode;
            string tempRoot;
            string temp;
            if (elevatedInstall)
            {
                tempRoot = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "SilentUpdate-Elevation");
                temp = Path.Combine(tempRoot, ".bootstrap-" + System.Diagnostics.Process.GetCurrentProcess().Id + "-" + Guid.NewGuid().ToString("N"));
            }
            else
            {
                tempRoot = AppEnvironment.TestMode ? AppEnvironment.TestRoot : Path.GetTempPath();
                temp = Path.Combine(tempRoot, ".bootstrap-" + System.Diagnostics.Process.GetCurrentProcess().Id + "-" + Guid.NewGuid().ToString("N"));
            }
            try
            {
                if (elevatedInstall)
                {
                    string dirError;
                    if (!Directory.Exists(tempRoot))
                    {
                        if (!PathAclGuard.TryCreateAdminOnlyDirectory(tempRoot, out dirError))
                        {
                            return Failure("无法创建受保护的后台安装临时目录：" + dirError);
                        }
                    }
                    else if (!PathAclGuard.IsAdminOnlyDirectoryProtected(tempRoot))
                    {
                        return Failure("后台安装临时目录权限异常，已拒绝继续：" + tempRoot);
                    }
                    if (!PathAclGuard.TryCreateAdminOnlyDirectory(temp, out dirError))
                    {
                        return Failure("无法创建受保护的后台安装临时目录：" + dirError);
                    }
                }
                else
                {
                    Directory.CreateDirectory(tempRoot);
                    Directory.CreateDirectory(temp);
                }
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
                if (elevatedInstall && !PathAclGuard.IsAdminOnlyDirectoryProtected(temp))
                {
                    return Failure("后台安装临时目录 ACL 校验失败。");
                }
                string payloadError;
                if (!VerifyExtractedPayload(zipPath, payloadDir, out payloadError))
                {
                    return Failure("后台组件包完整性校验失败：" + payloadError);
                }
                string installer = Path.Combine(payloadDir, "install.ps1");
                if (!File.Exists(installer))
                {
                    return Failure("后台组件包缺少 install.ps1。");
                }

                string user = Environment.UserDomainName + "\\" + Environment.UserName;
                string effectiveTaskName = string.IsNullOrEmpty(taskNameOverride) ? AppEnvironment.TaskName : taskNameOverride;
                string args = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " + Quote(installer)
                    + " -RuntimeRoot " + Quote(runtimeRoot)
                    + " -CommandDirectory " + Quote(AppEnvironment.CommandDirectory)
                    + " -TaskName " + Quote(effectiveTaskName)
                    + " -UserId " + Quote(user) + " -SkipStart";
                if (!string.IsNullOrEmpty(seedConfigPath)) args += " -SeedConfigPath " + Quote(seedConfigPath);
                if (!string.IsNullOrEmpty(seedDataRoot)) args += " -SeedDataRoot " + Quote(seedDataRoot);
                if (!string.IsNullOrEmpty(previousRuntimeRoot)) args += " -PreviousRuntimeRoot " + Quote(previousRuntimeRoot);
                if (AppEnvironment.TestMode)
                {
                    // Scheduler integration is tested separately with an isolated task.
                    args += " -NoTask";
                }
                int timeoutMilliseconds = ElevationHelper.GetRemainingMilliseconds(90000);
                if (timeoutMilliseconds <= 0)
                {
                    CliResult timedOut = new CliResult();
                    timedOut.TimedOut = true;
                    timedOut.ExitCode = 124;
                    timedOut.Error = "管理员授权操作已超过允许的执行时间。";
                    return timedOut;
                }
                log("正在注册计划任务和命令入口...");
                return ProcessRunner.Run(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe"), args, timeoutMilliseconds);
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
                if (elevatedInstall)
                {
                    try
                    {
                        if (Directory.Exists(tempRoot) && Directory.GetFileSystemEntries(tempRoot).Length == 0)
                            Directory.Delete(tempRoot, false);
                    }
                    catch { }
                }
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
            if (ElevationHelper.IsDeadlineExceeded()) throw new TimeoutException("管理员授权操作已超时。");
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

        private bool TryGetMonitorTaskState(string taskName, out bool exists, out bool enabled, out string state, out string runLevel, out bool owned, out string error)
        {
            exists = false;
            enabled = false;
            state = "";
            runLevel = "";
            owned = false;
            error = null;
            if (string.IsNullOrEmpty(taskName)) taskName = AppEnvironment.TaskName;
            if (!IsExactMonitorTaskName(taskName))
            {
                error = "计划任务名称无效或包含通配符，拒绝查询：" + taskName;
                return false;
            }
            string expectedRoot = Runtime == null ? "" : Runtime.RootPath;
            string expectedVbs = string.IsNullOrEmpty(expectedRoot) ? "" : Path.GetFullPath(Path.Combine(expectedRoot, "scripts", "start-hidden.vbs"));
            string expectedArguments = expectedVbs.Length > 0 ? "//B //Nologo \"" + expectedVbs + "\"" : "";
            string wscript = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\wscript.exe");
            string script = "$ErrorActionPreference = 'Stop'; "
                + "$name = " + PsSingleQuote(taskName) + "; "
                + "if ([string]::IsNullOrWhiteSpace($name) -or $name.IndexOfAny([char[]]@('*','?','[',']')) -ge 0) { throw 'Invalid monitor task name.' }; "
                + "$tasks = @(Get-ScheduledTask -TaskName $name -TaskPath '\\' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -eq $name -and $_.TaskPath -eq '\\' }); "
                + "if ($tasks.Count -gt 1) { throw 'Ambiguous monitor task name.' }; "
                + "$t = if ($tasks.Count -eq 1) { $tasks[0] } else { $null }; "
                + "if ($null -eq $t) { Write-Output 'absent' } else { "
                + "$actions = @($t.Actions); "
                + "$owned = ($actions.Count -eq 1 -and ([string]$actions[0].Execute).Equals(" + PsSingleQuote(wscript) + ", [StringComparison]::OrdinalIgnoreCase) -and ([string]$actions[0].Arguments).Trim().Equals(" + PsSingleQuote(expectedArguments) + ", [StringComparison]::OrdinalIgnoreCase)); "
                + "Write-Output ('enabled=' + [bool]$t.Settings.Enabled + ';state=' + [string]$t.State + ';runLevel=' + [string]$t.Principal.RunLevel + ';owned=' + [bool]$owned) }";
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
                    else if (parts[i].StartsWith("owned=", StringComparison.OrdinalIgnoreCase))
                        owned = string.Equals(parts[i].Substring("owned=".Length), "True", StringComparison.OrdinalIgnoreCase);
                }
                exists = true;
                return true;
            }
            error = "无法识别计划任务状态：" + output;
            return false;
        }

        private bool VerifyMonitorTaskState(bool enabled, out string error)
        {
            RuntimeInfo info = Runtime;
            bool exists;
            bool taskEnabled;
            string state;
            string runLevel;
            bool owned;
            string taskName = info == null ? AppEnvironment.TaskName : info.TaskName;
            if (string.IsNullOrEmpty(taskName)) taskName = AppEnvironment.TaskName;
            if (!TryGetMonitorTaskState(taskName, out exists, out taskEnabled, out state, out runLevel, out owned, out error)) return false;
            if (!exists)
            {
                if (enabled)
                {
                    error = "启用开机自启后未找到计划任务：" + taskName;
                    return false;
                }
                return true;
            }
            if (!owned)
            {
                error = "计划任务动作未指向当前后台目录：" + taskName;
                return false;
            }
            bool adminMode = IsElevationEnabledAt(info == null ? null : info.ConfigPath);
            string expectedRunLevel = adminMode ? "Highest" : "Limited";
            if (!string.Equals(runLevel, expectedRunLevel, StringComparison.OrdinalIgnoreCase))
            {
                error = "计划任务运行级别与配置不一致（任务=" + runLevel + "，期望=" + expectedRunLevel + "）：" + taskName;
                return false;
            }
            if (adminMode && !AppEnvironment.TestMode)
            {
                string root = info == null ? "" : info.RootPath;
                if (!IsExpectedAdminRuntimeRoot(root))
                {
                    error = "管理员模式后台目录不在受保护位置：" + root;
                    return false;
                }
                if (!PathAclGuard.IsRuntimeAdminProtected(root))
                {
                    error = "管理员模式后台目录 ACL 未受保护：" + root;
                    return false;
                }
            }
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
            bool owned;
            if (!TryGetMonitorTaskState(taskName, out exists, out taskEnabled, out state, out runLevel, out owned, out error))
            {
                error = "无法读取管理员模式计划任务状态：" + error;
                return false;
            }
            if (!exists || !taskEnabled)
            {
                error = "管理员模式计划任务不存在或未启用：" + taskName;
                return false;
            }
            if (!owned)
            {
                error = "管理员模式计划任务动作未指向当前后台目录：" + taskName;
                return false;
            }
            if (!IsHighestRunLevel(runLevel))
            {
                error = "管理员模式计划任务未以最高权限运行：" + taskName;
                return false;
            }
            if (!AppEnvironment.TestMode)
            {
                string root = Runtime == null ? "" : Runtime.RootPath;
                if (!IsExpectedAdminRuntimeRoot(root) || !PathAclGuard.IsRuntimeAdminProtected(root))
                {
                    error = "管理员模式后台目录未处于受保护位置或 ACL 未受保护：" + root;
                    return false;
                }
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

        private static string BuildElevatedBootstrapScript(string sourceExe, string expectedHash, string token, long deadlineTicks, string resultPath)
        {
            string qSource = PsSingleQuote(Path.GetFullPath(sourceExe));
            string qHash = PsSingleQuote(expectedHash ?? "");
            string qToken = PsSingleQuote(token ?? "");
            string qResult = PsSingleQuote(Path.GetFullPath(resultPath));
            string childArgs = "--elevated-apply --elevation-token " + token + " --elevation-deadline " + deadlineTicks.ToString() + " --elevation-result \"" + Path.GetFullPath(resultPath).Replace("\"", "\\\"") + "\"";
            string qChildArgs = PsSingleQuote(childArgs);
            StringBuilder builder = new StringBuilder();
            builder.AppendLine("$ErrorActionPreference = 'Stop'");
            builder.AppendLine("$stage = $null");
            builder.AppendLine("$base = $null");
            builder.AppendLine("try {");
            builder.AppendLine("    if ([DateTime]::UtcNow.Ticks -gt [long]" + deadlineTicks.ToString() + ") { exit 1 }");
            builder.AppendLine("    $source = " + qSource);
            builder.AppendLine("    $expected = " + qHash);
            builder.AppendLine("    $sha = [Security.Cryptography.SHA256]::Create()");
            builder.AppendLine("    $stream = [IO.File]::Open($source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)");
            builder.AppendLine("    try {");
            builder.AppendLine("        $ms = New-Object IO.MemoryStream");
            builder.AppendLine("        $stream.CopyTo($ms)");
            builder.AppendLine("        $bytes = $ms.ToArray()");
            builder.AppendLine("    } finally { $stream.Dispose() }");
            builder.AppendLine("    try { $hash = (-join ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') })) } finally { $sha.Dispose() }");
            builder.AppendLine("    if (-not $hash.ToLowerInvariant().Equals($expected.ToLowerInvariant(), [StringComparison]::Ordinal)) { throw 'source executable hash mismatch' }");
            builder.AppendLine("    $adminSid = New-Object Security.Principal.SecurityIdentifier([Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)");
            builder.AppendLine("    $systemSid = New-Object Security.Principal.SecurityIdentifier([Security.Principal.WellKnownSidType]::LocalSystemSid, $null)");
            builder.AppendLine("    function New-StageDirectory([string]$target) {");
            builder.AppendLine("        $sec = New-Object Security.AccessControl.DirectorySecurity");
            builder.AppendLine("        $sec.SetAccessRuleProtection($true, $false)");
            builder.AppendLine("        $inherit = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit");
            builder.AppendLine("        $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($adminSid, [Security.AccessControl.FileSystemRights]::FullControl, $inherit, [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow)))");
            builder.AppendLine("        $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, [Security.AccessControl.FileSystemRights]::FullControl, $inherit, [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow)))");
            builder.AppendLine("        try { $sec.SetOwner($adminSid) } catch { }");
            builder.AppendLine("        [void][IO.Directory]::CreateDirectory($target, $sec)");
            builder.AppendLine("    }");
            builder.AppendLine("    $base = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'SilentUpdate-Elevation'");
            builder.AppendLine("    if ([IO.File]::Exists($base)) { throw 'elevation staging base is not a directory' }");
            builder.AppendLine("    if (-not [IO.Directory]::Exists($base)) { New-StageDirectory $base }");
            builder.AppendLine("    else {");
            builder.AppendLine("        $baseInfo = New-Object IO.DirectoryInfo($base)");
            builder.AppendLine("        $baseAcl = $baseInfo.GetAccessControl(([Security.AccessControl.AccessControlSections]::Access -bor [Security.AccessControl.AccessControlSections]::Owner))");
            builder.AppendLine("        if (-not $baseAcl.AreAccessRulesProtected) { throw 'elevation staging base ACL is not protected' }");
            builder.AppendLine("        foreach ($rule in $baseAcl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) { $sid = [Security.Principal.SecurityIdentifier]$rule.IdentityReference; if (-not $sid.Equals($adminSid) -and -not $sid.Equals($systemSid)) { throw 'elevation staging base is accessible to untrusted principals' } }");
            builder.AppendLine("    }");
            builder.AppendLine("    $stage = Join-Path $base ('stage-' + [Guid]::NewGuid().ToString('N'))");
            builder.AppendLine("    New-StageDirectory $stage");
            builder.AppendLine("    $copy = Join-Path $stage 'SilentUpdate.exe'");
            builder.AppendLine("    [IO.File]::WriteAllBytes($copy, $bytes)");
            builder.AppendLine("    $sha2 = [Security.Cryptography.SHA256]::Create()");
            builder.AppendLine("    try { $copyHash = (-join ($sha2.ComputeHash([IO.File]::ReadAllBytes($copy)) | ForEach-Object { $_.ToString('x2') })) } finally { $sha2.Dispose() }");
            builder.AppendLine("    if (-not $copyHash.ToLowerInvariant().Equals($expected.ToLowerInvariant(), [StringComparison]::Ordinal)) { throw 'staged executable hash mismatch' }");
            builder.AppendLine("    $psi = New-Object Diagnostics.ProcessStartInfo");
            builder.AppendLine("    $psi.FileName = $copy");
            builder.AppendLine("    $psi.Arguments = " + qChildArgs);
            builder.AppendLine("    $psi.UseShellExecute = $false");
            builder.AppendLine("    $psi.CreateNoWindow = $true");
            builder.AppendLine("    $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden");
            builder.AppendLine("    $p = [Diagnostics.Process]::Start($psi)");
            builder.AppendLine("    if ($null -eq $p) { throw 'unable to start elevation helper' }");
            builder.AppendLine("    $p.WaitForExit()");
            builder.AppendLine("    $code = $p.ExitCode");
            builder.AppendLine("    $p.Dispose()");
            builder.AppendLine("    exit $code");
            builder.AppendLine("} catch { exit 1 } finally {");
            builder.AppendLine("    try { if ($stage -and [IO.Directory]::Exists($stage)) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue } } catch { }");
            builder.AppendLine("    try { if ($base -and [IO.Directory]::Exists($base) -and -not (Get-ChildItem -LiteralPath $base -Force -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $base -Force -ErrorAction SilentlyContinue } } catch { }");
            builder.AppendLine("}");
            return builder.ToString();
        }

        private static Process StartElevatedProcessWithTimeout(ProcessStartInfo start, int timeoutMilliseconds, out bool timedOut, out Exception error)
        {
            Process started = null;
            Exception startError = null;
            bool timedOutLocal = false;
            bool done = false;
            object gate = new object();
            Thread thread = new Thread(delegate()
            {
                Process proc = null;
                try { proc = Process.Start(start); }
                catch (Exception ex) { lock (gate) { startError = ex; } }
                lock (gate)
                {
                    if (proc != null && timedOutLocal) ElevationHelper.KillProcessTree(proc);
                    else started = proc;
                    done = true;
                    Monitor.PulseAll(gate);
                }
            });
            thread.IsBackground = true;
            try { thread.SetApartmentState(ApartmentState.STA); } catch { }
            thread.Start();
            lock (gate)
            {
                if (!done) Monitor.Wait(gate, timeoutMilliseconds);
                if (!done)
                {
                    timedOutLocal = true;
                    timedOut = true;
                    error = null;
                    return null;
                }
                timedOut = false;
                error = startError;
                return started;
            }
        }

        private CliResult ApplyElevationReal(bool enabled, Action<string> log, string token)
        {
            int uacTimeoutSeconds = ElevationHelper.GetConfiguredTimeoutSeconds("SILENTUPDATE_UAC_TIMEOUT_SECONDS", 120);
            int applyTimeoutSeconds = ElevationHelper.GetConfiguredTimeoutSeconds("SILENTUPDATE_ELEVATION_APPLY_TIMEOUT_SECONDS", 120);
            long deadlineTicks = DateTime.UtcNow.AddSeconds(applyTimeoutSeconds).Ticks;
            string resultDir = Path.Combine(Path.GetTempPath(), "SilentUpdate-elev-" + Guid.NewGuid().ToString("N"));
            string resultPath = Path.Combine(resultDir, "result.json");
            try { if (Directory.Exists(resultDir)) Directory.Delete(resultDir, true); } catch { }
            string startupHash = ElevationHelper.GetStartupExeHash();
            if (string.IsNullOrEmpty(startupHash))
            {
                return Failure("无法校验当前程序文件，已拒绝管理员授权请求。");
            }
            string currentHash;
            try { currentHash = ElevationHelper.ComputeFileSha256(AppEnvironment.CurrentExePath); }
            catch (Exception ex) { return Failure("无法校验当前程序文件：" + ex.Message); }
            if (!string.Equals(startupHash, currentHash, StringComparison.OrdinalIgnoreCase))
            {
                AppEnvironment.WriteTrayLog("elevation blocked: executable changed on disk since startup.");
                return Failure("程序文件在运行期间被修改，已拒绝管理员授权请求。请重新启动 SilentUpdate。");
            }

            RuntimeInfo preInfo = LocateRuntime();
            string preTaskName = preInfo != null && !string.IsNullOrEmpty(preInfo.TaskName) ? preInfo.TaskName : AppEnvironment.TaskName;
            MonitorTaskSnapshot preTask = null;
            bool preSnapshotOk = false;
            string preSnapshotError = null;
            if (preInfo != null)
            {
                preSnapshotOk = TryCaptureMonitorTaskSnapshot(preTaskName, preInfo.RootPath, out preTask, out preSnapshotError);
            }
            string preRunValue = AppEnvironment.GetRunValue();
            string preMetadataRunLevel;
            bool preMetadataElevated;
            bool preHasMetadata = TryReadOriginalAdminMetadata(preInfo, out preMetadataRunLevel, out preMetadataElevated);
            string installedRuntimeRoot = preInfo == null ? null : preInfo.RootPath;
            if (enabled)
            {
                string adminRoot = Path.Combine(AppEnvironment.ProgramDataRoot, "SilentUpdate");
                if (preInfo == null || !IsExpectedAdminRuntimeRoot(preInfo.RootPath)) installedRuntimeRoot = adminRoot;
            }

            if (log != null) log("正在请求 Windows 管理员授权...");
            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
            string bootstrapScript = BuildElevatedBootstrapScript(AppEnvironment.CurrentExePath, startupHash, token, deadlineTicks, resultPath);
            string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(bootstrapScript));
            ProcessStartInfo start = new ProcessStartInfo();
            start.FileName = powershell;
            start.Arguments = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand " + encoded;
            start.UseShellExecute = true;
            start.Verb = "runas";
            start.WindowStyle = ProcessWindowStyle.Hidden;
            bool uacTimedOut = false;
            Exception startError = null;
            Process process = StartElevatedProcessWithTimeout(start, uacTimeoutSeconds * 1000, out uacTimedOut, out startError);
            if (uacTimedOut)
            {
                DeleteDirectoryQuiet(resultDir);
                return Failure("等待管理员授权超时（" + uacTimeoutSeconds + " 秒），设置未更改。");
            }
            if (startError != null)
            {
                if (IsUacCancelled(startError)) return Failure(ElevationHelper.CancelledMessage);
                return Failure("无法请求管理员授权：" + startError.Message);
            }
            if (process == null) return Failure("无法启动管理员授权进程。");
            int processExit;
            bool timedOut = false;
            using (process)
            {
                long graceTicks = 20000L * TimeSpan.TicksPerMillisecond;
                DateTime hardDeadline = new DateTime(Math.Max(deadlineTicks, DateTime.UtcNow.Ticks) + graceTicks);
                int waitMilliseconds = (int)Math.Max(1000, (hardDeadline - DateTime.UtcNow).TotalMilliseconds);
                if (!process.WaitForExit(waitMilliseconds))
                {
                    timedOut = true;
                    ElevationHelper.KillProcessTree(process);
                    try { process.WaitForExit(5000); } catch { }
                    processExit = 124;
                }
                else
                {
                    try { processExit = process.ExitCode; }
                    catch (Exception ex)
                    {
                        try { DeleteDirectoryQuiet(resultDir); } catch { }
                        return Failure("无法读取管理员授权进程结果：" + ex.Message);
                    }
                }
            }
            try
            {
                if (timedOut)
                {
                    string rollbackDetail;
                    bool rolledBack = false;
                    if (preInfo != null)
                    {
                        rolledBack = RollbackElevationHelperFailure(
                            preInfo, preTaskName, preTask, preSnapshotOk, preSnapshotError, preRunValue,
                            preMetadataRunLevel, preHasMetadata ? (bool?)preMetadataElevated : null,
                            true, installedRuntimeRoot, out rollbackDetail);
                    }
                    else
                    {
                        rollbackDetail = "后台运行时信息不可用";
                    }
                    if (rolledBack)
                    {
                        return Failure("等待管理员授权操作超时，已终止授权进程并恢复原有设置。");
                    }
                    needsAdminRepair = true;
                    if (preInfo != null) WriteAdminRepairMarker(preInfo.RootPath, "授权操作超时且未能完整回滚：" + rollbackDetail);
                    return Failure("等待管理员授权操作超时，已终止授权进程，但可能已部分更改后台状态：" + rollbackDetail + "。请点击界面上的修复按钮重试。");
                }
                CliResult verified = ValidateElevationReport(resultPath, enabled, token, processExit, true);
                if (!verified.Success) return verified;
                RuntimeInfo refreshed = RefreshRuntime();
                string metadataError;
                if (!VerifyInstallMetadata(refreshed, enabled, out metadataError))
                {
                    needsAdminRepair = true;
                    WriteAdminRepairMarker(refreshed.RootPath, metadataError);
                    return Failure(metadataError + " 请点击界面上的修复按钮重试。");
                }
                string taskError;
                if (!VerifyRuntimeTaskConsistency(refreshed, enabled, out taskError) && !AppEnvironment.TestMode)
                {
                    needsAdminRepair = true;
                    WriteAdminRepairMarker(refreshed.RootPath, taskError);
                    return Failure(taskError + " 请点击界面上的修复按钮重试。");
                }
                return verified;
            }
            finally
            {
                DeleteDirectoryQuiet(resultDir);
            }
        }

        private static void DeleteDirectoryQuiet(string directory)
        {
            try
            {
                if (!string.IsNullOrEmpty(directory) && Directory.Exists(directory) && (File.GetAttributes(directory) & FileAttributes.ReparsePoint) == 0)
                {
                    Directory.Delete(directory, true);
                }
            }
            catch { }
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
            return ValidateElevationReport(path, enabled, token, processExit, !AppEnvironment.TestMode);
        }

        private static CliResult ValidateElevationReport(string path, bool enabled, string token, int processExit, bool requireProtectedPath)
        {
            if (requireProtectedPath && File.Exists(path))
            {
                string directory = Path.GetDirectoryName(path);
                if (!PathAclGuard.IsReportDirectoryProtected(directory) || !PathAclGuard.IsReportFileProtected(path))
                {
                    return Failure("管理员授权结果文件来源不受保护，已拒绝该结果。");
                }
            }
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
        public const string ElevationDeadlineArgument = "--elevation-deadline";
        public const string ElevationResultArgument = "--elevation-result";
        public const string CancelledMessage = "已取消管理员授权，设置未更改。";
        public const string SuccessMessage = "管理员模式设置已应用。";
        public const string NotElevatedMessage = "未获得管理员权限，无法应用管理员模式设置。";

        private static long deadlineUtcTicks;
        private static int deadlineEnforced;
        private static string startupExeHash = "";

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

        internal static int GetConfiguredTimeoutSeconds(string name, int defaultValue)
        {
            try
            {
                string raw = Environment.GetEnvironmentVariable(name);
                int parsed;
                if (!string.IsNullOrWhiteSpace(raw) && int.TryParse(raw.Trim(), out parsed) && parsed > 0) return parsed;
            }
            catch { }
            return defaultValue;
        }

        internal static string ComputeFileSha256(string path)
        {
            using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
            using (SHA256 sha = SHA256.Create())
            {
                byte[] hash = sha.ComputeHash(stream);
                StringBuilder builder = new StringBuilder(hash.Length * 2);
                for (int i = 0; i < hash.Length; i++) builder.Append(hash[i].ToString("x2"));
                return builder.ToString();
            }
        }

        public static void CaptureStartupExeHash()
        {
            try { startupExeHash = ComputeFileSha256(AppEnvironment.CurrentExePath); }
            catch { startupExeHash = ""; }
        }

        internal static string GetStartupExeHash()
        {
            if (string.IsNullOrEmpty(startupExeHash)) CaptureStartupExeHash();
            return startupExeHash;
        }

        private static void SetDeadline(long ticks)
        {
            Interlocked.Exchange(ref deadlineUtcTicks, ticks);
            Interlocked.Exchange(ref deadlineEnforced, ticks > 0 ? 1 : 0);
        }

        internal static bool HasDeadlineEnforced
        {
            get { return Interlocked.CompareExchange(ref deadlineEnforced, 0, 0) != 0; }
        }

        internal static void DisableDeadlineEnforcement()
        {
            Interlocked.Exchange(ref deadlineEnforced, 0);
        }

        internal static bool IsDeadlineExceeded()
        {
            long deadline = Interlocked.CompareExchange(ref deadlineUtcTicks, 0, 0);
            return deadline > 0 && DateTime.UtcNow.Ticks > deadline;
        }

        internal static int GetRemainingMilliseconds(int capMilliseconds)
        {
            long deadline = Interlocked.CompareExchange(ref deadlineUtcTicks, 0, 0);
            if (deadline <= 0) return capMilliseconds;
            long remaining = (deadline - DateTime.UtcNow.Ticks) / TimeSpan.TicksPerMillisecond;
            if (remaining <= 0) return 0;
            if (remaining > capMilliseconds) return capMilliseconds;
            return (int)remaining;
        }

        internal static void KillProcessTree(Process process)
        {
            if (process == null) return;
            try { if (process.HasExited) return; } catch { }
            try
            {
                string taskkill = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\taskkill.exe");
                ProcessStartInfo kill = new ProcessStartInfo(taskkill, "/PID " + process.Id + " /T /F");
                kill.UseShellExecute = false;
                kill.CreateNoWindow = true;
                kill.WindowStyle = ProcessWindowStyle.Hidden;
                using (Process killer = Process.Start(kill))
                {
                    if (killer != null) killer.WaitForExit(5000);
                }
            }
            catch { }
            try { if (!process.HasExited) process.Kill(); } catch { }
        }

        internal static bool HasForbiddenTestSurface(string[] args)
        {
            try
            {
                foreach (System.Collections.DictionaryEntry entry in Environment.GetEnvironmentVariables())
                {
                    string key = Convert.ToString(entry.Key) ?? "";
                    string value = Convert.ToString(entry.Value) ?? "";
                    if (key.StartsWith("SILENTUPDATE_TEST_", StringComparison.OrdinalIgnoreCase) && value.Length > 0)
                    {
                        return true;
                    }
                }
            }
            catch { return true; }
            if (args != null)
            {
                for (int i = 0; i < args.Length; i++)
                {
                    string arg = (args[i] ?? "").Trim().ToLowerInvariant();
                    if (arg == "--test-root" || arg == "--test-task" || arg == "--ui-qa" || arg == "--ui-smoke" ||
                        arg == "--self-test" || arg == "--check-window-paint" || arg.StartsWith("--test-"))
                    {
                        return true;
                    }
                }
            }
            return false;
        }

        private static bool IsValidResultPath(string path)
        {
            try
            {
                if (string.IsNullOrWhiteSpace(path)) return false;
                string full = Path.GetFullPath(path);
                if (!string.Equals(Path.GetFileName(full), "result.json", StringComparison.OrdinalIgnoreCase)) return false;
                string directory = Path.GetDirectoryName(full);
                string parent = Path.GetDirectoryName(directory);
                string tempRoot = Path.GetFullPath(Path.GetTempPath()).TrimEnd('\\');
                if (!string.Equals((parent ?? "").TrimEnd('\\'), tempRoot, StringComparison.OrdinalIgnoreCase)) return false;
                string name = Path.GetFileName(directory) ?? "";
                const string prefix = "SilentUpdate-elev-";
                if (!name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) return false;
                string suffix = name.Substring(prefix.Length);
                if (suffix.Length != 32) return false;
                for (int i = 0; i < suffix.Length; i++)
                {
                    char c = suffix[i];
                    bool hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
                    if (!hex) return false;
                }
                return true;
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

        private static bool IsValidInvocation(string[] args, out string token, out long deadlineTicks, out string resultPath)
        {
            token = "";
            deadlineTicks = 0;
            resultPath = "";
            if (args == null || args.Length < 3) return false;
            if (args[0] != ElevatedApplyArgument) return false;
            for (int i = 1; i < args.Length; i += 2)
            {
                if (i + 1 >= args.Length) return false;
                string key = args[i] ?? "";
                string value = args[i + 1] ?? "";
                if (key == ElevationTokenArgument)
                {
                    if (token.Length > 0 || !IsValidToken(value)) return false;
                    token = value;
                }
                else if (key == ElevationDeadlineArgument)
                {
                    if (deadlineTicks != 0) return false;
                    long parsed;
                    if (!long.TryParse(value, out parsed) || parsed <= 0) return false;
                    deadlineTicks = parsed;
                }
                else if (key == ElevationResultArgument)
                {
                    if (resultPath.Length > 0 || !IsValidResultPath(value)) return false;
                    resultPath = Path.GetFullPath(value);
                }
                else
                {
                    return false;
                }
            }
            return token.Length == 32 && IsValidToken(token);
        }

        public static int Run(string[] args)
        {
            string token;
            long deadlineTicks;
            string explicitResultPath;
            if (!IsValidInvocation(args, out token, out deadlineTicks, out explicitResultPath)) return 1;
            // Never accept test roots, extra paths or environment overrides in the elevated helper.
            if (AppEnvironment.TestMode || HasForbiddenTestSurface(args)) return 1;
            SetDeadline(deadlineTicks);

            bool secureResult = !string.IsNullOrEmpty(explicitResultPath);
            string resultPath = secureResult ? explicitResultPath : AppEnvironment.ElevationResultPath;
            bool elevated = IsProcessElevated();
            if (elevated && deadlineTicks > 0 && DateTime.UtcNow.Ticks > deadlineTicks) return 1;
            if (secureResult)
            {
                string directory = Path.GetDirectoryName(resultPath);
                if (elevated)
                {
                    string dirError;
                    if (!PathAclGuard.TryCreateProtectedDirectory(directory, out dirError)) return 1;
                }
                else
                {
                    try
                    {
                        if (Directory.Exists(directory) || File.Exists(directory)) return 1;
                        Directory.CreateDirectory(directory);
                    }
                    catch { return 1; }
                }
            }
            else
            {
                try { if (File.Exists(resultPath)) File.Delete(resultPath); } catch { }
            }
            if (!elevated)
            {
                BackendService.WriteElevationReport(resultPath, false, NotElevatedMessage, 1, false, false, token, false);
                return 1;
            }
            if (deadlineTicks > 0 && DateTime.UtcNow.Ticks > deadlineTicks)
            {
                BackendService.WriteElevationReport(resultPath, false, "管理员授权操作已超时。", 1, true, false, token, false);
                return 1;
            }

            bool ok = false;
            bool enabled = false;
            string message = SuccessMessage;
            int code = 1;
            RuntimeInfo info = null;
            RuntimeInfo originalInfo = null;
            string installRoot = null;
            bool snapshotAttempted = false;
            bool migratedFresh = false;
            string helperTaskName = null;
            MonitorTaskSnapshot originalTask = null;
            bool snapshotOk = false;
            string snapshotError = null;
            string originalRunValue = null;
            string originalMetadataRunLevel = null;
            bool originalMetadataElevated = false;
            bool hasOriginalMetadata = false;
            bool hadRepairMarker = false;
            try
            {
                BackendService service = new BackendService();
                info = service.LocateRuntime();
                if (info == null || string.IsNullOrEmpty(info.RootPath))
                {
                    throw new InvalidOperationException("无法确定后台组件目录。");
                }
                originalInfo = info;
                enabled = BackendService.IsElevationEnabledAt(info.ConfigPath);
                AppEnvironment.WriteTrayLog("elevation helper started enabled=" + enabled + " root=" + info.RootPath);
                if (IntegrityGuard.IsRestricted())
                {
                    throw new InvalidOperationException(IntegrityGuard.RestrictedMessage);
                }
                installRoot = info.RootPath;
                string seedConfigPath = null;
                string seedDataRoot = null;
                if (enabled && !AppEnvironment.TestMode)
                {
                    string adminRoot = Path.Combine(AppEnvironment.ProgramDataRoot, "SilentUpdate");
                    string currentRoot = Path.GetFullPath(info.RootPath).TrimEnd('\\');
                    string targetRoot = Path.GetFullPath(adminRoot).TrimEnd('\\');
                    if (!string.Equals(currentRoot, targetRoot, StringComparison.OrdinalIgnoreCase))
                    {
                        installRoot = adminRoot;
                        bool targetExisted = File.Exists(Path.Combine(adminRoot, "install.json"));
                        if (!targetExisted)
                        {
                            seedConfigPath = info.ConfigPath;
                            seedDataRoot = info.RootPath;
                            migratedFresh = true;
                        }
                    }
                }
                helperTaskName = string.IsNullOrEmpty(info.TaskName) ? AppEnvironment.TaskName : info.TaskName;
                snapshotAttempted = true;
                snapshotOk = BackendService.TryCaptureMonitorTaskSnapshot(helperTaskName, info.RootPath, out originalTask, out snapshotError);
                originalRunValue = AppEnvironment.GetRunValue();
                hasOriginalMetadata = BackendService.TryReadOriginalAdminMetadata(info, out originalMetadataRunLevel, out originalMetadataElevated);
                hadRepairMarker = BackendService.HasAdminRepairMarker(info.RootPath);
                string previousRuntimeRoot = null;
                if (!string.Equals(installRoot, info.RootPath, StringComparison.OrdinalIgnoreCase)) previousRuntimeRoot = info.RootPath;
                CliResult install = service.InstallEmbedded(installRoot, seedConfigPath, seedDataRoot, delegate(string text)
                {
                    AppEnvironment.WriteTrayLog("elevation helper install: " + text);
                }, helperTaskName, previousRuntimeRoot);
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
                if (!AppEnvironment.TestMode &&
                    (enabled || BackendService.IsExpectedAdminRuntimeRoot(refreshed.RootPath)) &&
                    !PathAclGuard.IsRuntimeAdminProtected(refreshed.RootPath))
                {
                    throw new InvalidOperationException("后台目录权限未受保护：" + refreshed.RootPath);
                }
                string metadataError;
                if (!BackendService.VerifyInstallMetadata(refreshed, enabled, out metadataError))
                {
                    throw new InvalidOperationException(metadataError);
                }
                if (IsDeadlineExceeded()) throw new TimeoutException("管理员授权操作已超时。");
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
                if (IsDeadlineExceeded()) throw new TimeoutException("管理员授权操作已超时。");
                BackendService.ClearAdminRepairMarker(refreshed.RootPath);
                if (originalInfo != null && !string.Equals(originalInfo.RootPath, refreshed.RootPath, StringComparison.OrdinalIgnoreCase))
                {
                    BackendService.ClearAdminRepairMarker(originalInfo.RootPath);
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
                ElevationHelper.DisableDeadlineEnforcement();
                if (snapshotAttempted && info != null)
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
                        installRoot,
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
                if (migratedFresh && !string.IsNullOrEmpty(installRoot) && originalInfo != null &&
                    !string.Equals(installRoot, originalInfo.RootPath, StringComparison.OrdinalIgnoreCase) && Directory.Exists(installRoot))
                {
                    try
                    {
                        if ((File.GetAttributes(installRoot) & FileAttributes.ReparsePoint) == 0)
                        {
                            Directory.Delete(installRoot, true);
                        }
                    }
                    catch { detail += "；新的后台目录未能清理，请管理员检查：" + installRoot; }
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
        private const int KillWaitMilliseconds = 5000;
        private const int ReaderJoinMilliseconds = 5000;
        private static readonly UTF8Encoding StrictUtf8 = new UTF8Encoding(false, true);

        private sealed class CaptureState
        {
            public readonly object OutputGate = new object();
            public readonly object ProgressGate = new object();
            public readonly object CallbackGate = new object();
            public readonly StringBuilder Output = new StringBuilder();
            public readonly StringBuilder Error = new StringBuilder();
            public volatile bool Accepting = true;
            public int ActiveCallbacks = 0;
        }

        private static bool IsPowerShellExecutable(string fileName)
        {
            if (string.IsNullOrEmpty(fileName)) return false;
            try
            {
                string name = Path.GetFileName(fileName) ?? "";
                return name.IndexOf("powershell", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    name.IndexOf("pwsh", StringComparison.OrdinalIgnoreCase) >= 0;
            }
            catch { return false; }
        }

        private static string BuildWindowsPowerShellModulePath()
        {
            List<string> parts = new List<string>();
            try
            {
                string documents = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
                if (!string.IsNullOrEmpty(documents)) parts.Add(Path.Combine(documents, "WindowsPowerShell\\Modules"));
                string programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
                if (!string.IsNullOrEmpty(programFiles)) parts.Add(Path.Combine(programFiles, "WindowsPowerShell\\Modules"));
                string windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
                if (!string.IsNullOrEmpty(windows)) parts.Add(Path.Combine(windows, "system32\\WindowsPowerShell\\v1.0\\Modules"));
            }
            catch { }
            return string.Join(";", parts.ToArray());
        }

        public static CliResult Run(string fileName, string arguments, int timeoutMilliseconds)
        {
            bool powerShell = IsPowerShellExecutable(fileName);
            return RunCore(fileName, arguments, timeoutMilliseconds, powerShell, powerShell, null);
        }

        public static CliResult RunUtf8(string fileName, string arguments, int timeoutMilliseconds)
        {
            return RunCore(fileName, arguments, timeoutMilliseconds, true, true, null);
        }

        public static CliResult RunUtf8(string fileName, string arguments, int timeoutMilliseconds, Action<CliProgress> progress)
        {
            return RunCore(fileName, arguments, timeoutMilliseconds, true, true, progress);
        }

        private static void HandleCapturedLine(string line, bool isError, CaptureState state,
            CliResult result, Action<CliProgress> progress)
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
                        lock (state.ProgressGate)
                        {
                            if (state.Accepting) result.Progress.Add(parsed);
                            else continue;
                        }
                        if (progress != null)
                        {
                            bool invoke = false;
                            lock (state.CallbackGate)
                            {
                                if (state.Accepting)
                                {
                                    state.ActiveCallbacks++;
                                    invoke = true;
                                }
                            }
                            if (invoke)
                            {
                                try { progress(parsed); }
                                catch { }
                                finally
                                {
                                    lock (state.CallbackGate)
                                    {
                                        state.ActiveCallbacks--;
                                        if (state.ActiveCallbacks == 0) Monitor.PulseAll(state.CallbackGate);
                                    }
                                }
                            }
                        }
                    }
                    continue;
                }
                if (parts.Length > 1 && part.Length == 0) continue;
                lock (state.OutputGate)
                {
                    if (!state.Accepting) return;
                    if (isError) state.Error.AppendLine(part);
                    else state.Output.AppendLine(part);
                }
            }
        }

        private static string DecodeCapturedLine(byte[] bytes, int offset, int count, bool preferUtf8, bool hasUtf8Bom)
        {
            if (count <= 0) return "";
            string text;
            if (hasUtf8Bom || preferUtf8)
            {
                try
                {
                    text = StrictUtf8.GetString(bytes, offset, count);
                    if (text.Length > 0 && text[0] == '\uFEFF') text = text.Substring(1);
                    return text;
                }
                catch (DecoderFallbackException) { }
            }
            return Encoding.Default.GetString(bytes, offset, count);
        }

        private static void ReadCapturedStream(Stream stream, bool isError, bool preferUtf8,
            CaptureState state, CliResult result, Action<CliProgress> progress)
        {
            byte[] buffer = new byte[4096];
            MemoryStream line = new MemoryStream();
            bool firstLine = true;
            bool skipLf = false;
            try
            {
                while (true)
                {
                    int read = stream.Read(buffer, 0, buffer.Length);
                    if (read <= 0) break;
                    for (int i = 0; i < read; i++)
                    {
                        byte b = buffer[i];
                        if (b == 13)
                        {
                            EmitCapturedLine(line, isError, preferUtf8, ref firstLine, state, result, progress);
                            skipLf = true;
                        }
                        else if (b == 10)
                        {
                            if (skipLf) { skipLf = false; continue; }
                            EmitCapturedLine(line, isError, preferUtf8, ref firstLine, state, result, progress);
                        }
                        else
                        {
                            skipLf = false;
                            line.WriteByte(b);
                        }
                    }
                }
                if (line.Length > 0) EmitCapturedLine(line, isError, preferUtf8, ref firstLine, state, result, progress);
            }
            catch (IOException) { }
            catch (ObjectDisposedException) { }
            catch (Exception) { }
        }

        private static void EmitCapturedLine(MemoryStream line, bool isError, bool preferUtf8, ref bool firstLine,
            CaptureState state, CliResult result, Action<CliProgress> progress)
        {
            byte[] bytes = line.ToArray();
            line.SetLength(0);
            int offset = 0;
            bool hasBom = false;
            if (firstLine)
            {
                firstLine = false;
                if (bytes.Length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF)
                {
                    offset = 3;
                    hasBom = true;
                }
            }
            string text = DecodeCapturedLine(bytes, offset, bytes.Length - offset, preferUtf8, hasBom);
            HandleCapturedLine(text, isError, state, result, progress);
        }

        private static Thread StartStreamReader(Stream stream, bool isError, bool preferUtf8,
            CaptureState state, CliResult result, Action<CliProgress> progress)
        {
            Thread thread = new Thread(delegate()
            {
                ReadCapturedStream(stream, isError, preferUtf8, state, result, progress);
            });
            thread.IsBackground = true;
            thread.Start();
            return thread;
        }

        private static void TerminateProcessTree(Process process)
        {
            if (process == null) return;
            int pid;
            try
            {
                if (process.HasExited) return;
                pid = process.Id;
            }
            catch { return; }
            try
            {
                string taskkill = Path.Combine(Environment.SystemDirectory, "taskkill.exe");
                if (File.Exists(taskkill))
                {
                    ProcessStartInfo killInfo = new ProcessStartInfo(taskkill,
                        "/PID " + pid.ToString(System.Globalization.CultureInfo.InvariantCulture) + " /T /F");
                    killInfo.UseShellExecute = false;
                    killInfo.CreateNoWindow = true;
                    killInfo.WindowStyle = ProcessWindowStyle.Hidden;
                    using (Process killer = new Process())
                    {
                        killer.StartInfo = killInfo;
                        if (killer.Start() && !killer.WaitForExit(KillWaitMilliseconds))
                        {
                            try { killer.Kill(); }
                            catch { }
                        }
                    }
                }
            }
            catch { }
            try
            {
                if (!process.HasExited) process.Kill();
            }
            catch { }
        }

        private static CliResult RunCore(string fileName, string arguments, int timeoutMilliseconds, bool preferUtf8, bool markUtf8, Action<CliProgress> progress)
        {
            CliResult result = new CliResult();
            CaptureState state = new CaptureState();
            int effectiveTimeout = timeoutMilliseconds;
            if (ElevationHelper.HasDeadlineEnforced)
            {
                int remaining = ElevationHelper.GetRemainingMilliseconds(timeoutMilliseconds);
                if (remaining <= 0)
                {
                    result.TimedOut = true;
                    result.ExitCode = 124;
                    result.Error = "管理员授权操作已超过允许的执行时间。";
                    return result;
                }
                effectiveTimeout = remaining;
            }
            try
            {
                ProcessStartInfo start = new ProcessStartInfo(fileName, arguments);
                start.UseShellExecute = false;
                start.CreateNoWindow = true;
                start.WindowStyle = ProcessWindowStyle.Hidden;
                start.RedirectStandardOutput = true;
                start.RedirectStandardError = true;
                if (markUtf8 || preferUtf8) start.EnvironmentVariables["SILENTUPDATE_UTF8"] = "1";
                try
                {
                    string exeName = Path.GetFileName(fileName) ?? "";
                    if (exeName.Equals("powershell.exe", StringComparison.OrdinalIgnoreCase))
                    {
                        string defaultModulePath = BuildWindowsPowerShellModulePath();
                        if (!string.IsNullOrEmpty(defaultModulePath)) start.EnvironmentVariables["PSModulePath"] = defaultModulePath;
                    }
                }
                catch { }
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
                    process.Start();
                    Thread outReader = StartStreamReader(process.StandardOutput.BaseStream, false, preferUtf8, state, result, progress);
                    Thread errReader = StartStreamReader(process.StandardError.BaseStream, true, preferUtf8, state, result, progress);
                    if (!process.WaitForExit(effectiveTimeout))
                    {
                        result.TimedOut = true;
                        result.ExitCode = 124;
                        TerminateProcessTree(process);
                        try { process.WaitForExit(KillWaitMilliseconds); }
                        catch { }
                        try
                        {
                            if (!process.HasExited)
                            {
                                process.Kill();
                                process.WaitForExit(KillWaitMilliseconds);
                            }
                        }
                        catch { }
                    }
                    else
                    {
                        result.ExitCode = process.ExitCode;
                    }
                    try { outReader.Join(ReaderJoinMilliseconds); }
                    catch { }
                    try { errReader.Join(ReaderJoinMilliseconds); }
                    catch { }
                }
            }
            catch (Exception ex)
            {
                result.ExitCode = 1;
                lock (state.OutputGate)
                {
                    if (state.Accepting) state.Error.AppendLine(ex.Message);
                }
            }
            state.Accepting = false;
            lock (state.CallbackGate)
            {
                Stopwatch callbackWait = Stopwatch.StartNew();
                while (state.ActiveCallbacks > 0 && callbackWait.ElapsedMilliseconds < ReaderJoinMilliseconds)
                    Monitor.Wait(state.CallbackGate, 100);
            }
            lock (state.OutputGate)
            {
                result.Output = state.Output.ToString();
                result.Error = state.Error.ToString();
            }
            return result;
        }
    }
}
