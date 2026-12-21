using System;
using System.Collections.Generic;
using System.IO;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Windows.Forms;
using Microsoft.Win32;

namespace SilentUpdateTray
{
    internal sealed class TraySettings
    {
        public bool AutoStart = true;
        public bool HideTray = false;

        public static TraySettings Load()
        {
            TraySettings settings = new TraySettings();
            try
            {
                Dictionary<string, object> data = JsonUtil.ReadObject(AppEnvironment.SettingsPath);
                if (data.Count > 0)
                {
                    settings.AutoStart = JsonUtil.GetBool(data, "autoStart", true);
                    settings.HideTray = JsonUtil.GetBool(data, "hideTray", false);
                }
            }
            catch { }
            return settings;
        }

        public string ToJson()
        {
            Dictionary<string, object> data = new Dictionary<string, object>();
            data["schemaVersion"] = 1;
            data["autoStart"] = AutoStart;
            data["hideTray"] = HideTray;
            return JsonUtil.SerializePretty(data);
        }

        public void Save()
        {
            Dictionary<string, object> data = new Dictionary<string, object>();
            data["schemaVersion"] = 1;
            data["autoStart"] = AutoStart;
            data["hideTray"] = HideTray;
            JsonUtil.WriteObjectAtomic(AppEnvironment.SettingsPath, data);
        }
    }

    internal static class FileSnapshot
    {
        private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);

        public static byte[] ReadBytesOrNull(string path)
        {
            try { return File.Exists(path) ? File.ReadAllBytes(path) : null; }
            catch { return null; }
        }

        public static bool RestoreIfUnchanged(string path, string expectedWritten, byte[] previous)
        {
            try
            {
                if (!File.Exists(path)) return false;
                byte[] current = File.ReadAllBytes(path);
                byte[] expected = Utf8NoBom.GetBytes(expectedWritten ?? "");
                if (current.Length != expected.Length) return false;
                for (int i = 0; i < current.Length; i++)
                {
                    if (current[i] != expected[i]) return false;
                }
                if (previous == null)
                {
                    File.Delete(path);
                    return true;
                }
                string directory = Path.GetDirectoryName(path);
                if (!string.IsNullOrEmpty(directory)) Directory.CreateDirectory(directory);
                string temp = path + ".restore." + System.Diagnostics.Process.GetCurrentProcess().Id + "." + Guid.NewGuid().ToString("N");
                try
                {
                    File.WriteAllBytes(temp, previous);
                    if (File.Exists(path)) File.Replace(temp, path, null);
                    else File.Move(temp, path);
                }
                finally
                {
                    if (File.Exists(temp)) { try { File.Delete(temp); } catch { } }
                }
                return true;
            }
            catch { return false; }
        }
    }

    internal sealed class RuntimeInfo
    {
        public string RootPath = "";
        public string TaskName = "";
        public string Version = "";
        public bool Exists = false;
        public bool Legacy = false;
        public string InstallJsonPath { get { return Path.Combine(RootPath, "install.json"); } }
        public string ConfigPath { get { return Path.Combine(RootPath, "config.json"); } }
        public string StatePath { get { return Path.Combine(RootPath, "state.json"); } }
        public string HistoryPath { get { return Path.Combine(RootPath, "history.json"); } }
        public string ControlPath { get { return Path.Combine(RootPath, "control.json"); } }
        public string ScriptsPath { get { return Path.Combine(RootPath, "scripts"); } }
        public string LogsPath { get { return Path.Combine(RootPath, "logs"); } }
        public string CliScript { get { return Path.Combine(ScriptsPath, "silentupdate.ps1"); } }
    }

    internal static class AppEnvironment
    {
        public static bool TestMode;
        public static string TestRoot;
        public static string TestTaskName;
        // Isolated tests only: lets the standard-user path run on an elevated CI runner.
        public static bool SimulateStandardUser;
        public static bool RequestShow;
        public static bool RequestExit;
        public static bool RequestTray;
        public static string SelfTestReport;
        public static string UiSmokeDirectory;
        public static bool ElevatedApply;
        public static string ElevationToken = "";

        public static string AppVersion
        {
            get { return Assembly.GetExecutingAssembly().GetName().Version.ToString(3); }
        }

        public static string LocalAppDataRoot
        {
            get
            {
                if (TestMode) return Path.Combine(TestRoot, "LocalAppData");
                return Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            }
        }

        public static string ProgramDataRoot
        {
            get
            {
                if (TestMode) return Path.Combine(TestRoot, "ProgramData");
                return Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData);
            }
        }

        public static string SettingsDirectory
        {
            get { return Path.Combine(LocalAppDataRoot, "SilentUpdate"); }
        }

        public static string SettingsPath
        {
            get { return Path.Combine(SettingsDirectory, "tray.json"); }
        }

        public static string ElevationResultPath
        {
            get { return Path.Combine(SettingsDirectory, "elevation-result.json"); }
        }

        public static string StableDirectory
        {
            get { return Path.Combine(LocalAppDataRoot, "Programs", "SilentUpdate"); }
        }

        public static string StableExePath
        {
            get { return Path.Combine(StableDirectory, "SilentUpdate.exe"); }
        }

        public static string CommandDirectory
        {
            get { return Path.Combine(LocalAppDataRoot, "Microsoft", "WindowsApps"); }
        }

        public static string TaskName
        {
            get
            {
                if (!string.IsNullOrEmpty(TestTaskName)) return TestTaskName;
                return "SilentUpdate-Monitor";
            }
        }

        public static string RunRegistrySubKey
        {
            get
            {
                if (TestMode) return "Software\\SilentUpdateTest";
                return "Software\\Microsoft\\Windows\\CurrentVersion\\Run";
            }
        }

        public static string InstanceScope
        {
            get
            {
                if (!TestMode) return "Default";
                return HashText(TestRoot).Substring(0, 12);
            }
        }

        public static string DefaultTestTaskName
        {
            get { return "SilentUpdate-TrayTest-" + HashText(TestRoot).Substring(0, 8); }
        }

        public static void Configure(string[] args)
        {
            string envRoot = Environment.GetEnvironmentVariable("SILENTUPDATE_TEST_ROOT");
            string envTask = Environment.GetEnvironmentVariable("SILENTUPDATE_TEST_TASK");
            if (!string.IsNullOrEmpty(envRoot)) TestRoot = envRoot;
            if (!string.IsNullOrEmpty(envTask)) TestTaskName = envTask;

            for (int i = 0; i < args.Length; i++)
            {
                string arg = args[i];
                if (arg == "--show") RequestShow = true;
                else if (arg == "--exit") RequestExit = true;
                else if (arg == "--tray") RequestTray = true;
                else if (arg == "--test-root" && i + 1 < args.Length) TestRoot = args[++i];
                else if (arg == "--test-task" && i + 1 < args.Length) TestTaskName = args[++i];
                else if (arg == "--self-test" && i + 1 < args.Length) SelfTestReport = args[++i];
                else if (arg == "--ui-smoke" && i + 1 < args.Length) UiSmokeDirectory = args[++i];
                else if (arg == "--elevated-apply") ElevatedApply = true;
                else if (arg == "--elevation-token" && i + 1 < args.Length) ElevationToken = args[++i];
            }

            if (!string.IsNullOrEmpty(TestRoot))
            {
                TestMode = true;
                TestRoot = Path.GetFullPath(TestRoot);
                if (string.IsNullOrEmpty(TestTaskName))
                {
                    TestTaskName = DefaultTestTaskName;
                }
                SimulateStandardUser = string.Equals(
                    Environment.GetEnvironmentVariable("SILENTUPDATE_TEST_STANDARD_USER"), "1", StringComparison.Ordinal);
            }
        }

        public static string CurrentExePath
        {
            get { return Assembly.GetExecutingAssembly().Location; }
        }

        public static string HashText(string text)
        {
            using (SHA256 sha = SHA256.Create())
            {
                byte[] bytes = sha.ComputeHash(Encoding.UTF8.GetBytes((text ?? "").ToLowerInvariant()));
                StringBuilder builder = new StringBuilder();
                for (int i = 0; i < 8; i++) builder.Append(bytes[i].ToString("x2"));
                return builder.ToString();
            }
        }

        public static bool IsOnAcPower()
        {
            try
            {
                return SystemInformation.PowerStatus.PowerLineStatus == PowerLineStatus.Online;
            }
            catch
            {
                return true;
            }
        }

        public static string GetRunValue()
        {
            if (TestMode)
            {
                try
                {
                    string testPath = Path.Combine(TestRoot, "autostart-run-value.txt");
                    return File.Exists(testPath) ? File.ReadAllText(testPath) : null;
                }
                catch { return null; }
            }
            try
            {
                using (RegistryKey key = Registry.CurrentUser.OpenSubKey(RunRegistrySubKey, false))
                {
                    if (key == null) return null;
                    return key.GetValue("SilentUpdate") as string;
                }
            }
            catch { return null; }
        }

        public static void SetRunValue(string value)
        {
            if (TestMode)
            {
                File.WriteAllText(Path.Combine(TestRoot, "autostart-run-value.txt"), value ?? "", new UTF8Encoding(false));
                return;
            }
            using (RegistryKey key = Registry.CurrentUser.CreateSubKey(RunRegistrySubKey))
            {
                if (key != null) key.SetValue("SilentUpdate", value, RegistryValueKind.String);
            }
        }

        public static void DeleteRunValue()
        {
            if (TestMode)
            {
                try
                {
                    string testPath = Path.Combine(TestRoot, "autostart-run-value.txt");
                    if (File.Exists(testPath)) File.Delete(testPath);
                }
                catch { }
                return;
            }
            try
            {
                using (RegistryKey key = Registry.CurrentUser.OpenSubKey(RunRegistrySubKey, true))
                {
                    if (key != null) key.DeleteValue("SilentUpdate", false);
                }
            }
            catch { }
        }

        public static void WriteTrayLog(string message)
        {
            try
            {
                if (!Directory.Exists(SettingsDirectory)) return;
                string path = Path.Combine(SettingsDirectory, "tray.log");
                File.AppendAllText(path, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + (message ?? "") + Environment.NewLine, new UTF8Encoding(false));
            }
            catch { }
        }
    }
}
