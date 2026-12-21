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
        private readonly System.Windows.Forms.Timer statusTimer;
        private readonly EventWaitHandle showEvent;
        private readonly EventWaitHandle exitEvent;
        private readonly Thread listenerThread;
        private readonly Control uiInvoker;
        private TraySettings settings;
        private SettingsForm form;
        private Icon icon;
        private volatile bool exiting = false;
        private string bootstrapText = "正在准备后台组件...";

        internal TrayApplicationContext(BackendService backendService, TraySettings traySettings, bool initiallyShow)
        {
            backend = backendService;
            settings = traySettings;
            showEvent = new EventWaitHandle(false, EventResetMode.AutoReset, "Local\\SilentUpdate.Tray.Show." + AppEnvironment.InstanceScope);
            exitEvent = new EventWaitHandle(false, EventResetMode.AutoReset, "Local\\SilentUpdate.Tray.Exit." + AppEnvironment.InstanceScope);
            uiInvoker = new Control();
            IntPtr invokerHandle = uiInvoker.Handle;

            try { icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
            if (icon == null) icon = SystemIcons.Application;
            notifyIcon = new NotifyIcon();
            notifyIcon.Icon = icon;
            notifyIcon.Text = "SilentUpdate";
            notifyIcon.DoubleClick += delegate { ShowSettings(); };

            menu = new ContextMenuStrip();
            menu.Font = SystemFonts.MenuFont;
            menu.ShowImageMargin = false;
            statusItem = new ToolStripMenuItem("正在读取状态...");
            statusItem.Enabled = false;
            menu.Items.Add(statusItem);
            menu.Items.Add(new ToolStripSeparator());
            ToolStripMenuItem openItem = new ToolStripMenuItem("打开设置");
            openItem.Font = new Font(menu.Font, FontStyle.Bold);
            openItem.Click += delegate { ShowSettings(); };
            menu.Items.Add(openItem);
            ToolStripMenuItem checkItem = new ToolStripMenuItem("立即检查可更新软件");
            checkItem.Click += delegate { ShowSettings(); form.TriggerCheck(); };
            menu.Items.Add(checkItem);
            ToolStripMenuItem updateItem = new ToolStripMenuItem("立即执行维护");
            updateItem.Click += delegate { ShowSettings(); form.TriggerUpdate(); };
            menu.Items.Add(updateItem);
            pauseItem = new ToolStripMenuItem("暂停自动维护");
            pauseItem.Click += delegate
            {
                ShowSettings();
                form.TriggerPauseToggle();
            };
            menu.Items.Add(pauseItem);
            foreach (int hours in new[] { 1, 4, 24 })
            {
                int minutes = hours * 60;
                menu.Items.Add("暂停 " + hours + " 小时", null, delegate { form.PauseFor(minutes); });
            }
            menu.Items.Add(new ToolStripSeparator());
            autoStartItem = new ToolStripMenuItem("开机自启");
            autoStartItem.CheckOnClick = false;
            autoStartItem.Click += delegate
            {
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
                    try
                    {
                        uiInvoker.BeginInvoke(new Action(delegate
                        {
                            if (exiting) return;
                            if (committed)
                            {
                                settings = next;
                                form.SetAutoStart(next.AutoStart);
                                UpdateMenuState();
                            }
                            if (result == null || !result.Success)
                            {
                                string message = result == null ? "开机自启设置失败。" : result.Combined;
                                if (string.IsNullOrEmpty(message)) message = "开机自启设置失败。";
                                MessageBox.Show("开机自启设置警告：" + message, "SilentUpdate");
                            }
                        }));
                    }
                    catch { }
                });
            };
            menu.Items.Add(autoStartItem);
            menu.Items.Add(new ToolStripSeparator());
            ToolStripMenuItem exitItem = new ToolStripMenuItem("退出托盘程序（后台维护继续）");
            exitItem.Click += delegate { ExitApplication(); };
            menu.Items.Add(exitItem);
            menu.Opening += delegate { UpdateMenuState(); };
            notifyIcon.ContextMenuStrip = menu;

            form = new SettingsForm(backend, this, settings);
            autoStartItem.Enabled = false;
            ApplyTraySettings(settings, false);
            UpdateMenuState();

            listenerThread = new Thread(ListenForSignals);
            listenerThread.IsBackground = true;
            listenerThread.Start();

            ThreadPool.QueueUserWorkItem(delegate { Bootstrap(); });

            statusTimer = new System.Windows.Forms.Timer();
            statusTimer.Interval = 2500;
            statusTimer.Tick += delegate { UpdateTrayStatus(); };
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
            AppEnvironment.WriteTrayLog("bootstrap finish ok=" + ok + " message=" + final);
            PostToUi(delegate { form.OnBootstrapCompleted(ok, final); autoStartItem.Enabled = ok; UpdateTrayStatus(); });
        }

        internal void ApplyTraySettings(TraySettings newSettings)
        {
            ApplyTraySettings(newSettings, true);
        }

        public void PostToUi(Action action)
        {
            if (action == null || exiting || uiInvoker.IsDisposed) return;
            try
            {
                if (uiInvoker.InvokeRequired) uiInvoker.BeginInvoke(action);
                else action();
            }
            catch { }
        }

        private void ApplyTraySettings(TraySettings newSettings, bool updateMenu)
        {
            settings = newSettings;
            notifyIcon.Visible = !settings.HideTray;
            if (updateMenu) UpdateMenuState();
        }

        public void ShowSettings()
        {
            if (exiting) return;
            if (uiInvoker.InvokeRequired)
            {
                uiInvoker.BeginInvoke(new Action(ShowSettings));
                return;
            }
            form.RestoreFromTray();
            form.Activate();
            form.BringToFront();
        }

        private void ListenForSignals()
        {
            WaitHandle[] handles = new WaitHandle[] { showEvent, exitEvent };
            while (!exiting)
            {
                int index = WaitHandle.WaitAny(handles);
                if (index == 1)
                {
                    AppEnvironment.WriteTrayLog("exit signal received");
                    try { uiInvoker.BeginInvoke(new Action(ExitApplication)); } catch { }
                    return;
                }
                if (index == 0)
                {
                    AppEnvironment.WriteTrayLog("show signal received");
                    try { uiInvoker.BeginInvoke(new Action(ShowSettings)); } catch { }
                }
            }
        }

        private void UpdateMenuState()
        {
            RuntimeInfo info = backend.Runtime;
            Dictionary<string, object> state = new Dictionary<string, object>();
            Dictionary<string, object> control = new Dictionary<string, object>();
            try { state = JsonUtil.ReadObject(info.StatePath); } catch { }
            try { control = JsonUtil.ReadObject(info.ControlPath); } catch { }
            bool paused = SettingsForm.IsPaused(control);
            string phase = JsonUtil.GetString(state, "phase", "");
            string phaseText = paused ? "已手动暂停" : TranslatePhase(phase, state);
            statusItem.Text = "状态：" + (string.IsNullOrEmpty(phaseText) ? bootstrapText : phaseText);
            pauseItem.Text = paused ? "恢复自动维护" : "暂停自动维护";
            autoStartItem.Checked = settings.AutoStart;
        }

        private void UpdateTrayStatus()
        {
            if (exiting) return;
            RuntimeInfo info = backend.Runtime;
            if (!info.Exists)
            {
                notifyIcon.Text = "SilentUpdate · 正在准备后台组件";
                return;
            }
            try
            {
                Dictionary<string, object> state = JsonUtil.ReadObject(info.StatePath);
                Dictionary<string, object> control = JsonUtil.ReadObject(info.ControlPath);
                bool paused = SettingsForm.IsPaused(control);
                string phase = paused ? "已暂停" : TranslatePhase(JsonUtil.GetString(state, "phase", ""), state);
                string text = "SilentUpdate · " + phase;
                if (text.Length > 63) text = text.Substring(0, 63);
                notifyIcon.Text = text;
            }
            catch
            {
                notifyIcon.Text = "SilentUpdate";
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
            if (uiInvoker.InvokeRequired)
            {
                uiInvoker.BeginInvoke(new Action(ExitApplication));
                return;
            }
            exiting = true;
            AppEnvironment.WriteTrayLog("exit application begin");
            statusTimer.Stop();
            form.PrepareForExit();
            notifyIcon.Visible = false;
            try { form.Close(); form.Dispose(); } catch { }
            try { notifyIcon.Dispose(); } catch { }
            try { showEvent.Set(); } catch { }
            try { exitEvent.Set(); } catch { }
            try { uiInvoker.Dispose(); } catch { }
            ExitThread();
        }
    }
}
