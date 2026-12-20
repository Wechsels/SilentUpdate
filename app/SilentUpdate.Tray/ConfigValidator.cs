using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;

namespace SilentUpdateTray
{
    internal static class ConfigValidator
    {
        private const int ValidationTimeoutMilliseconds = 30000;

        public static void Validate(RuntimeInfo info, Dictionary<string, object> candidate)
        {
            if (info == null) throw new ArgumentNullException("info");
            if (candidate == null) throw new ArgumentNullException("candidate");
            if (string.IsNullOrEmpty(info.RootPath)) throw new InvalidOperationException("Runtime root path is not available.");
            if (!Directory.Exists(info.RootPath)) throw new InvalidOperationException("Runtime directory was not found.");

            string scriptPath = Path.Combine(info.ScriptsPath, "validate-config.ps1");
            if (!File.Exists(scriptPath)) throw new FileNotFoundException("Configuration validation script was not found.", scriptPath);

            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
            if (!File.Exists(powershell)) throw new FileNotFoundException("Windows PowerShell was not found.", powershell);

            string unique = System.Diagnostics.Process.GetCurrentProcess().Id.ToString(CultureInfo.InvariantCulture)
                + "." + Guid.NewGuid().ToString("N");
            string tempPath = Path.Combine(info.RootPath, ".validate-config." + unique + ".json");
            try
            {
                JsonUtil.WriteObjectAtomic(tempPath, candidate);

                string arguments = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " + Quote(scriptPath)
                    + " -CandidatePath " + Quote(tempPath);
                CliResult result = ProcessRunner.Run(powershell, arguments, ValidationTimeoutMilliseconds);
                if (result == null) throw new InvalidOperationException("Configuration validation did not return a result.");
                if (result.TimedOut) throw new InvalidOperationException("Configuration validation timed out.");
                if (result.ExitCode != 0)
                {
                    string detail = (result.Combined ?? "").Trim();
                    if (detail.Length == 0) detail = "validator returned no details.";
                    throw new InvalidOperationException("Configuration validation failed (exit code "
                        + result.ExitCode.ToString(CultureInfo.InvariantCulture) + "): " + detail);
                }
            }
            finally
            {
                try
                {
                    if (File.Exists(tempPath)) File.Delete(tempPath);
                }
                catch { }
            }
        }

        private static string Quote(string value)
        {
            if (string.IsNullOrEmpty(value)) return "\"\"";
            StringBuilder builder = new StringBuilder();
            builder.Append('"');
            int backslashes = 0;
            for (int i = 0; i < value.Length; i++)
            {
                char c = value[i];
                if (c == '\\')
                {
                    backslashes++;
                }
                else if (c == '"')
                {
                    builder.Append('\\', backslashes * 2 + 1);
                    builder.Append('"');
                    backslashes = 0;
                }
                else
                {
                    if (backslashes > 0)
                    {
                        builder.Append('\\', backslashes);
                        backslashes = 0;
                    }
                    builder.Append(c);
                }
            }
            if (backslashes > 0) builder.Append('\\', backslashes * 2);
            builder.Append('"');
            return builder.ToString();
        }
    }
}
