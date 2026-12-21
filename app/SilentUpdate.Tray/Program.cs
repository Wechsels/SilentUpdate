using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    internal static class Program
    {
        [STAThread]
        private static int Main(string[] args)
        {
            AppEnvironment.Configure(args);
            if (AppEnvironment.ElevatedApply)
            {
                return ElevationHelper.Run(args);
            }
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            Application.ThreadException += delegate(object sender, ThreadExceptionEventArgs e) { WriteCrashLog(e.Exception); };
            AppDomain.CurrentDomain.UnhandledException += delegate(object sender, UnhandledExceptionEventArgs e)
            {
                WriteCrashLog(e.ExceptionObject as Exception);
            };

            if (!string.IsNullOrEmpty(AppEnvironment.SelfTestReport))
            {
                return SelfTest.Run(AppEnvironment.SelfTestReport);
            }
            int uiQaIndex = Array.IndexOf(args, "--ui-qa");
            if (uiQaIndex >= 0 && uiQaIndex + 1 < args.Length)
            {
                return SelfTest.RunUiQa(args[uiQaIndex + 1], Array.IndexOf(args, "--check-window-paint") >= 0);
            }
            if (!string.IsNullOrEmpty(AppEnvironment.UiSmokeDirectory))
            {
                return SelfTest.RunUiSmoke(AppEnvironment.UiSmokeDirectory, Array.IndexOf(args, "--check-window-paint") >= 0);
            }

            string mutexName = "Local\\SilentUpdate.Tray.Instance." + AppEnvironment.InstanceScope;
            string showName = "Local\\SilentUpdate.Tray.Show." + AppEnvironment.InstanceScope;
            string exitName = "Local\\SilentUpdate.Tray.Exit." + AppEnvironment.InstanceScope;
            int signalProbeIndex = Array.IndexOf(args, "--signal-probe");
            string signalProbeDirectory = AppEnvironment.TestMode && signalProbeIndex >= 0 && signalProbeIndex + 1 < args.Length
                ? args[signalProbeIndex + 1] : null;
            bool createdNew;
            using (Mutex instance = new Mutex(true, mutexName, out createdNew))
            {
                if (!createdNew)
                {
                    try
                    {
                        if (AppEnvironment.RequestExit)
                        {
                            using (EventWaitHandle signal = EventWaitHandle.OpenExisting(exitName))
                            {
                                signal.Set();
                            }
                        }
                        else if (!AppEnvironment.RequestTray || AppEnvironment.RequestShow)
                        {
                            using (EventWaitHandle signal = EventWaitHandle.OpenExisting(showName))
                            {
                                signal.Set();
                            }
                        }
                    }
                    catch { }
                    return 0;
                }
                try
                {
                    if (!string.IsNullOrEmpty(signalProbeDirectory))
                        return SelfTest.RunTraySignalProbe(signalProbeDirectory, showName, exitName);
                    if (AppEnvironment.RequestExit) return 0;
                    BackendService backend = new BackendService();
                    TraySettings settings = TraySettings.Load();
                    bool showInitially = AppEnvironment.RequestShow;
                    using (TrayApplicationContext context = new TrayApplicationContext(backend, settings, showInitially))
                    {
                        Application.Run(context);
                    }
                    return 0;
                }
                finally
                {
                    try { instance.ReleaseMutex(); } catch { }
                }
            }
        }

        private static void WriteCrashLog(Exception ex)
        {
            if (ex == null) return;
            try
            {
                Directory.CreateDirectory(AppEnvironment.SettingsDirectory);
                string path = Path.Combine(AppEnvironment.SettingsDirectory, "tray-error.log");
                File.AppendAllText(path, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + ex + Environment.NewLine, new UTF8Encoding(false));
            }
            catch { }
        }
    }
}
