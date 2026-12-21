using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Threading;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    public sealed class TrayApplicationContext : ApplicationContext
    {
        private readonly BackendService backend;
        private readonly NotifyIcon notifyIcon;
        private readonly ContextMenuStrip menu;
        private readonly ToolStripMenuItem statusItem;
        private readonly ToolStripMenuItem pauseItem;
        private readonly ToolStripMenuItem autoStartItem;
        private readonly ToolStripMenuItem checkItem;
        private readonly ToolStripMenuItem updateItem;
        private readonly List<ToolStripMenuItem> pauseDurationItems = new List<ToolStripMenuItem>();
        private readonly System.Windows.Forms.Timer statusTimer;
        private readonly EventWaitHandle showEvent;
        private readonly EventWaitHandle exitEvent;
        private readonly Thread listenerThread;
        private readonly int uiThreadId;
        private readonly Control uiInvoker;
        private TraySettings settings;
        private SettingsForm form;
        private Icon icon;
        private Font menuBoldFont;
        private bool ownsIcon;
        private bool autoStartBusy;
        private bool lastCommandBusy;
        private volatile bool exiting = false;
        private volatile bool bootstrapDone = false;
        private volatile bool bootstrapOk = false;
        private volatile string bootstrapText = "正在准备后台组件...";

        internal TrayApplicationContext(BackendService backendService, TraySettings traySettings, bool initiallyShow)
        {
            backend = backendService;
            settings = traySettings;
            showEvent = new EventWaitHandle(false, EventResetMode.AutoReset, "Local\\SilentUpdate.Tray.Show." + AppEnvironment.InstanceScope);
            exitEvent = new EventWaitHandle(false, EventResetMode.AutoReset, "Local\\SilentUpdate.Tray.Exit." + AppEnvironment.InstanceScope);
            uiThreadId = Thread.CurrentThread.ManagedThreadId;
            uiInvoker = new Control();
            IntPtr invokerHandle = uiInvoker.Handle;

            try { icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
            if (icon == null) icon = SystemIcons.Application;
            else ownsIcon = true;
            notifyIcon = new NotifyIcon();
            notifyIcon.Icon = icon;
            notifyIcon.Text = "SilentUpdate";
            notifyIcon.DoubleClick += delegate { ShowSettings(); };

            menu = new ContextMenuStrip();
            menu.ShowImageMargin = false;
            statusItem = new ToolStripMenuItem("正在读取状态...");
            statusItem.Enabled = false;
            menu.Items.Add(statusItem);
            menu.Items.Add(new ToolStripSeparator());
            ToolStripMenuItem openItem = new ToolStripMenuItem("打开设置");
            openItem.Click += delegate { ShowSettings(); };
            menu.Items.Add(openItem);
            checkItem = new ToolStripMenuItem("立即检查可更新软件");
            checkItem.Click += delegate
            {
                InvokeTrayAction(true, delegate(SettingsForm target) { target.TriggerCheck(); });
            };
            menu.Items.Add(checkItem);
            updateItem = new ToolStripMenuItem("立即执行维护");
            updateItem.Click += delegate
            {
                InvokeTrayAction(true, delegate(SettingsForm target) { target.TriggerUpdate(); });
            };
            menu.Items.Add(updateItem);
            pauseItem = new ToolStripMenuItem("暂停自动维护");
            pauseItem.Click += delegate
            {
                InvokeTrayAction(false, delegate(SettingsForm target) { target.TriggerPauseToggle(); });
            };
            menu.Items.Add(pauseItem);
            foreach (int hours in new[] { 1, 4, 24 })
            {
                int pauseMinutes = hours * 60;
                ToolStripMenuItem pauseForItem = new ToolStripMenuItem("暂停 " + hours + " 小时");
                pauseForItem.Click += delegate
                {
                    InvokeTrayAction(false, delegate(SettingsForm target) { target.PauseFor(pauseMinutes); });
                };
                pauseDurationItems.Add(pauseForItem);
                menu.Items.Add(pauseForItem);
            }
            menu.Items.Add(new ToolStripSeparator());
            autoStartItem = new ToolStripMenuItem("开机自启");
            autoStartItem.CheckOnClick = false;
            autoStartItem.Click += delegate
            {
                if (exiting || autoStartBusy || !bootstrapDone || !bootstrapOk || IsCommandBusy()) return;
                autoStartBusy = true;
                UpdateMenuState();
                TraySettings next = new TraySettings { AutoStart = !settings.AutoStart, HideTray = settings.HideTray };
                bool adminMode = backend.IsElevationEnabled();
                byte[] previousTrayBytes = FileSnapshot.ReadBytesOrNull(AppEnvironment.SettingsPath);
                ThreadPool.QueueUserWorkItem(delegate
                {
                    CliResult result = null;
                    bool committed = false;
                    try
                    {
                        next.Save();
                        string writtenTray = next.ToJson();
                        if (adminMode)
                        {
                            result = backend.ApplyElevation(true, delegate { });
                            if (result.Success)
                            {
                                committed = true;
                            }
                            else
                            {
                                FileSnapshot.RestoreIfUnchanged(AppEnvironment.SettingsPath, writtenTray, previousTrayBytes);
                            }
                        }
                        else
                        {
                            committed = true;
                            result = backend.ApplyAutoStart(next.AutoStart, delegate { });
                        }
                    }
                    catch (Exception ex)
                    {
                        result = new CliResult();
                        result.ExitCode = 1;
                        result.Error = ex.Message;
                    }
                    PostToUi(delegate
                    {
                        autoStartBusy = false;
                        if (exiting) return;
                        if (committed)
                        {
                            settings = next;
                            try
                            {
                                if (form != null && !form.IsDisposed) form.SetAutoStart(next.AutoStart);
                            }
                            catch (Exception ex) { AppEnvironment.WriteTrayLog("autostart ui update failed: " + ex); }
                        }
                        UpdateMenuState();
                        if (result == null || !result.Success)
                        {
                            string message = result == null ? "开机自启设置失败。" : result.Combined;
                            if (string.IsNullOrEmpty(message)) message = "开机自启设置失败。";
                            MessageBox.Show("开机自启设置警告：" + message, "SilentUpdate");
                        }
                    });
                });
            };
            menu.Items.Add(autoStartItem);
            menu.Items.Add(new ToolStripSeparator());
            ToolStripMenuItem exitItem = new ToolStripMenuItem("退出托盘程序（后台维护继续）");
            exitItem.Click += delegate { ExitApplication(); };
            menu.Items.Add(exitItem);
            Theme.StyleMenu(menu);
            menuBoldFont = new Font(menu.Font, FontStyle.Bold);
            openItem.Font = menuBoldFont;
            menu.Opening += delegate { UpdateMenuState(); };
            notifyIcon.ContextMenuStrip = menu;

            form = new SettingsForm(backend, this, settings);
            ApplyTraySettings(settings, false);
            UpdateMenuState();

            listenerThread = new Thread(ListenForSignals);
            listenerThread.IsBackground = true;
            listenerThread.Start();

            ThreadPool.QueueUserWorkItem(delegate { Bootstrap(); });

            statusTimer = new System.Windows.Forms.Timer();
            statusTimer.Interval = 2500;
            statusTimer.Tick += delegate
            {
                bool busy = IsCommandBusy();
                if (busy != lastCommandBusy) UpdateMenuState();
                UpdateTrayStatus();
            };
            statusTimer.Start();

            if (initiallyShow) ShowSettings();
        }

        private void Bootstrap()
        {
            string lastMessage = "";
            AppEnvironment.WriteTrayLog("bootstrap start autoStart=" + settings.AutoStart);
            bool ok = false;
            try
            {
                ok = backend.EnsureBackend(settings.AutoStart, false, delegate(string message)
                {
                    lastMessage = message;
                    bootstrapText = message;
                    AppEnvironment.WriteTrayLog("bootstrap: " + message);
                });
            }
            catch (Exception ex)
            {
                lastMessage = "后台组件初始化异常：" + ex.Message;
                AppEnvironment.WriteTrayLog("bootstrap exception: " + ex);
            }
            string final = ok ? "后台组件已就绪" : (string.IsNullOrEmpty(lastMessage) ? "后台组件初始化失败" : lastMessage);
            bootstrapText = final;
            bootstrapOk = ok;
            bootstrapDone = true;
            AppEnvironment.WriteTrayLog("bootstrap finish ok=" + ok + " message=" + final);
            PostToUi(delegate
            {
                if (exiting) return;
                try
                {
                    SettingsForm target = form;
                    if (target != null && !target.IsDisposed) target.OnBootstrapCompleted(ok, final);
                }
                catch (Exception ex) { AppEnvironment.WriteTrayLog("bootstrap ui update failed: " + ex); }
                UpdateMenuState();
                UpdateTrayStatus();
            });
        }

        internal void OnBackendRepaired()
        {
            if (exiting) return;
            if (!OnUiThread)
            {
                PostToUi(new Action(OnBackendRepaired));
                return;
            }
            bootstrapText = "后台组件已就绪";
            bootstrapOk = true;
            bootstrapDone = true;
            UpdateMenuState();
            UpdateTrayStatus();
        }

        internal void ApplyTraySettings(TraySettings newSettings)
        {
            ApplyTraySettings(newSettings, true);
        }

        private bool OnUiThread
        {
            get { return Thread.CurrentThread.ManagedThreadId == uiThreadId; }
        }

        private bool IsCommandBusy()
        {
            return form != null && !form.IsDisposed && form.CommandBusy;
        }

        public void PostToUi(Action action)
        {
            if (action == null || exiting) return;
            if (OnUiThread)
            {
                try { action(); }
                catch (Exception ex) { AppEnvironment.WriteTrayLog("ui action failed: " + ex); }
                return;
            }
            try
            {
                if (uiInvoker.IsDisposed) return;
                uiInvoker.BeginInvoke(new Action(delegate
                {
                    if (exiting) return;
                    try { action(); }
                    catch (Exception ex) { AppEnvironment.WriteTrayLog("ui action failed: " + ex); }
                }));
            }
            catch (ObjectDisposedException) { }
            catch (InvalidOperationException) { }
        }

        private void ApplyTraySettings(TraySettings newSettings, bool updateMenu)
        {
            if (newSettings == null || exiting) return;
            if (!OnUiThread)
            {
                PostToUi(delegate { ApplyTraySettings(newSettings, updateMenu); });
                return;
            }
            settings = newSettings;
            try
            {
                if (notifyIcon != null) notifyIcon.Visible = !settings.HideTray;
            }
            catch { }
            if (updateMenu) UpdateMenuState();
        }

        private SettingsForm EnsureForm()
        {
            if (form == null || form.IsDisposed)
            {
                form = new SettingsForm(backend, this, settings);
                if (bootstrapDone) form.OnBootstrapCompleted(bootstrapOk, bootstrapText);
            }
            return form;
        }

        private void ShowFormCore(SettingsForm target)
        {
            target.RestoreFromTray();
            target.Activate();
            target.BringToFront();
        }

        public void ShowSettings()
        {
            if (exiting) return;
            if (!OnUiThread)
            {
                PostToUi(new Action(ShowSettings));
                return;
            }
            try
            {
                ShowFormCore(EnsureForm());
            }
            catch (Exception ex)
            {
                AppEnvironment.WriteTrayLog("show settings failed: " + ex);
            }
        }

        private void InvokeTrayAction(bool showWindow, Action<SettingsForm> action)
        {
            if (exiting || action == null) return;
            if (!OnUiThread)
            {
                PostToUi(delegate { InvokeTrayAction(showWindow, action); });
                return;
            }
            try
            {
                SettingsForm target = EnsureForm();
                if (target.CommandBusy)
                {
                    if (showWindow) ShowFormCore(target);
                    UpdateMenuState();
                    return;
                }
                if (showWindow) ShowFormCore(target);
                action(target);
            }
            catch (Exception ex)
            {
                AppEnvironment.WriteTrayLog("tray action failed: " + ex);
            }
        }

        private void ListenForSignals()
        {
            WaitHandle[] handles = new WaitHandle[] { showEvent, exitEvent };
            while (!exiting)
            {
                int index;
                try { index = WaitHandle.WaitAny(handles); }
                catch (ObjectDisposedException) { return; }
                if (index == 1)
                {
                    AppEnvironment.WriteTrayLog("exit signal received");
                    PostToUi(new Action(ExitApplication));
                    return;
                }
                if (index == 0)
                {
                    AppEnvironment.WriteTrayLog("show signal received");
                    PostToUi(new Action(ShowSettings));
                }
            }
        }

        private void UpdateMenuState()
        {
            if (exiting) return;
            try
            {
                RuntimeInfo info = backend.Runtime;
                Dictionary<string, object> state = new Dictionary<string, object>();
                Dictionary<string, object> control = new Dictionary<string, object>();
                try { state = JsonUtil.ReadObject(info.StatePath); } catch { }
                try { control = JsonUtil.ReadObject(info.ControlPath); } catch { }
                bool paused = SettingsForm.IsPaused(control);
                bool commandBusy = IsCommandBusy();
                lastCommandBusy = commandBusy;
                string phase = JsonUtil.GetString(state, "phase", "");
                string phaseText;
                if (!bootstrapDone) phaseText = bootstrapText;
                else if (!bootstrapOk) phaseText = string.IsNullOrEmpty(bootstrapText) ? "后台组件初始化失败" : bootstrapText;
                else if (commandBusy) phaseText = "正在执行命令，请稍候…";
                else phaseText = paused ? "已手动暂停" : TranslatePhase(phase, state);
                statusItem.Text = "状态：" + (string.IsNullOrEmpty(phaseText) ? "准备中" : phaseText);
                pauseItem.Text = paused ? "恢复自动维护" : "暂停自动维护";
                autoStartItem.Checked = settings.AutoStart;
                bool ready = bootstrapDone && bootstrapOk;
                bool canRunCommand = ready && !commandBusy;
                checkItem.Enabled = canRunCommand;
                updateItem.Enabled = canRunCommand;
                pauseItem.Enabled = canRunCommand;
                foreach (ToolStripMenuItem item in pauseDurationItems) item.Enabled = canRunCommand;
                autoStartItem.Enabled = canRunCommand && !autoStartBusy;
            }
            catch { }
        }

        private void SetTrayText(string text)
        {
            if (exiting || notifyIcon == null) return;
            if (string.IsNullOrEmpty(text)) text = "SilentUpdate";
            if (text.Length > 63) text = text.Substring(0, 63);
            try
            {
                if (notifyIcon.Text != text) notifyIcon.Text = text;
            }
            catch { }
        }

        private void UpdateTrayStatus()
        {
            if (exiting) return;
            try
            {
                RuntimeInfo info = backend.Runtime;
                if (!info.Exists)
                {
                    SetTrayText("SilentUpdate · 正在准备后台组件");
                    return;
                }
                Dictionary<string, object> state = JsonUtil.ReadObject(info.StatePath);
                Dictionary<string, object> control = JsonUtil.ReadObject(info.ControlPath);
                bool paused = SettingsForm.IsPaused(control);
                string phase = paused ? "已暂停" : TranslatePhase(JsonUtil.GetString(state, "phase", ""), state);
                SetTrayText("SilentUpdate · " + phase);
            }
            catch
            {
                SetTrayText("SilentUpdate");
            }
        }

        private static string TranslatePhase(string phase, Dictionary<string, object> state)
        {
            switch (phase)
            {
                case "starting": return "正在启动";
                case "waiting_for_idle": return "等待空闲";
                case "idle": return "空闲待命";
                case "maintaining": return "正在维护";
                case "paused": return JsonUtil.GetStringList(state, "lastPauseReasons").Contains("outside_window") ? "等待维护时段" : "等待重新评估";
                case "blocked": return "安全条件暂停";
                case "cooldown": return "重试冷却";
                case "interrupted": return "已中断并保存进度";
                case "stopping": return "正在停止";
                case "stopped": return "已停止";
                case "config_error": return "配置错误";
                default: return "准备中";
            }
        }

        public void ExitApplication()
        {
            if (exiting) return;
            if (!OnUiThread)
            {
                try { uiInvoker.BeginInvoke(new Action(ExitApplication)); } catch { }
                return;
            }
            if (exiting) return;
            exiting = true;
            AppEnvironment.WriteTrayLog("exit application begin");
            try { if (statusTimer != null) statusTimer.Stop(); } catch { }
            try
            {
                SettingsForm target = form;
                if (target != null && !target.IsDisposed)
                {
                    target.PrepareForExit();
                    target.Close();
                    target.Dispose();
                }
            }
            catch { }
            form = null;
            try
            {
                notifyIcon.Visible = false;
                notifyIcon.ContextMenuStrip = null;
                notifyIcon.Dispose();
            }
            catch { }
            try { menu.Dispose(); } catch { }
            try { if (menuBoldFont != null) menuBoldFont.Dispose(); } catch { }
            try { if (ownsIcon && icon != null) icon.Dispose(); } catch { }
            try { showEvent.Set(); } catch { }
            try { exitEvent.Set(); } catch { }
            try { uiInvoker.Dispose(); } catch { }
            ExitThread();
        }
    }
}
