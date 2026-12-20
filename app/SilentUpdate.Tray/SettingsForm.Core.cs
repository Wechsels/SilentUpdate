using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Windows.Forms;
using Data = System.Collections.Generic.Dictionary<string, object>;

namespace SilentUpdateTray
{
    internal partial class SettingsForm : Form
    {
        private readonly BackendService backend;
        private readonly TrayApplicationContext trayContext;
        private TraySettings traySettings;
        private readonly Timer refresh = new Timer { Interval = 2500 };
        private readonly ToolTip tips = new ToolTip { AutoPopDelay = 15000 };
        private readonly List<Canvas> pages = new List<Canvas>();
        private readonly List<CommandButton> nav = new List<CommandButton>();
        private readonly List<Button> actions = new List<Button>();
        private readonly string[] titles = { "维护概览", "更新队列", "历史与日志", "运行计划", "安全条件", "更新策略", "关于" };
        private readonly string[] icons = { "overview", "queue", "history", "plan", "shield", "policy", "about" };
        private Label title, status, phase, detail, lastRun;
        private readonly Label[] values = new Label[4];
        private CommandButton pause;
        private ProgressBar progress;
        private bool allowClose, busy, ready, bootstrapFailed;
        private int current;
        private string bootstrapMessage = "正在准备后台组件…";
        private Data messages = new Data();
        private static int P(double value) { return Theme.P(value); }

        public SettingsForm(BackendService service, TrayApplicationContext context, TraySettings settings, int testDpi = 0)
        {
            backend = service;
            trayContext = context;
            traySettings = settings;
            AutoScaleMode = AutoScaleMode.None;
            var area = Screen.PrimaryScreen.WorkingArea;
            using (var graphics = Graphics.FromHwnd(IntPtr.Zero))
                Theme.Scale = Math.Max(.85f, Math.Min((testDpi > 0 ? testDpi : graphics.DpiX) / 96f,
                    Math.Min((area.Width - 40) / 912f, (area.Height - 95) / 580f)));
            Text = "SilentUpdate";
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(Math.Min(P(1080), area.Width - 40), Math.Min(P(704), area.Height - 95));
            MinimumSize = SizeFromClientSize(new Size(P(912), P(560)));
            Font = Theme.Face(14);
            ForeColor = Theme.Ink;
            BackColor = Color.White;
            Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            KeyPreview = true;
            SuspendLayout();
            BuildShell();
            BuildOverview();
            BuildQueue();
            BuildHistory();
            BuildEditors();
            BuildAbout();
            ResumeLayout(true);
            MountPages();
            SelectPage(0);
            refresh.Tick += delegate { if (Visible) ReadStatus(); };
            VisibleChanged += delegate { refresh.Enabled = Visible && !allowClose; };
            FormClosing += delegate(object sender, FormClosingEventArgs e)
            {
                // WM_CLOSE sent directly (e.g. Process.CloseMainWindow) is TaskManagerClosing.
                if (!allowClose && (e.CloseReason == CloseReason.UserClosing || e.CloseReason == CloseReason.TaskManagerClosing))
                {
                    e.Cancel = true;
                    Hide();
                }
            };
            FormClosed += delegate { refresh.Dispose(); tips.Dispose(); };
        }

        private static T Place<T>(Control host, T child, int x, int y, int width, int height,
                                  AnchorStyles anchor = AnchorStyles.Left | AnchorStyles.Top) where T : Control
        {
            child.SetBounds(P(x), P(y), P(width), P(height));
            host.Controls.Add(child);
            child.Anchor = anchor;
            return child;
        }

        private const AnchorStyles Stretch = AnchorStyles.Left | AnchorStyles.Top | AnchorStyles.Right;
        private const AnchorStyles RightTop = AnchorStyles.Right | AnchorStyles.Top;
        private const AnchorStyles Fill = Stretch | AnchorStyles.Bottom;

        private CommandButton ActionButton(Control host, string text, string kind, string glyph, Action action,
                                           int x, int y, int w, int h, AnchorStyles anchor = AnchorStyles.Left | AnchorStyles.Top)
        {
            var button = Place(host, new CommandButton(text, kind, glyph, action), x, y, w, h, anchor);
            actions.Add(button);
            return button;
        }

        private void BuildShell()
        {
            var rail = Place(this, new Canvas { BackColor = Theme.Rail }, 0, 0, 192, 704);
            rail.Height = ClientSize.Height;
            rail.Anchor |= AnchorStyles.Bottom;
            rail.Paint += delegate(object sender, PaintEventArgs e)
            {
                Brand.Draw(e.Graphics, P(22), P(27), P(32));
                using (var p = new Pen(Theme.Line))
                {
                    e.Graphics.DrawLine(p, rail.Width - 1, 0, rail.Width - 1, rail.Height);
                    e.Graphics.DrawLine(p, P(23), P(254), P(168), P(254));
                }
            };
            Place(rail, Theme.Label("SilentUpdate", 17, Theme.Ink, true), 60, 23, 131, 40);
            for (int i = 0; i < titles.Length; i++)
            {
                int n = i;
                var item = Place(rail, new CommandButton(titles[i], "nav", icons[i], delegate { SelectPage(n); }),
                    13, 94 + 48 * i + (i >= 3 ? 35 : 0), 166, 42);
                if (i == 6)
                {
                    item.Top = rail.Height - P(92);
                    item.Anchor = AnchorStyles.Left | AnchorStyles.Bottom;
                }
                nav.Add(item);
            }
            var version = Place(rail, Theme.Label("v" + AppEnvironment.AppVersion + "   ·   当前用户", 12, Theme.Muted), 28, 0, 152, 24);
            version.Top = rail.Height - P(44);
            version.Anchor = AnchorStyles.Left | AnchorStyles.Bottom;
            title = Place(this, Theme.Label("", 24, Theme.Ink, true), 222, 19, 230, 48);
            status = Place(this, Theme.Label("", 13, Theme.Muted), 456, 27, 220, 32);
            status.TextAlign = ContentAlignment.MiddleRight;
            status.Width = ClientSize.Width - status.Left - P(85);
            status.Anchor = Stretch;
            var reload = Place(this, new CommandButton("", "outline", "refresh", RefreshCurrent), 0, 26, 36, 34);
            reload.Left = ClientSize.Width - P(68);
            reload.Anchor = RightTop;
            reload.AccessibleName = "刷新";
            tips.SetToolTip(reload, "刷新运行状态  (F5)");
            progress = Place(this, new ProgressBar { Style = ProgressBarStyle.Marquee, Visible = false }, 224, 72, 824, 3, Stretch);
            progress.Width = ClientSize.Width - progress.Left - P(32);
            foreach (var name in titles)
            {
                var page = new Canvas { Visible = false, AccessibleName = name };
                // Build each page on a single reference canvas before applying the actual window size.
                page.Size = new Size(P(824), P(598));
                pages.Add(page);
            }
        }

        private void MountPages()
        {
            foreach (var page in pages)
            {
                page.Location = new Point(P(224), P(82));
                Controls.Add(page);
                page.Size = new Size(ClientSize.Width - P(256), ClientSize.Height - P(106));
                page.Anchor = Fill;
            }
        }

        private void SelectPage(int index)
        {
            current = index;
            for (int i = 0; i < pages.Count; i++)
            {
                nav[i].Selected = i == index;
                nav[i].Invalidate();
                pages[i].Visible = i == index;
            }
            title.Text = titles[index];
            RefreshCurrent();
        }

        protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
        {
            if (keyData == Keys.F5) { RefreshCurrent(); return true; }
            if (keyData == (Keys.Control | Keys.S) && current >= 3 && current <= 5) { SaveSettings(); return true; }
            if (keyData == (Keys.Control | Keys.Tab)) { SelectPage((current + 1) % pages.Count); return true; }
            return base.ProcessCmdKey(ref msg, keyData);
        }

        public void PrepareForExit() { allowClose = true; refresh.Stop(); }
        public void RestoreFromTray()
        {
            if (!Visible) Show();
            if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
            RefreshCurrent();
        }

        public void OnBootstrapCompleted(bool success, string message)
        {
            ready = success && backend.Runtime.Exists;
            bootstrapFailed = !success;
            bootstrapMessage = message;
            if (ready)
            {
                messages = Read(Path.Combine(backend.Runtime.RootPath, "resources", "messages.json"));
                LoadEditors();
            }
            RefreshCurrent();
        }

        private void RefreshCurrent()
        {
            ReadStatus();
            if (current == 2) RefreshHistory();
            if (current == 2) RefreshLogs();
            if (current == 6) RefreshAbout();
        }

        private void BuildOverview()
        {
            var page = pages[0];
            var sky = Place(page, new NightSky(), 0, 0, 824, 194, Stretch);
            phase = Place(sky, Theme.Label("", 28, Color.White, true), 26, 24, 530, 46, Stretch);
            detail = Place(sky, Theme.Label("", 14, Color.FromArgb(228, 238, 255)), 28, 71, 533, 29, Stretch);
            ActionButton(sky, "检查更新", "white", "search", TriggerCheck, 30, 125, 119, 39);
            ActionButton(sky, "立即维护", "glass", "play", TriggerUpdate, 160, 125, 117, 39);
            pause = ActionButton(sky, "暂停", "glass", "pause", PauseMenu, 288, 125, 94, 39);
            string[] labels = { "已空闲", "电源", "维护时段", "队列" };
            string[] symbols = { "clock", "power", "plan", "queue" };
            var strip = Place(page, new Canvas(), 0, 207, 824, 101, Stretch);
            for (int i = 0; i < 4; i++)
            {
                var cell = Place(strip, new Canvas(), i * 206, 0, 206, 100);
                int n = i;
                cell.Paint += delegate(object sender, PaintEventArgs e)
                {
                    if (n > 0) using (var pen = new Pen(Theme.Line)) e.Graphics.DrawLine(pen, 0, P(26), 0, P(73));
                    Theme.Glyph(e.Graphics, symbols[n], Theme.Muted, P(17), P(23), P(17));
                };
                Place(cell, Theme.Label(labels[i], 13, Theme.Muted), 38, 18, 115, 27);
                values[i] = Place(cell, Theme.Label("—", 17, Theme.Ink, true), 15, 44, 187, 34, Stretch);
            }
            strip.Resize += delegate
            {
                for (int i = 0; i < strip.Controls.Count; i++)
                    strip.Controls[i].SetBounds(i * strip.Width / 4, 0, strip.Width / 4, strip.Height);
            };
            strip.Paint += delegate(object sender, PaintEventArgs e)
            {
                using (var pen = new Pen(Theme.Line)) e.Graphics.DrawLine(pen, 0, strip.Height - 1, strip.Width, strip.Height - 1);
            };
            Place(page, Theme.Label("最近更新", 18, Theme.Ink, true), 0, 324, 100, 37);
            lastRun = Place(page, Theme.Label("", 13, Theme.Muted), 102, 325, 600, 37, Stretch);
            Place(page, new CommandButton("查看全部", "link", "history", delegate { SelectPage(2); }), 719, 326, 105, 34, RightTop);
            recent = MakeGrid(page, 372, 226, new[] { "软件", "版本变化", "结果", "时间" }, 32, 32, 15, 21);
        }

        private static Data Read(string path)
        {
            try { return JsonUtil.ReadObject(path); }
            catch { return new Data(); }
        }

        internal static bool IsPaused(Data control)
        {
            DateTime until;
            return JsonUtil.GetBool(control, "manualPaused", false) &&
                (!DateTime.TryParse(JsonUtil.GetString(control, "pauseUntilUtc", ""), CultureInfo.InvariantCulture,
                    DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out until) || until > DateTime.UtcNow);
        }

        private static bool TryTime(string text, out DateTime value)
        {
            if (!DateTime.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out value)) return false;
            value = value.ToLocalTime();
            return true;
        }

        private static string LocalTime(Data data, string key)
        {
            DateTime time;
            return TryTime(JsonUtil.GetString(data, key, ""), out time) ? time.ToString("MM-dd  HH:mm") : "—";
        }

        private void ReadStatus()
        {
            var info = backend.Runtime;
            var state = Read(info.StatePath);
            var control = Read(info.ControlPath);
            var config = Read(info.ConfigPath);
            var monitor = JsonUtil.GetDict(state, "monitor");
            var maintenance = JsonUtil.GetDict(state, "lastMaintenance");
            var window = JsonUtil.GetDict(JsonUtil.GetDict(config, "schedule"), "window");
            var active = JsonUtil.GetDict(state, "activePackage");
            var orphan = JsonUtil.GetDict(state, "orphanProcess");
            var reasons = JsonUtil.GetStringList(state, "lastPauseReasons");
            bool paused = IsPaused(control);
            bool running = JsonUtil.GetBool(monitor, "running", false);
            string stage = JsonUtil.GetString(state, "phase", "starting");
            string heading = JsonUtil.GetString(messages, "phase." + stage, "准备中");
            string text = string.Join("；", reasons.Select(r => JsonUtil.GetString(messages, "reason." + r, r)));
            double threshold = JsonUtil.GetDouble(JsonUtil.GetDict(config, "monitor"), "idleThresholdMinutes", 30);
            bool limited = JsonUtil.GetBool(window, "enabled", false);
            string schedule = limited ? JsonUtil.GetString(window, "start", "") + " – " + JsonUtil.GetString(window, "end", "") : "全天";
            if (stage == "waiting_for_idle" && !reasons.Contains("idle_probe_failed"))
            {
                heading = "等待电脑空闲";
                text = "连续空闲 " + threshold + " 分钟后检查安全条件，满足时自动更新。";
            }
            else if (reasons.Contains("outside_window")) { heading = "等待维护时段"; text = "仅在所选日期的 " + schedule + " 启动自动维护。"; }
            else if (stage == "idle") { heading = "等待下一次维护"; text = "当前没有到期的更新任务。"; }
            else if (stage == "maintaining") text = "正在评估更新，安装期间不会强制结束进程。";
            else if (stage == "config_error") text = "请在“关于”中打开配置文件，修正后重新载入。";
            if (!running && stage != "maintaining" && stage != "config_error")
            {
                heading = "后台监控未运行";
                text = "请检查登录自启和计划任务的运行状态。";
            }
            if (paused)
            {
                heading = "自动维护已暂停";
                string until = LocalTime(control, "pauseUntilUtc");
                text = until == "—" ? "手动恢复前，后台不会启动新的更新。" : "将在 " + until + " 自动恢复。";
            }
            if (active != null) { heading = "正在安装更新"; text = JsonUtil.GetString(active, "name", "") + "   " + JsonUtil.GetString(active, "toVersion", ""); }
            if (orphan != null) { heading = "等待安装程序退出"; text = JsonUtil.GetString(orphan, "packageId", "") + " 已超时，后续更新暂缓。"; }
            if (!ready) { heading = bootstrapFailed ? "后台启动失败" : "正在启动"; text = bootstrapMessage; }
            if (ready && running && stage == "paused" && !paused && reasons.Contains("manual_paused"))
                { heading = "等待重新评估"; text = "自动维护已恢复，下次检查时重新评估。"; }
            if (!busy)
            {
                status.Text = !ready ? heading : paused ? "自动维护已暂停" : running ? "后台监控中" : "监控未运行";
                status.ForeColor = ready && running && !paused ? Theme.Green : Theme.Muted;
                foreach (var button in actions) button.Enabled = ready;
            }
            phase.Text = heading;
            detail.Text = text;
            pause.Text = paused ? "恢复" : "暂停";
            pause.Glyph = paused ? "play" : "pause";
            double? idle = NativeMethods.GetIdleSeconds();
            values[0].Text = !idle.HasValue ? "未知" : idle < 60 ? (int)idle.Value + " 秒" :
                idle < 3600 ? (int)idle.Value / 60 + " 分钟" : (int)idle.Value / 3600 + " 小时 " + (int)idle.Value / 60 % 60 + " 分";
            var power = SystemInformation.PowerStatus.PowerLineStatus;
            values[1].Text = power == PowerLineStatus.Online ? "已接通电源" : power == PowerLineStatus.Offline ? "电池供电" : "未知";
            values[2].Text = schedule;
            var queue = Items(state, "queue").ToList();
            values[3].Text = queue.Count + " 项待处理";
            lastRun.Text = maintenance == null ? "" : "上次维护   " + JsonUtil.GetInt(maintenance, "succeeded", 0)
                + " 成功  ·  " + JsonUtil.GetInt(maintenance, "failed", 0) + " 失败  ·  " + LocalTime(maintenance, "endedAtUtc");
            if (current == 1 && !showPreview) ShowQueue(queue);
            if ((current == 0 || current == 2) && File.GetLastWriteTimeUtc(info.HistoryPath) != historyStamp) RefreshHistory();
        }

        private void PauseMenu()
        {
            if (IsPaused(Read(backend.Runtime.ControlPath))) { TriggerPauseToggle(); return; }
            var menu = new ContextMenuStrip { Font = Theme.Face(14) };
            menu.Items.Add("暂停 1 小时", null, delegate { PauseFor(60); });
            menu.Items.Add("暂停 4 小时", null, delegate { PauseFor(240); });
            menu.Items.Add("暂停 24 小时", null, delegate { PauseFor(1440); });
            menu.Items.Add("暂停至手动恢复", null, delegate { PauseFor(0); });
            menu.Closed += delegate { menu.Dispose(); };
            menu.Show(pause, 0, pause.Height);
        }

        public void TriggerPauseToggle()
        {
            if (IsPaused(Read(backend.Runtime.ControlPath))) RunCommand("resume", "正在恢复自动维护…", 40);
            else PauseFor(0);
        }
        public void PauseFor(int minutes) { RunCommand(minutes > 0 ? "pause --minutes " + minutes : "pause", "正在暂停自动维护…", 40); }
        public void TriggerCheck() { RunCommand("check --json", "正在检查更新…", 600); }
        public void TriggerUpdate()
        {
            if (!ready || busy) return;
            if (MessageBox.Show(this, "手动维护将跳过空闲等待、暂停和维护时段，仍会检查电源与资源。将按已保存的策略处理队列或执行到期的发现。继续吗？",
                "立即维护", MessageBoxButtons.OKCancel, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) == DialogResult.OK)
                RunCommand("update", "正在执行手动维护…", 86400);
        }

        private void SetBusy(bool value, string text)
        {
            busy = value;
            foreach (var button in actions) button.Enabled = !busy && ready;
            progress.Visible = busy;
            status.Text = text;
            status.ForeColor = Theme.Blue;
        }

        private void RunCommand(string command, string text, int timeout)
        {
            if (!ready || busy) return;
            SetBusy(true, text);
            backend.RunCliAsync(command, timeout, delegate(CliResult result)
            {
                trayContext.PostToUi(delegate
                {
                    SetBusy(false, "");
                    RefreshCurrent();
                    try
                    {
                        if (result.TimedOut) throw new TimeoutException("等待命令超时。请在历史与日志中确认进度；正在运行的进程会继续。");
                        if (command == "check --json")
                        {
                            var plan = JsonUtil.ParseObject(result.Output);
                            if (!result.Success || !JsonUtil.GetBool(plan, "DiscoverySucceeded", false))
                                throw new Exception(JsonUtil.GetString(plan, "DiscoveryErrorText", result.Combined));
                            ShowPreview(plan);
                        }
                        else if (!result.Success || command == "update")
                            MessageBox.Show(this, result.Combined, "SilentUpdate", MessageBoxButtons.OK,
                                result.Success ? MessageBoxIcon.Information : MessageBoxIcon.Warning);
                    }
                    catch (Exception ex) { Warn(ex.Message + (result.Error.Length == 0 ? "" : Environment.NewLine + result.Error)); }
                });
            });
        }

        private void Warn(string text) { MessageBox.Show(this, text, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
        public int AutomationPageCount { get { return pages.Count; } }
        public string AutomationOverviewPathText { get { return backend.Runtime.RootPath; } }
        public void ShowPageForAutomation(int index) { SelectPage(index); Application.DoEvents(); }
        public void ReloadForAutomation() { OnBootstrapCompleted(true, ""); Application.DoEvents(); }
    }
}
