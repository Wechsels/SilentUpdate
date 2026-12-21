using System;
using System.Diagnostics;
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
            ElevationHelper.CaptureStartupExeHash();
            bool elevatedInvocation = false;
            if (args != null)
            {
                for (int i = 0; i < args.Length; i++)
                {
                    if (args[i] == ElevationHelper.ElevatedApplyArgument) { elevatedInvocation = true; break; }
                }
            }
            if (elevatedInvocation)
            {
                if (ElevationHelper.HasForbiddenTestSurface(args)) return 1;
                AppEnvironment.Configure(args);
                if (!AppEnvironment.ElevatedApply) return 1;
                return ElevationHelper.Run(args);
            }
            AppEnvironment.Configure(args);
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            Application.ThreadException += delegate(object sender, ThreadExceptionEventArgs e)
            {
                HandleUiThreadException(e == null ? null : e.Exception);
            };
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
            if (AppEnvironment.RequestExit)
            {
                return SignalExistingExit(mutexName, exitName);
            }
            int signalProbeIndex = Array.IndexOf(args, "--signal-probe");
            string signalProbeDirectory = AppEnvironment.TestMode && signalProbeIndex >= 0 && signalProbeIndex + 1 < args.Length
                ? args[signalProbeIndex + 1] : null;
            bool createdNew;
            using (Mutex instance = new Mutex(true, mutexName, out createdNew))
            {
                if (!createdNew)
                {
                    if (!AppEnvironment.RequestTray || AppEnvironment.RequestShow)
                    {
                        SignalExistingEvent(showName);
                    }
                    return 0;
                }
                try
                {
                    if (!string.IsNullOrEmpty(signalProbeDirectory))
                        return SelfTest.RunTraySignalProbe(signalProbeDirectory, showName, exitName);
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

        private const int InstanceSignalWaitMilliseconds = 5000;

        private static int SignalExistingExit(string mutexName, string exitName)
        {
            Stopwatch watch = Stopwatch.StartNew();
            bool sawMutex = false;
            while (true)
            {
                try
                {
                    using (Mutex probe = Mutex.OpenExisting(mutexName))
                    {
                        sawMutex = true;
                    }
                }
                catch (WaitHandleCannotBeOpenedException)
                {
                    if (sawMutex) return 0;
                }
                catch (UnauthorizedAccessException)
                {
                    sawMutex = true;
                }
                if (sawMutex)
                {
                    try
                    {
                        using (EventWaitHandle signal = EventWaitHandle.OpenExisting(exitName))
                        {
                            signal.Set();
                            return 0;
                        }
                    }
                    catch (WaitHandleCannotBeOpenedException) { }
                    catch (UnauthorizedAccessException) { }
                }
                if (watch.ElapsedMilliseconds >= InstanceSignalWaitMilliseconds) return sawMutex ? 1 : 0;
                Thread.Sleep(25);
            }
        }

        private static bool SignalExistingEvent(string eventName)
        {
            Stopwatch watch = Stopwatch.StartNew();
            while (true)
            {
                try
                {
                    using (EventWaitHandle signal = EventWaitHandle.OpenExisting(eventName))
                    {
                        signal.Set();
                        return true;
                    }
                }
                catch (WaitHandleCannotBeOpenedException) { }
                catch (UnauthorizedAccessException) { }
                if (watch.ElapsedMilliseconds >= InstanceSignalWaitMilliseconds) return false;
                Thread.Sleep(25);
            }
        }

        private static readonly object UiErrorLock = new object();
        private static bool uiErrorDialogOpen;
        private static string lastUiErrorSignature;
        internal static Action<string, string> UiErrorPresenter = PresentUiError;

        internal static void HandleUiThreadException(Exception ex)
        {
            WriteCrashLog(ex);
            string signature = UiErrorSignature(ex);
            lock (UiErrorLock)
            {
                if (uiErrorDialogOpen || string.Equals(signature, lastUiErrorSignature, StringComparison.Ordinal)) return;
                uiErrorDialogOpen = true;
                lastUiErrorSignature = signature;
            }
            try
            {
                string detail = ex == null ? "未知异常。" : (string.IsNullOrWhiteSpace(ex.Message) ? ex.GetType().Name : ex.Message);
                string message = "界面操作发生异常，刚才的操作可能未完成。\r\n\r\n"
                    + "错误：" + detail + "\r\n\r\n"
                    + "请先重试刚才的操作；若同一错误反复出现，请关闭并重新打开 SilentUpdate。\r\n"
                    + "错误详情已记录到：" + Path.Combine(AppEnvironment.SettingsDirectory, "tray-error.log");
                Action<string, string> presenter = UiErrorPresenter;
                if (presenter != null) presenter(message, "SilentUpdate 界面错误");
            }
            catch { }
            finally
            {
                lock (UiErrorLock) { uiErrorDialogOpen = false; }
            }
        }

        private static string UiErrorSignature(Exception ex)
        {
            if (ex == null) return "null";
            return (ex.GetType().FullName ?? "") + "\n" + (ex.Message ?? "") + "\n" + (ex.StackTrace ?? "");
        }

        private static void PresentUiError(string message, string title)
        {
            Form owner = Form.ActiveForm;
            if (owner == null || owner.IsDisposed || !owner.Visible)
            {
                owner = null;
                foreach (Form candidate in Application.OpenForms)
                {
                    if (candidate != null && !candidate.IsDisposed && candidate.Visible)
                    {
                        owner = candidate;
                        break;
                    }
                }
            }
            if (owner != null) MessageBox.Show(owner, message, title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            else MessageBox.Show(message, title, MessageBoxButtons.OK, MessageBoxIcon.Error);
        }

        internal static void ResetUiErrorStateForTests()
        {
            lock (UiErrorLock)
            {
                uiErrorDialogOpen = false;
                lastUiErrorSignature = null;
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
