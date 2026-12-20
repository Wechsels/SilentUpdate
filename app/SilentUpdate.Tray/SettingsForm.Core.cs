using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    internal partial class SettingsForm : Form
    {
        private readonly BackendService backend;
        private readonly TrayApplicationContext trayContext;
        private TraySettings traySettings;
        private readonly System.Windows.Forms.Timer refreshTimer;
        private readonly List<Panel> pages = new List<Panel>();
        private readonly List<NavButton> navButtons = new List<NavButton>();
        private readonly string[] pageTitles = new string[] { "概览", "常规与安全设置", "更新策略与重试", "历史与日志", "关于与卸载" };
        private readonly string[] pageSubtitles = new string[] {
            "查看监控状态、安全条件与最近维护结果",
            "控制托盘、开机自启、空闲判定和资源安全阈值",
            "配置 winget 来源、静默安装边界、排除项和重试策略",
            "检查每个软件的处理结果与后台运行日志",
            "版本、运行目录、项目主页和完整卸载"
        };

        private Panel contentHost;
        private Label headerTitle;
        private Label headerSubtitle;
        private Label headerStatusLabel;
        private Panel headerBadge;
        private Panel headerPanel;
        private ProgressBar busyBar;
        private int currentPage = 0;
        private bool allowClose = false;
        private bool userHidden = false;
        private bool initialShownHandled = false;
        private bool actionRunning = false;
        private bool configLoaded = false;
        private string bootstrapMessage = "正在准备后台组件...";
        private bool bootstrapSucceeded = false;

        // Overview
        private CardPanel statusBand;
        private Label statusPhaseLabel;
        private Label statusDetailLabel;
        private Label statIdle;
        private Label statPower;
        private Label statQueue;
        private Label statLastRun;
        private Label overviewSummary;
        private Label overviewActive;
        private Label overviewPaths;
        private Label overviewLogPath;
        private Button overviewCheckButton;
        private Button overviewUpdateButton;
        private Button overviewPauseButton;
        private Button overviewRefreshButton;

        // General / safety
        private ToggleSwitch toggleAutoStart;
        private ToggleSwitch toggleHideTray;
        private NumericUpDown numIdleMinutes;
        private NumericUpDown numIntervalSeconds;
        private NumericUpDown numStartupDelay;
        private CheckBox chkRequireAc;
        private CheckBox chkRequireIdle;
        private CheckBox chkCpuEnabled;
        private CheckBox chkDiskEnabled;
        private CheckBox chkNetworkEnabled;
        private NumericUpDown numCpuThreshold;
        private NumericUpDown numCpuSamples;
        private NumericUpDown numCpuInterval;
        private NumericUpDown numMemMin;
        private NumericUpDown numDiskThreshold;
        private NumericUpDown numDiskSamples;
        private NumericUpDown numDiskInterval;
        private TextBox txtNetworkUrls;
        private TextBox txtComputeNames;
        private TextBox txtTransferNames;
        private TextBox txtConflictNames;
        private Label generalSavedLabel;
        private Button generalSaveButton;
        private Button generalReloadButton;

        // Update policy
        private TextBox txtSources;
        private TextBox txtExcludedSources;
        private TextBox txtAllowedInstallers;
        private TextBox txtExcludeIds;
        private TextBox txtExcludePatterns;
        private TextBox txtSafeCancelIds;
        private CheckBox chkOnlyUserScope;
        private CheckBox chkSkipUnknownScope;
        private CheckBox chkSkipUnsafeInstaller;
        private NumericUpDown numPackageTimeout;
        private NumericUpDown numRetryBase;
        private NumericUpDown numRetryMax;
        private NumericUpDown numRetryAttempts;
        private NumericUpDown numDiscoveryFailure;
        private Label updateSavedLabel;
        private Button updateSaveButton;
        private Button updateReloadButton;

        // History / logs
        private DataGridView historyGrid;
        private TextBox logBox;
        private Label historySummaryLabel;

        // About
        private Label aboutVersionLabel;
        private Label aboutRuntimeLabel;
        private Label aboutTaskLabel;
        private Label aboutExeLabel;

        public SettingsForm(BackendService backendService, TrayApplicationContext context, TraySettings settings)
        {
            backend = backendService;
            trayContext = context;
            traySettings = settings;

            Text = "SilentUpdate";
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(1180, 760);
            MinimumSize = new Size(980, 660);
            BackColor = Theme.Background;
            ForeColor = Theme.Text;
            Font = Theme.Regular(9F);
            AutoScaleMode = AutoScaleMode.Dpi;
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

            BuildShell();
            BuildOverviewPage();
            BuildGeneralPage();
            BuildUpdatePolicyPage();
            BuildHistoryPage();
            BuildAboutPage();
            SelectPage(0);

            refreshTimer = new System.Windows.Forms.Timer();
            refreshTimer.Interval = 2500;
            refreshTimer.Tick += delegate
            {
                if (Visible && !userHidden && !actionRunning) RefreshOverview();
            };
            refreshTimer.Start();

            Shown += delegate
            {
                if (!initialShownHandled)
                {
                    initialShownHandled = true;
                    ReloadAllData(false);
                }
            };
            FormClosing += delegate(object sender, FormClosingEventArgs e)
            {
                if (!allowClose && e.CloseReason == CloseReason.UserClosing)
                {
                    e.Cancel = true;
                    userHidden = true;
                    NativeMethods.HideWindow(Handle);
                }
            };
        }

        public void PrepareForExit()
        {
            allowClose = true;
            refreshTimer.Stop();
        }

        public void RestoreFromTray()
        {
            userHidden = false;
            if (!IsHandleCreated) Show();
            else NativeMethods.ShowWindow(Handle);
            if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
        }

        protected override void WndProc(ref Message m)
        {
            const int WM_CLOSE = 0x0010;
            if (m.Msg == WM_CLOSE && !allowClose)
            {
                userHidden = true;
                NativeMethods.HideWindow(Handle);
                m.Result = IntPtr.Zero;
                return;
            }
            base.WndProc(ref m);
        }

        public int AutomationPageCount
        {
            get { return pages.Count; }
        }

        public string AutomationOverviewPathText
        {
            get { return overviewPaths == null ? "" : overviewPaths.Text; }
        }

        public void ShowPageForAutomation(int index)
        {
            SelectPage(index);
            Application.DoEvents();
        }

        public void ReloadForAutomation()
        {
            ReloadAllData(true);
            Application.DoEvents();
        }

        private void BuildShell()
        {
            Panel sidebar = new Panel();
            sidebar.Dock = DockStyle.Left;
            sidebar.Width = 224;
            sidebar.BackColor = Theme.Sidebar;
            Controls.Add(sidebar);

            Panel divider = new Panel();
            divider.Dock = DockStyle.Right;
            divider.Width = 1;
            divider.BackColor = Theme.Line;
            sidebar.Controls.Add(divider);

            PictureBox brandIcon = new PictureBox();
            brandIcon.Location = new Point(22, 22);
            brandIcon.Size = new Size(30, 30);
            brandIcon.SizeMode = PictureBoxSizeMode.CenterImage;
            brandIcon.BackColor = Color.Transparent;
            try { brandIcon.Image = Icon.ExtractAssociatedIcon(Application.ExecutablePath).ToBitmap(); } catch { }
            sidebar.Controls.Add(brandIcon);

            Label brand = Theme.Label("SilentUpdate", 9F, Theme.Text, true);
            brand.Location = new Point(58, 21);
            sidebar.Controls.Add(brand);
            Label brandSub = Theme.Label("后台维护控制台", 8F, Theme.Muted, false);
            brandSub.Location = new Point(61, 44);
            sidebar.Controls.Add(brandSub);

            Label navCaption = Theme.Label("导航", 8F, Theme.Muted, true);
            navCaption.Location = new Point(28, 100);
            sidebar.Controls.Add(navCaption);

            string[] navText = new string[] { "概览", "常规与安全", "更新策略", "历史与日志", "关于" };
            for (int i = 0; i < navText.Length; i++)
            {
                int pageIndex = i;
                NavButton button = new NavButton(navText[i]);
                button.Location = new Point(12, 128 + i * 46);
                button.Width = 198;
                button.Click += delegate { SelectPage(pageIndex); };
                sidebar.Controls.Add(button);
                navButtons.Add(button);
            }

            Label version = Theme.Label("v" + AppEnvironment.AppVersion + "  ·  用户级", 8F, Theme.Muted, false);
            version.Location = new Point(25, 660);
            version.Anchor = AnchorStyles.Left | AnchorStyles.Bottom;
            sidebar.Controls.Add(version);

            Panel main = new Panel();
            main.Dock = DockStyle.Fill;
            main.BackColor = Theme.Background;
            main.Padding = new Padding(28, 18, 28, 22);
            Controls.Add(main);
            main.BringToFront();

            Panel header = new Panel();
            headerPanel = header;
            header.Dock = DockStyle.Top;
            header.Height = 100;
            header.BackColor = Theme.Background;
            headerTitle = Theme.Label("概览", 16F, Theme.Text, true);
            headerTitle.Location = new Point(0, 10);
            header.Controls.Add(headerTitle);
            headerSubtitle = Theme.Label(pageSubtitles[0], 8.8F, Theme.Muted, false);
            headerSubtitle.Location = new Point(2, 52);
            header.Controls.Add(headerSubtitle);

            headerBadge = new Panel();
            headerBadge.Size = new Size(120, 28);
            headerBadge.BackColor = Theme.AccentSoft;
            headerBadge.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            header.Controls.Add(headerBadge);
            headerStatusLabel = Theme.Label("", 8.5F, Theme.Muted, false);
            headerStatusLabel.AutoSize = false;
            headerStatusLabel.TextAlign = ContentAlignment.MiddleCenter;
            headerStatusLabel.Location = new Point(8, 4);
            headerStatusLabel.Size = new Size(104, 20);
            headerBadge.Controls.Add(headerStatusLabel);

            busyBar = new ProgressBar();
            busyBar.Style = ProgressBarStyle.Marquee;
            busyBar.MarqueeAnimationSpeed = 24;
            busyBar.Size = new Size(104, 4);
            busyBar.Visible = false;
            header.Controls.Add(busyBar);

            header.Resize += delegate
            {
                headerBadge.Location = new Point(Math.Max(0, header.ClientSize.Width - headerBadge.Width - 4), 26);
                busyBar.Location = new Point(Math.Max(0, header.ClientSize.Width - busyBar.Width - 12), 66);
            };

            contentHost = new DoubleBufferedPanel();
            contentHost.Dock = DockStyle.Fill;
            contentHost.BackColor = Theme.Background;
            main.Controls.Add(contentHost);
            main.Controls.Add(header);
        }

        private void SelectPage(int index)
        {
            if (index < 0 || index >= pages.Count) return;
            currentPage = index;
            for (int i = 0; i < pages.Count; i++) pages[i].Visible = (i == index);
            for (int i = 0; i < navButtons.Count; i++) navButtons[i].Selected = (i == index);
            headerTitle.Text = pageTitles[index];
            headerSubtitle.Text = pageSubtitles[index];

            if (index == 0) RefreshOverview();
            else if (index == 3)
            {
                RefreshHistory();
                RefreshLogs();
            }
            else if (index == 4) RefreshAbout();
        }

        public void OnBootstrapCompleted(bool success, string message)
        {
            bootstrapSucceeded = success;
            bootstrapMessage = message;
            if (InvokeRequired)
            {
                BeginInvoke(new Action(delegate { OnBootstrapCompleted(success, message); }));
                return;
            }
            ReloadAllData(true);
        }

        private void ReloadAllData(bool fromBootstrap)
        {
            RuntimeInfo info = backend.LocateRuntime();
            if (info.Exists)
            {
                LoadTraySettingsIntoEditors();
                LoadConfigIntoEditors();
                RefreshOverview();
                RefreshHistory();
                RefreshLogs();
                RefreshAbout();
                if (!fromBootstrap) SetHeaderStatus("已重新载入", false);
            }
            else
            {
                SetHeaderStatus(bootstrapMessage, true);
            }
        }

        private void SetHeaderStatus(string text, bool busy)
        {
            if (InvokeRequired)
            {
                BeginInvoke(new Action(delegate { SetHeaderStatus(text, busy); }));
                return;
            }
            headerStatusLabel.Text = text ?? "";
            int width = Math.Max(112, TextRenderer.MeasureText(headerStatusLabel.Text, headerStatusLabel.Font).Width + 22);
            headerBadge.Width = width;
            headerStatusLabel.Width = width - 16;
            headerBadge.Visible = !string.IsNullOrWhiteSpace(headerStatusLabel.Text);
            headerBadge.Location = new Point(Math.Max(0, headerPanel.ClientSize.Width - headerBadge.Width - 4), 26);
            busyBar.Location = new Point(Math.Max(0, headerPanel.ClientSize.Width - busyBar.Width - 12), 66);
            busyBar.Visible = busy;
            Cursor = busy ? Cursors.AppStarting : Cursors.Default;
        }

        private void SetActionButtonsEnabled(bool enabled)
        {
            overviewCheckButton.Enabled = enabled;
            overviewUpdateButton.Enabled = enabled;
            overviewPauseButton.Enabled = enabled;
            overviewRefreshButton.Enabled = enabled;
            generalSaveButton.Enabled = enabled;
            updateSaveButton.Enabled = enabled;
        }

        private void RefreshOverview()
        {
            RuntimeInfo info = backend.Runtime;
            if (!info.Exists)
            {
                statusPhaseLabel.Text = bootstrapSucceeded ? "后台组件未就绪" : "正在准备后台组件";
                statusDetailLabel.Text = bootstrapMessage;
                statIdle.Text = "—";
                statPower.Text = AppEnvironment.IsOnAcPower() ? "已接通 AC" : "电池供电";
                statQueue.Text = "—";
                statLastRun.Text = "—";
                overviewSummary.Text = bootstrapMessage;
                overviewActive.Text = "正在安装：无";
                overviewPaths.Text = "运行目录：" + info.RootPath;
                overviewUpdateButton.Enabled = false;
                overviewCheckButton.Enabled = false;
                overviewPauseButton.Enabled = false;
                return;
            }

            Dictionary<string, object> state = SafeRead(info.StatePath);
            Dictionary<string, object> control = SafeRead(info.ControlPath);
            Dictionary<string, object> config = SafeRead(info.ConfigPath);
            Dictionary<string, object> monitorConfig = JsonUtil.GetDict(config, "monitor");
            string phase = JsonUtil.GetString(state, "phase", "starting");
            bool manualPaused = JsonUtil.GetBool(control, "manualPaused", false);
            string phaseText = manualPaused ? "已手动暂停" : TranslatePhase(phase);

            double? idle = NativeMethods.GetIdleSeconds();
            double idleThreshold = JsonUtil.GetDouble(monitorConfig, "idleThresholdMinutes", 30) * 60.0;
            string idleText = idle.HasValue ? FormatDuration((int)idle.Value) : "未知";
            string powerText = AppEnvironment.IsOnAcPower() ? "已接通 AC" : "电池供电";

            int queueCount = CountList(state, "queue");
            Dictionary<string, object> lastMaintenance = JsonUtil.GetDict(state, "lastMaintenance");
            string outcome = JsonUtil.GetString(lastMaintenance, "outcome", "");
            string lastRun = lastMaintenance == null ? "尚未执行" : TranslateOutcome(outcome);

            statusPhaseLabel.Text = phaseText;
            string detail = manualPaused
                ? "自动维护已暂停，后台监控仍在运行"
                : (idle.HasValue && idle.Value >= idleThreshold
                    ? "空闲阈值已满足，等待其他安全条件"
                    : "检测到键鼠活动，达到阈值后再评估");
            statusDetailLabel.Text = detail;
            statIdle.Text = idle.HasValue ? FormatDurationShort((int)idle.Value) : "未知";
            statPower.Text = powerText;
            statQueue.Text = queueCount.ToString(CultureInfo.InvariantCulture) + " 项";
            statLastRun.Text = lastRun;
            overviewPauseButton.Text = manualPaused ? "恢复" : "暂停";
            overviewPauseButton.Enabled = !actionRunning;
            overviewCheckButton.Enabled = !actionRunning;
            overviewUpdateButton.Enabled = !actionRunning;
            overviewRefreshButton.Enabled = !actionRunning;

            Color bandColor = manualPaused ? Theme.WarnSoft : Theme.AccentSoft;
            Color labelColor = manualPaused ? Theme.Warn : Theme.AccentDark;
            if (phase == "blocked" || phase == "interrupted") { bandColor = Theme.WarnSoft; labelColor = Theme.Warn; }
            statusBand.BackColor = bandColor;
            statusPhaseLabel.ForeColor = labelColor;

            string activeText = "正在安装：无";
            Dictionary<string, object> active = state.ContainsKey("activePackage") ? state["activePackage"] as Dictionary<string, object> : null;
            if (active != null)
            {
                activeText = "正在安装：" + JsonUtil.GetString(active, "name", "") + "（" + JsonUtil.GetString(active, "id", "") + "）";
            }
            Dictionary<string, object> orphan = state.ContainsKey("orphanProcess") ? state["orphanProcess"] as Dictionary<string, object> : null;
            if (orphan != null)
            {
                activeText += "  ·  等待超时进程自然结束 PID " + JsonUtil.GetString(orphan, "processId", "?");
            }
            overviewActive.Text = activeText;

            if (lastMaintenance != null)
            {
                overviewSummary.Text = "上次维护：" + TranslateOutcome(outcome)
                    + "  ·  处理 " + JsonUtil.GetInt(lastMaintenance, "processed", 0)
                    + "  ·  成功 " + JsonUtil.GetInt(lastMaintenance, "succeeded", 0)
                    + "  ·  失败 " + JsonUtil.GetInt(lastMaintenance, "failed", 0)
                    + "  ·  剩余 " + JsonUtil.GetInt(lastMaintenance, "pending", queueCount);
            }
            else
            {
                overviewSummary.Text = "上次维护：尚未执行。首次自动维护会在空闲和所有安全条件满足后运行。";
            }
            overviewPaths.Text = "运行目录： " + info.RootPath;
            overviewLogPath.Text = "日志：" + Path.Combine(info.LogsPath, "silentupdate.log");
        }

        public void TriggerCheck()
        {
            RunAction("check", 240, "正在检查可更新软件", true);
        }

        public void TriggerUpdate()
        {
            RunAction("update", 900, "正在执行手动维护", true);
        }

        public void TriggerPauseToggle()
        {
            Dictionary<string, object> control = SafeRead(backend.Runtime.ControlPath);
            bool paused = JsonUtil.GetBool(control, "manualPaused", false);
            RunAction(paused ? "resume" : "pause", 40, paused ? "正在恢复自动维护" : "正在暂停自动维护", false);
        }

        private void RunAction(string command, int timeoutSeconds, string busyText, bool showOutput)
        {
            if (actionRunning) return;
            if (!backend.Runtime.Exists)
            {
                MessageBox.Show(this, bootstrapMessage, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            actionRunning = true;
            SetActionButtonsEnabled(false);
            SetHeaderStatus(busyText, true);
            backend.RunCliAsync(command, timeoutSeconds, delegate(CliResult result)
            {
                try
                {
                    BeginInvoke(new Action(delegate
                    {
                        actionRunning = false;
                        SetActionButtonsEnabled(true);
                        SetHeaderStatus(result.Success ? "操作完成" : "操作未完成", false);
                        ReloadAfterAction();
                        if (showOutput)
                        {
                            ShowOutputDialog("检查结果", result.Combined, result.Success);
                        }
                        else if (!result.Success)
                        {
                            MessageBox.Show(this, string.IsNullOrEmpty(result.Combined) ? "操作失败，退出码 " + result.ExitCode : result.Combined, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                        }
                    }));
                }
                catch { }
            });
        }

        private void ReloadAfterAction()
        {
            RefreshOverview();
            RefreshHistory();
            RefreshLogs();
            if (currentPage == 4) RefreshAbout();
        }

        private void ShowOutputDialog(string title, string output, bool success)
        {
            using (Form dialog = new Form())
            {
                dialog.Text = title + " - SilentUpdate";
                dialog.StartPosition = FormStartPosition.CenterParent;
                dialog.ClientSize = new Size(760, 480);
                dialog.MinimumSize = new Size(640, 400);
                dialog.BackColor = Theme.Background;
                dialog.Font = Theme.Regular(9.5F);
                dialog.ShowIcon = false;
                dialog.MaximizeBox = false;

                Label heading = Theme.Label(success ? "操作已完成" : "操作未完成", 14F, success ? Theme.Success : Theme.Warn, true);
                heading.Location = new Point(22, 18);
                dialog.Controls.Add(heading);

                TextBox text = new TextBox();
                text.Multiline = true;
                text.ReadOnly = true;
                text.ScrollBars = ScrollBars.Both;
                text.WordWrap = true;
                text.Font = new Font("Consolas", 9.2F);
                text.BackColor = Theme.Surface;
                text.ForeColor = Theme.Text;
                text.Text = string.IsNullOrWhiteSpace(output) ? "命令已完成，没有返回文本。" : output.Replace("\r\n", "\n").Replace("\n", Environment.NewLine);
                text.Location = new Point(22, 56);
                text.Size = new Size(716, 356);
                text.Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right;
                dialog.Controls.Add(text);

                Button close = Theme.Button("关闭", true);
                close.Location = new Point(646, 426);
                close.Anchor = AnchorStyles.Bottom | AnchorStyles.Right;
                close.Click += delegate { dialog.Close(); };
                dialog.Controls.Add(close);
                dialog.AcceptButton = close;
                dialog.CancelButton = close;
                if (Visible) dialog.ShowDialog(this); else dialog.ShowDialog();
            }
        }

        private static Dictionary<string, object> SafeRead(string path)
        {
            try { return JsonUtil.ReadObject(path); }
            catch { return new Dictionary<string, object>(); }
        }

        private static int CountList(Dictionary<string, object> dict, string key)
        {
            if (dict == null || !dict.ContainsKey(key) || dict[key] == null) return 0;
            object[] array = dict[key] as object[];
            if (array != null) return array.Length;
            System.Collections.IEnumerable enumerable = dict[key] as System.Collections.IEnumerable;
            if (enumerable == null || dict[key] is string) return 0;
            int count = 0;
            foreach (object item in enumerable) count++;
            return count;
        }

        private static string FormatDuration(int seconds)
        {
            if (seconds < 0) seconds = 0;
            if (seconds < 60) return seconds + " 秒";
            if (seconds < 3600) return (seconds / 60) + " 分 " + (seconds % 60) + " 秒";
            return (seconds / 3600) + " 小时 " + ((seconds % 3600) / 60) + " 分钟";
        }

        private static string FormatDurationShort(int seconds)
        {
            if (seconds < 60) return seconds + " 秒";
            if (seconds < 3600) return (seconds / 60) + " 分钟";
            return (seconds / 3600) + " 小时";
        }

        private static string FormatTime(object value)
        {
            if (value == null) return "无";
            try
            {
                DateTime time;
                if (value is DateTime) time = ((DateTime)value).ToLocalTime();
                else if (DateTime.TryParse(Convert.ToString(value, CultureInfo.InvariantCulture), CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out time)) time = time.ToLocalTime();
                else return Convert.ToString(value, CultureInfo.InvariantCulture);
                return time.ToString("yyyy-MM-dd HH:mm:ss");
            }
            catch { return Convert.ToString(value, CultureInfo.InvariantCulture); }
        }

        private static string TranslatePhase(string phase)
        {
            switch (phase)
            {
                case "starting": return "正在启动";
                case "waiting_for_idle": return "等待用户空闲";
                case "idle": return "空闲，等待维护窗口";
                case "maintaining": return "正在维护";
                case "paused": return "已暂停";
                case "blocked": return "因安全条件暂停";
                case "cooldown": return "重试冷却中";
                case "interrupted": return "已中断并保存进度";
                case "stopping": return "正在停止";
                case "stopped": return "已停止";
                case "config_error": return "配置错误";
                default: return string.IsNullOrEmpty(phase) ? "未知" : phase;
            }
        }

        private static string TranslateOutcome(string outcome)
        {
            switch (outcome)
            {
                case "completed": return "全部成功";
                case "partial_success": return "部分成功";
                case "interrupted": return "已中断并保存进度";
                case "blocked": return "安全检查未通过";
                case "busy": return "已有维护在运行";
                case "paused": return "已暂停";
                case "no_work": return "无需维护";
                case "no_updates": return "没有可自动更新的软件";
                case "discovery_failed": return "检查更新失败";
                default: return string.IsNullOrEmpty(outcome) ? "未知" : outcome;
            }
        }
    }
}
