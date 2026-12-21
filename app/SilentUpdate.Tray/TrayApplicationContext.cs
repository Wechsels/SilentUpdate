using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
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
        private readonly ToolStripMenuItem exitItem;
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
        private bool autoStartApplyFailed;
        private bool lastCommandBusy;
        private bool exitRequested;
        private bool stoppingBackend;
        private bool backendStopped;
        private string lastBlockBalloonDate = "";
        private string lastBlockBalloonReason = "";
        private const double DefaultSuspendMaxHours = 168.0;
        private readonly object healthLock = new object();
        private readonly Dictionary<string, CachedJsonFile> jsonCache = new Dictionary<string, CachedJsonFile>(StringComparer.OrdinalIgnoreCase);

        private sealed class CachedJsonFile
        {
            public DateTime WriteUtc;
            public long Length;
            public Dictionary<string, object> Value;
        }

        private Dictionary<string, object> ReadJsonCached(string path)
        {
            if (string.IsNullOrEmpty(path)) return new Dictionary<string, object>();
            try
            {
                FileInfo file = new FileInfo(path);
                if (!file.Exists) return new Dictionary<string, object>();
                DateTime write = file.LastWriteTimeUtc;
                long length = file.Length;
                lock (jsonCache)
                {
                    CachedJsonFile cached;
                    if (jsonCache.TryGetValue(path, out cached) && cached.WriteUtc == write && cached.Length == length)
                        return cached.Value;
                }
                Dictionary<string, object> value = JsonUtil.ReadObject(path);
                lock (jsonCache)
                {
                    jsonCache[path] = new CachedJsonFile { WriteUtc = write, Length = length, Value = value };
                }
                return value;
            }
            catch
            {
                lock (jsonCache) { jsonCache.Remove(path); }
                return new Dictionary<string, object>();
            }
        }

        private DateTime nextSuspendHealthCheckUtc = DateTime.MinValue;
        private DateTime nextTaskHealthCheckUtc = DateTime.MinValue;
        private int suspendHealthBusy = 0;
        private int lastTaskHealth = 0; // 0 unknown/ok, 1 absent, 2 disabled
        private string lastSuspendHealthSignature = "";
        private string lastSuspendHealthDate = "";
        private string suspendHealthText = "";
        private string suspendHealthDetail = "";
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
                if (exiting || exitRequested || autoStartBusy || !bootstrapDone || !bootstrapOk || IsCommandBusy()) return;
                autoStartBusy = true;
                UpdateMenuState();
                // A failed non-admin apply keeps the saved preference; the next click retries that
                // same preference instead of silently flipping it to the opposite value.
                TraySettings next = autoStartApplyFailed
                    ? new TraySettings { AutoStart = settings.AutoStart, HideTray = settings.HideTray }
                    : new TraySettings { AutoStart = !settings.AutoStart, HideTray = settings.HideTray };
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
                        autoStartApplyFailed = committed && !adminMode && (result == null || !result.Success);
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
                            string detail = result == null ? "后台未返回结果。" : (result.Combined ?? "").Trim();
                            if (detail.Length == 0) detail = result == null ? "开机自启设置失败。" : ("退出码 " + result.ExitCode + "。");
                            if (committed && !adminMode)
                            {
                                MessageBox.Show("偏好已保存，但系统开机自启未生效或未完全生效。\r\n" + detail +
                                    "\r\n\r\n可点击菜单中的“开机自启（系统未生效，点击重试）”重试，或在设置窗口重新保存；若仍失败请检查后台任务和权限。",
                                    "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                            }
                            else
                            {
                                MessageBox.Show("开机自启设置警告：" + detail, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                            }
                        }
                    });
                });
            };
            menu.Items.Add(autoStartItem);
            menu.Items.Add(new ToolStripSeparator());
            exitItem = new ToolStripMenuItem("退出托盘程序（暂停后台维护）");
            exitItem.Click += delegate { RequestFullExit(); };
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
                if (exitRequested)
                {
                    ContinueFullExit();
                    return;
                }
                bool busy = IsCommandBusy();
                if (busy != lastCommandBusy) UpdateMenuState();
                UpdateTrayStatus();
                MaybeScheduleSuspendHealthCheck();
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
                if (exitRequested) ContinueFullExit();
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
            autoStartApplyFailed = false;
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
            if (exiting || exitRequested || action == null) return;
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
                    PostToUi(new Action(RequestFullExit));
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
                try { state = ReadJsonCached(info.StatePath); } catch { }
                try { control = ReadJsonCached(info.ControlPath); } catch { }
                bool paused = SettingsForm.IsPaused(control);
                bool commandBusy = IsCommandBusy();
                lastCommandBusy = commandBusy;
                string phase = JsonUtil.GetString(state, "phase", "");
                string phaseText;
                if (exitRequested) phaseText = "正在退出，等待正在进行的维护安全结束…";
                else if (!bootstrapDone) phaseText = bootstrapText;
                else if (!bootstrapOk) phaseText = string.IsNullOrEmpty(bootstrapText) ? "后台组件初始化失败" : bootstrapText;
                else if (commandBusy) phaseText = "正在执行命令，请稍候…";
                else if (paused) phaseText = "已手动暂停";
                else
                {
                    string longBlockStatus = BuildLongBlockStatus(state, info);
                    phaseText = string.IsNullOrEmpty(longBlockStatus) ? TranslatePhase(phase, state) : longBlockStatus;
                }
                statusItem.Text = "状态：" + (string.IsNullOrEmpty(phaseText) ? "准备中" : phaseText);
                if (!string.IsNullOrEmpty(suspendHealthDetail)) statusItem.Text = "状态：" + suspendHealthDetail;
                pauseItem.Text = paused ? "恢复自动维护" : "暂停自动维护";
                autoStartItem.Checked = settings.AutoStart;
                autoStartItem.Text = autoStartApplyFailed ? "开机自启（系统未生效，点击重试）" : "开机自启";
                autoStartItem.ToolTipText = autoStartApplyFailed
                    ? "偏好已保存，但系统开机自启未生效或未完全生效；点击重试当前偏好。"
                    : "切换登录后自动启动偏好并应用到系统。";
                bool ready = bootstrapDone && bootstrapOk;
                bool canRunCommand = ready && !commandBusy && !exitRequested;
                checkItem.Enabled = canRunCommand;
                updateItem.Enabled = canRunCommand;
                pauseItem.Enabled = canRunCommand;
                foreach (ToolStripMenuItem item in pauseDurationItems) item.Enabled = canRunCommand;
                autoStartItem.Enabled = canRunCommand && !autoStartBusy;
                exitItem.Enabled = !exitRequested;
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
                if (!string.IsNullOrEmpty(suspendHealthText))
                {
                    SetTrayText("SilentUpdate · " + suspendHealthText);
                    return;
                }
                Dictionary<string, object> state = ReadJsonCached(info.StatePath);
                Dictionary<string, object> control = ReadJsonCached(info.ControlPath);
                bool paused = SettingsForm.IsPaused(control);
                string phase = paused ? "已暂停" : TranslatePhase(JsonUtil.GetString(state, "phase", ""), state);
                if (!paused)
                {
                    LongBlockInfo block = GetLongBlockInfo(state, info);
                    if (block != null) phase = "自动更新已暂停 " + block.DurationText;
                }
                SetTrayText("SilentUpdate · " + phase);
                MaybeNotifyLongBlock(state, info, paused);
            }
            catch
            {
                SetTrayText("SilentUpdate");
            }
        }

        private sealed class LongBlockInfo
        {
            public string ReasonText;
            public string DurationText;
        }

        private static string TranslateReason(string code)
        {
            switch ((code ?? "").Trim().ToLowerInvariant())
            {
                case "user_active": return "检测到用户活动";
                case "idle_probe_failed": return "无法读取空闲时间";
                case "power_probe_failed": return "无法确认电源状态";
                case "on_battery": return "当前使用电池供电";
                case "cpu_probe_failed": return "无法读取 CPU 占用";
                case "cpu_high": return "CPU 占用过高";
                case "memory_probe_failed": return "无法读取可用内存";
                case "low_memory": return "可用内存不足";
                case "disk_probe_failed": return "无法读取磁盘占用";
                case "disk_high": return "磁盘占用过高";
                case "network_unavailable": return "无法连接 winget 更新源";
                case "compute_process": return "检测到计算任务进程";
                case "file_transfer": return "检测到文件复制或传输";
                case "installer_conflict": return "检测到安装或更新冲突";
                case "elevation_required": return "管理员模式未生效";
                case "manual_paused": return "用户手动暂停";
                case "outside_window": return "不在维护时段";
                default: return string.IsNullOrEmpty(code) ? "安全条件未满足" : code;
            }
        }

        private static LongBlockInfo GetLongBlockInfo(Dictionary<string, object> state, RuntimeInfo info)
        {
            if (state == null || state.Count == 0 || info == null) return null;
            string phase = JsonUtil.GetString(state, "phase", "").Trim().ToLowerInvariant();
            if (phase != "blocked" && phase != "waiting_for_idle") return null;
            string sinceText = JsonUtil.GetString(state, "safetyBlockedSinceUtc", "");
            if (string.IsNullOrEmpty(sinceText)) return null;
            DateTimeOffset since;
            if (!DateTimeOffset.TryParse(sinceText, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out since)) return null;
            double totalHours = (DateTimeOffset.UtcNow - since.ToUniversalTime()).TotalHours;
            if (totalHours < 0) return null;
            double threshold = 0;
            object thresholdRaw = JsonUtil.GetAny(state, "deferralThresholdHours", null);
            if (thresholdRaw != null)
            {
                try { threshold = Convert.ToDouble(thresholdRaw, CultureInfo.InvariantCulture); }
                catch { threshold = 0; }
            }
            if (threshold <= 0)
            {
                try
                {
                    Dictionary<string, object> config = JsonUtil.ReadObject(info.ConfigPath);
                    Dictionary<string, object> monitor = JsonUtil.GetDict(config, "monitor");
                    double configured = JsonUtil.GetDouble(monitor, "maxDeferralHours", 72);
                    if (configured > 0) threshold = configured;
                }
                catch { }
            }
            if (threshold <= 0) threshold = 72;
            if (totalHours < threshold) return null;

            List<string> reasons = JsonUtil.GetStringList(state, "lastPauseReasons");
            if (reasons.Count == 0) reasons = JsonUtil.GetStringList(state, "softBlockedReasons");
            List<string> translated = new List<string>();
            foreach (string reason in reasons)
            {
                string text = TranslateReason(reason);
                if (!string.IsNullOrEmpty(text) && !translated.Contains(text)) translated.Add(text);
            }
            string reasonText = translated.Count == 0 ? "安全条件未满足" : string.Join("、", translated.ToArray());
            string durationText;
            if (totalHours >= 24)
            {
                int days = Math.Max(1, (int)Math.Floor(totalHours / 24.0));
                durationText = days + " 天";
            }
            else
            {
                int hours = Math.Max(1, (int)Math.Ceiling(totalHours));
                durationText = hours + " 小时";
            }
            LongBlockInfo result = new LongBlockInfo();
            result.ReasonText = reasonText;
            result.DurationText = durationText;
            return result;
        }

        private static string BuildLongBlockStatus(Dictionary<string, object> state, RuntimeInfo info)
        {
            LongBlockInfo block = GetLongBlockInfo(state, info);
            if (block == null) return null;
            return "自动更新已因 " + block.ReasonText + " 暂停 " + block.DurationText;
        }

        private void MaybeNotifyLongBlock(Dictionary<string, object> state, RuntimeInfo info, bool paused)
        {
            if (!bootstrapDone || !bootstrapOk || paused || exitRequested || notifyIcon == null || !notifyIcon.Visible) return;
            LongBlockInfo block = GetLongBlockInfo(state, info);
            if (block == null) return;
            string today = DateTime.Now.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
            if (lastBlockBalloonDate == today && lastBlockBalloonReason == block.ReasonText) return;
            lastBlockBalloonDate = today;
            lastBlockBalloonReason = block.ReasonText;
            try
            {
                notifyIcon.ShowBalloonTip(8000, "自动更新已暂停",
                    "自动更新已因 " + block.ReasonText + " 暂停 " + block.DurationText + "。\r\n达到兜底阈值后，只要没有安装冲突、电源等硬性条件限制且电脑空闲，会自动执行一次维护；也可以在菜单中打开设置查看详情。",
                    ToolTipIcon.Warning);
            }
            catch { }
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
                case "blocked":
                    {
                        List<string> reasons = JsonUtil.GetStringList(state, "lastPauseReasons");
                        if (reasons.Count > 0) return "安全条件暂停（" + TranslateReason(reasons[0]) + "）";
                        return "安全条件暂停";
                    }
                case "cooldown": return "重试冷却";
                case "interrupted": return "已中断并保存进度";
                case "stopping": return "正在停止";
                case "stopped": return "已停止";
                case "config_error": return "配置错误";
                default: return "准备中";
            }
        }

        private void RequestFullExit()
        {
            if (exiting || exitRequested) return;
            exitRequested = true;
            if (form != null && !form.IsDisposed) form.Enabled = false;
            UpdateMenuState();
            SetTrayText("SilentUpdate · 正在暂停后台维护");
            if (notifyIcon.Visible)
                notifyIcon.ShowBalloonTip(4000, "SilentUpdate 正在暂停后台维护", "后台维护将暂停并退出托盘；重新打开托盘程序会立即恢复，暂停到期后也会自动恢复。已经开始的安装会安全结束。", ToolTipIcon.Info);
            ContinueFullExit();
        }

        [DllImport("user32.dll")]
        private static extern IntPtr GetLastActivePopup(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool IsWindowEnabled(IntPtr hWnd);

        private bool HasActiveDialog()
        {
            try
            {
                SettingsForm target = form;
                if (target == null || target.IsDisposed || !target.Visible || !target.IsHandleCreated) return false;
                IntPtr popup = GetLastActivePopup(target.Handle);
                return popup != IntPtr.Zero && popup != target.Handle && IsWindowEnabled(popup);
            }
            catch
            {
                return false;
            }
        }

        private void ContinueFullExit()
        {
            if (exiting || !bootstrapDone || stoppingBackend) return;
            if (backendStopped)
            {
                if (!autoStartBusy && !IsCommandBusy() && !HasActiveDialog()) ExitApplication();
                return;
            }
            stoppingBackend = true;
            ThreadPool.QueueUserWorkItem(delegate
            {
                CliResult result;
                try { result = backend.SuspendBackend(); }
                catch (Exception ex) { result = new CliResult { ExitCode = 1, Error = ex.Message }; }
                PostToUi(delegate
                {
                    stoppingBackend = false;
                    if (result.Success)
                    {
                        backendStopped = true;
                        ContinueFullExit();
                    }
                    else if (result.ExitCode == 3 && !result.TimedOut)
                    {
                        AppEnvironment.WriteTrayLog("backend still busy; waiting for ongoing maintenance to finish");
                        SetTrayText("SilentUpdate · 等待维护安全结束");
                    }
                    else
                    {
                        exitRequested = false;
                        if (form != null && !form.IsDisposed) form.Enabled = true;
                        UpdateMenuState();
                        UpdateTrayStatus();
                        string detail = string.IsNullOrWhiteSpace(result.Combined) ? "退出码 " + result.ExitCode : result.Combined;
                        AppEnvironment.WriteTrayLog("backend stop failed: " + detail);
                        MessageBox.Show("未能确认后台维护已停止，可以重试。\r\n" + detail,
                            "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    }
                });
            });
        }

        internal sealed class SuspendMarkerInfo
        {
            public bool Exists;
            public bool Suspended;
            public bool Expired;
            public bool NeverExpires;
            public double MaxHours = DefaultSuspendMaxHours;
            public DateTime? SuspendedAtUtc;
            public DateTime? ExpiresAtUtc;
        }

        private sealed class SuspendHealthResult
        {
            public bool Suspended;
            public bool TaskProblem;
            public string TaskProblemText = "";
            public string Signature = "";
            public string ShortText = "";
            public string DetailText = "";
            public string NotifyTitle = "";
            public string NotifyText = "";
        }

        private static DateTime? ParseSuspendUtc(string text)
        {
            if (string.IsNullOrWhiteSpace(text)) return null;
            DateTime parsed;
            if (DateTime.TryParse(text.Trim(), CultureInfo.InvariantCulture,
                DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out parsed))
            {
                return DateTime.SpecifyKind(parsed, DateTimeKind.Utc);
            }
            return null;
        }

        private static double ReadSuspendMaxHours(string rootPath)
        {
            try
            {
                if (string.IsNullOrEmpty(rootPath)) return DefaultSuspendMaxHours;
                string configPath = Path.Combine(rootPath, "config.json");
                if (!File.Exists(configPath)) return DefaultSuspendMaxHours;
                Dictionary<string, object> config = JsonUtil.ReadObject(configPath);
                Dictionary<string, object> monitor = JsonUtil.GetDict(config, "monitor");
                if (monitor == null) return DefaultSuspendMaxHours;
                double value = JsonUtil.GetDouble(monitor, "suspendMaxHours", DefaultSuspendMaxHours);
                if (double.IsNaN(value) || double.IsInfinity(value) || value < 0) return DefaultSuspendMaxHours;
                return value;
            }
            catch { return DefaultSuspendMaxHours; }
        }

        internal static SuspendMarkerInfo ReadSuspendMarker(string rootPath)
        {
            SuspendMarkerInfo info = new SuspendMarkerInfo();
            if (string.IsNullOrEmpty(rootPath)) return info;
            string path = Path.Combine(rootPath, "monitor.suspended");
            if (!File.Exists(path)) return info;
            info.Exists = true;
            DateTime lastWriteUtc = DateTime.UtcNow;
            try { lastWriteUtc = File.GetLastWriteTimeUtc(path); } catch { }
            string text = "";
            try { text = File.ReadAllText(path, Encoding.UTF8); } catch { }
            Dictionary<string, string> values = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (string rawLine in text.Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                string line = rawLine.Trim();
                int idx = line.IndexOf('=');
                if (idx <= 0) continue;
                string key = line.Substring(0, idx).Trim();
                string val = line.Substring(idx + 1).Trim();
                if (key.Length > 0) values[key] = val;
            }
            bool isNew = values.ContainsKey("format") || values.ContainsKey("maxHours") ||
                values.ContainsKey("expiresAtUtc") || values.ContainsKey("suspendedAtUtc");
            double maxHours = ReadSuspendMaxHours(rootPath);
            if (isNew && values.ContainsKey("maxHours"))
            {
                double parsedMax;
                if (double.TryParse(values["maxHours"], NumberStyles.Float, CultureInfo.InvariantCulture, out parsedMax)
                    && !double.IsNaN(parsedMax) && !double.IsInfinity(parsedMax) && parsedMax >= 0)
                {
                    maxHours = parsedMax;
                }
            }
            info.MaxHours = maxHours;
            DateTime at = lastWriteUtc;
            bool never = maxHours <= 0;
            DateTime? expires = null;
            if (isNew)
            {
                DateTime? suspendedAt = null;
                if (values.ContainsKey("suspendedAtUtc")) suspendedAt = ParseSuspendUtc(values["suspendedAtUtc"]);
                if (suspendedAt.HasValue) at = suspendedAt.Value;
                if (values.ContainsKey("expiresAtUtc"))
                {
                    string expText = values["expiresAtUtc"];
                    if (string.Equals(expText, "never", StringComparison.OrdinalIgnoreCase)) never = true;
                    else expires = ParseSuspendUtc(expText);
                }
            }
            info.SuspendedAtUtc = at;
            if (never)
            {
                info.NeverExpires = true;
                info.Suspended = true;
                info.Expired = false;
                return info;
            }
            if (!expires.HasValue) expires = at.AddHours(maxHours);
            info.ExpiresAtUtc = expires;
            info.Suspended = DateTime.UtcNow < expires.Value;
            info.Expired = !info.Suspended;
            return info;
        }

        private static int QueryMonitorTaskHealth(string taskName)
        {
            try
            {
                if (string.IsNullOrEmpty(taskName)) return 0;
                if (taskName.IndexOfAny(new char[] { '*', '?', '[', ']', '\\', '/' }) >= 0) return 0;
                string escaped = taskName.Replace("'", "''");
                string script = "$ErrorActionPreference='Stop'; "
                    + "$name='" + escaped + "'; "
                    + "$t=@(Get-ScheduledTask -TaskName $name -TaskPath '\\' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -eq $name -and $_.TaskPath -eq '\\' }); "
                    + "if ($t.Count -eq 1) { if ([bool]$t[0].Settings.Enabled) { 'ok' } else { 'disabled' } } else { 'absent' }";
                string encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
                string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "System32\\WindowsPowerShell\\v1.0\\powershell.exe");
                CliResult query = ProcessRunner.Run(powershell,
                    "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded, 15000);
                if (query == null || !query.Success) return 0;
                string output = (query.Output ?? "").Trim().ToLowerInvariant();
                if (output == "absent") return 1;
                if (output == "disabled") return 2;
                return 0;
            }
            catch { return 0; }
        }

        private void MaybeScheduleSuspendHealthCheck()
        {
            if (exiting || exitRequested) return;
            DateTime now = DateTime.UtcNow;
            if (now < nextSuspendHealthCheckUtc) return;
            nextSuspendHealthCheckUtc = now.AddSeconds(30);
            if (Interlocked.CompareExchange(ref suspendHealthBusy, 1, 0) != 0) return;
            ThreadPool.QueueUserWorkItem(delegate
            {
                SuspendHealthResult result = null;
                try { result = EvaluateSuspendHealth(); }
                catch { result = null; }
                finally { Interlocked.Exchange(ref suspendHealthBusy, 0); }
                if (result != null) PostToUi(delegate { ApplySuspendHealth(result); });
            });
        }

        private SuspendHealthResult EvaluateSuspendHealth()
        {
            SuspendHealthResult result = new SuspendHealthResult();
            RuntimeInfo info = backend.Runtime;
            if (info == null || !info.Exists || string.IsNullOrEmpty(info.RootPath)) return result;
            SuspendMarkerInfo marker = ReadSuspendMarker(info.RootPath);
            if (!marker.Exists || !marker.Suspended) return result;
            result.Suspended = true;
            int taskHealth = 0;
            bool checkTask = false;
            DateTime now = DateTime.UtcNow;
            lock (healthLock)
            {
                if (now >= nextTaskHealthCheckUtc)
                {
                    nextTaskHealthCheckUtc = now.AddMinutes(5);
                    checkTask = true;
                }
                if (!checkTask) taskHealth = lastTaskHealth;
            }
            if (checkTask)
            {
                taskHealth = QueryMonitorTaskHealth(info.TaskName);
                lock (healthLock) { lastTaskHealth = taskHealth; }
            }
            result.TaskProblem = taskHealth == 1 || taskHealth == 2;
            result.TaskProblemText = taskHealth == 1 ? "计划任务已被删除" : (taskHealth == 2 ? "计划任务已被禁用" : "");
            string expiryText;
            if (marker.NeverExpires) expiryText = "不会自动过期，重新打开托盘可立即恢复";
            else if (marker.ExpiresAtUtc.HasValue)
                expiryText = "将于 " + marker.ExpiresAtUtc.Value.ToLocalTime().ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture) + " 自动恢复，重新打开托盘可立即恢复";
            else expiryText = "重新打开托盘可立即恢复";
            if (result.TaskProblem)
            {
                result.ShortText = "后台维护已暂停（计划任务异常）";
                result.DetailText = "后台维护已暂停；" + result.TaskProblemText + "，到期后可能无法自动恢复，请重新打开托盘或重新启用计划任务";
            }
            else
            {
                result.ShortText = "后台维护已暂停";
                result.DetailText = "后台维护处于暂停状态（" + expiryText + "）";
            }
            string expiryKey = marker.NeverExpires ? "never" : (marker.ExpiresAtUtc.HasValue ? marker.ExpiresAtUtc.Value.Ticks.ToString(CultureInfo.InvariantCulture) : "0");
            result.Signature = (result.TaskProblem ? "task" + taskHealth.ToString(CultureInfo.InvariantCulture) : "suspended") + "|" + expiryKey;
            result.NotifyTitle = result.TaskProblem ? "自动维护已暂停，计划任务异常" : "自动维护已暂停";
            result.NotifyText = result.DetailText + "。";
            return result;
        }

        private void ApplySuspendHealth(SuspendHealthResult result)
        {
            if (exiting) return;
            if (result == null || !result.Suspended)
            {
                if (suspendHealthText.Length > 0 || suspendHealthDetail.Length > 0)
                {
                    suspendHealthText = "";
                    suspendHealthDetail = "";
                    lastSuspendHealthSignature = "";
                    lastSuspendHealthDate = "";
                    AppEnvironment.WriteTrayLog("suspend health: resumed or no longer suspended");
                    UpdateMenuState();
                    UpdateTrayStatus();
                }
                return;
            }
            bool changed = !string.Equals(suspendHealthDetail, result.DetailText, StringComparison.Ordinal);
            suspendHealthText = result.ShortText;
            suspendHealthDetail = result.DetailText;
            if (changed)
            {
                AppEnvironment.WriteTrayLog("suspend health: " + result.DetailText);
                UpdateMenuState();
                UpdateTrayStatus();
            }
            string today = DateTime.Now.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
            if (notifyIcon != null && notifyIcon.Visible)
            {
                if (lastSuspendHealthSignature != result.Signature || lastSuspendHealthDate != today)
                {
                    lastSuspendHealthSignature = result.Signature;
                    lastSuspendHealthDate = today;
                    try { notifyIcon.ShowBalloonTip(8000, result.NotifyTitle, result.NotifyText, ToolTipIcon.Warning); }
                    catch { }
                }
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
