using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    internal partial class SettingsForm
    {
        private TableLayoutPanel NewResponsiveRoot()
        {
            DoubleBufferedPanel page = new DoubleBufferedPanel();
            page.Dock = DockStyle.Fill;
            page.AutoScroll = true;
            page.BackColor = Theme.Background;
            page.Padding = new Padding(0, 0, 4, 8);
            pages.Add(page);
            contentHost.Controls.Add(page);

            TableLayoutPanel root = new TableLayoutPanel();
            root.Dock = DockStyle.Top;
            root.AutoSize = true;
            root.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            root.ColumnCount = 1;
            root.RowCount = 0;
            root.BackColor = Theme.Background;
            root.Margin = new Padding(0);
            root.Padding = new Padding(0);
            root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100F));
            page.Controls.Add(root);

            page.Resize += delegate
            {
                int target = Math.Max(620, page.ClientSize.Width - SystemInformation.VerticalScrollBarWidth - 4);
                if (root.Width != target) root.Width = target;
            };
            page.VisibleChanged += delegate
            {
                if (page.Visible)
                {
                    int target = Math.Max(620, page.ClientSize.Width - SystemInformation.VerticalScrollBarWidth - 4);
                    if (root.Width != target) root.Width = target;
                }
            };
            return root;
        }

        private CardPanel AddCard(TableLayoutPanel root, string title, int height, out TableLayoutPanel body)
        {
            CardPanel card = new CardPanel();
            card.Height = height;
            card.Dock = DockStyle.Fill;
            card.Margin = new Padding(0, 0, 0, 14);
            card.Padding = new Padding(20);

            TableLayoutPanel shell = new TableLayoutPanel();
            shell.Dock = DockStyle.Fill;
            shell.ColumnCount = 1;
            shell.RowCount = 2;
            shell.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100F));
            shell.RowStyles.Add(new RowStyle(SizeType.Absolute, 36F));
            shell.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            shell.BackColor = Theme.Surface;
            shell.Margin = new Padding(0);
            shell.Padding = new Padding(0);
            card.Controls.Add(shell);

            Label heading = Theme.Label(title, 10.6F, Theme.Text, true);
            heading.Dock = DockStyle.Fill;
            heading.AutoSize = false;
            heading.TextAlign = ContentAlignment.MiddleLeft;
            shell.Controls.Add(heading, 0, 0);

            body = new TableLayoutPanel();
            body.Dock = DockStyle.Fill;
            body.BackColor = Theme.Surface;
            body.Margin = new Padding(0);
            body.Padding = new Padding(0);
            shell.Controls.Add(body, 0, 1);

            int row = root.RowCount;
            root.RowCount = row + 1;
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, height + 14));
            root.Controls.Add(card, 0, row);
            return card;
        }

        private void InitGrid(TableLayoutPanel grid, int columns, int rows)
        {
            grid.ColumnCount = columns;
            grid.RowCount = rows;
            grid.ColumnStyles.Clear();
            grid.RowStyles.Clear();
        }

        private void AddEqualColumns(TableLayoutPanel grid)
        {
            for (int i = 0; i < grid.ColumnCount; i++)
            {
                grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100F / grid.ColumnCount));
            }
        }

        private TableLayoutPanel FieldPanel(string labelText, Control input)
        {
            TableLayoutPanel field = new TableLayoutPanel();
            field.Dock = DockStyle.Fill;
            field.ColumnCount = 1;
            field.RowCount = 2;
            field.Margin = new Padding(0, 0, 18, 6);
            field.Padding = new Padding(0);
            field.RowStyles.Add(new RowStyle(SizeType.Absolute, 22));
            field.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            Label label = Theme.Label(labelText, 8.4F, Theme.Muted, false);
            label.Dock = DockStyle.Fill;
            label.AutoSize = false;
            label.TextAlign = ContentAlignment.BottomLeft;
            field.Controls.Add(label, 0, 0);
            input.Dock = DockStyle.Fill;
            input.Margin = new Padding(0);
            field.Controls.Add(input, 0, 1);
            return field;
        }

        private void AddFieldCell(TableLayoutPanel grid, string label, Control input, int column, int row)
        {
            grid.Controls.Add(FieldPanel(label, input), column, row);
        }

        private FlowLayoutPanel ButtonFlow(params Button[] buttons)
        {
            FlowLayoutPanel flow = new FlowLayoutPanel();
            flow.AutoSize = false;
            flow.FlowDirection = FlowDirection.LeftToRight;
            flow.WrapContents = false;
            flow.BackColor = Color.Transparent;
            flow.Margin = new Padding(0);
            flow.Padding = new Padding(0);
            int width = 0;
            int height = 0;
            foreach (Button button in buttons)
            {
                flow.Controls.Add(button);
                width += button.Width + button.Margin.Horizontal;
                height = Math.Max(height, button.Height + button.Margin.Vertical);
            }
            flow.Size = new Size(width, height);
            return flow;
        }

        private static string JoinCsv(IEnumerable<string> values) { return string.Join(", ", values.ToArray()); }
        private static string JoinLines(IEnumerable<string> values) { return string.Join(Environment.NewLine, values.ToArray()); }

        private static List<string> SplitCsv(string text)
        {
            List<string> values = new List<string>();
            if (string.IsNullOrWhiteSpace(text)) return values;
            foreach (string part in text.Split(new char[] { ',', ';', '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                string trimmed = part.Trim();
                if (trimmed.Length > 0 && !values.Contains(trimmed)) values.Add(trimmed);
            }
            return values;
        }

        private static List<string> SplitLines(string text)
        {
            List<string> values = new List<string>();
            if (string.IsNullOrWhiteSpace(text)) return values;
            foreach (string part in text.Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                string trimmed = part.Trim();
                if (trimmed.Length > 0) values.Add(trimmed);
            }
            return values;
        }

        private void BuildOverviewPage()
        {
            TableLayoutPanel root = new TableLayoutPanel();
            root.Dock = DockStyle.Fill;
            root.BackColor = Theme.Background;
            root.ColumnCount = 1;
            root.RowCount = 4;
            root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100F));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 154F));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 106F));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 190F));
            root.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            pages.Add(root);
            contentHost.Controls.Add(root);

            statusBand = new CardPanel();
            statusBand.Dock = DockStyle.Fill;
            statusBand.Margin = new Padding(0, 0, 0, 14);
            statusBand.Padding = new Padding(20);
            statusBand.BackColor = Theme.AccentSoft;
            statusBand.BorderColor = Color.FromArgb(204, 232, 222);
            root.Controls.Add(statusBand, 0, 0);

            TableLayoutPanel statusLayout = new TableLayoutPanel();
            statusLayout.Dock = DockStyle.Fill;
            statusLayout.ColumnCount = 2;
            statusLayout.RowCount = 3;
            statusLayout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 57F));
            statusLayout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 43F));
            statusLayout.RowStyles.Add(new RowStyle(SizeType.Absolute, 26F));
            statusLayout.RowStyles.Add(new RowStyle(SizeType.Absolute, 46F));
            statusLayout.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            statusBand.Controls.Add(statusLayout);

            Label kicker = Theme.Label("后台维护状态", 8.4F, Theme.AccentDark, true);
            kicker.Dock = DockStyle.Fill;
            statusLayout.Controls.Add(kicker, 0, 0);
            statusPhaseLabel = Theme.Label("正在准备后台组件", 16.5F, Theme.AccentDark, true);
            statusPhaseLabel.Dock = DockStyle.Fill;
            statusPhaseLabel.AutoSize = false;
            statusPhaseLabel.TextAlign = ContentAlignment.MiddleLeft;
            statusLayout.Controls.Add(statusPhaseLabel, 0, 1);
            statusDetailLabel = Theme.Label("正在准备后台组件...", 8.8F, Theme.Muted, false);
            statusDetailLabel.Dock = DockStyle.Fill;
            statusDetailLabel.AutoSize = false;
            statusDetailLabel.TextAlign = ContentAlignment.TopLeft;
            statusLayout.Controls.Add(statusDetailLabel, 0, 2);

            FlowLayoutPanel statusButtons = new FlowLayoutPanel();
            statusButtons.Dock = DockStyle.Fill;
            statusButtons.FlowDirection = FlowDirection.RightToLeft;
            statusButtons.WrapContents = false;
            statusButtons.BackColor = Color.Transparent;
            statusButtons.Padding = new Padding(0, 4, 0, 0);
            statusLayout.Controls.Add(statusButtons, 1, 0);
            statusLayout.SetRowSpan(statusButtons, 2);

            overviewCheckButton = Theme.Button("检查", true);
            overviewCheckButton.Size = new Size(78, 34);
            overviewCheckButton.Margin = new Padding(0, 0, 4, 0);
            overviewCheckButton.Click += delegate { TriggerCheck(); };
            overviewUpdateButton = Theme.Button("维护", true);
            overviewUpdateButton.Size = new Size(78, 34);
            overviewUpdateButton.Margin = new Padding(0, 0, 4, 0);
            overviewUpdateButton.Click += delegate { TriggerUpdate(); };
            overviewPauseButton = Theme.Button("暂停", false);
            overviewPauseButton.Size = new Size(78, 34);
            overviewPauseButton.Margin = new Padding(0);
            overviewPauseButton.Click += delegate { TriggerPauseToggle(); };
            statusButtons.Controls.Add(overviewPauseButton);
            statusButtons.Controls.Add(overviewUpdateButton);
            statusButtons.Controls.Add(overviewCheckButton);

            TableLayoutPanel stats = new TableLayoutPanel();
            stats.Dock = DockStyle.Fill;
            stats.ColumnCount = 4;
            stats.RowCount = 1;
            stats.Margin = new Padding(0, 0, 0, 14);
            stats.BackColor = Theme.Background;
            for (int i = 0; i < 4; i++) stats.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 25F));
            root.Controls.Add(stats, 0, 1);
            stats.Controls.Add(BuildStatCard("用户空闲", out statIdle, 0), 0, 0);
            stats.Controls.Add(BuildStatCard("电源", out statPower, 1), 1, 0);
            stats.Controls.Add(BuildStatCard("待处理队列", out statQueue, 2), 2, 0);
            stats.Controls.Add(BuildStatCard("上次维护", out statLastRun, 3), 3, 0);

            CardPanel detail = new CardPanel();
            detail.Dock = DockStyle.Fill;
            detail.Margin = new Padding(0, 0, 0, 14);
            detail.Padding = new Padding(20);
            root.Controls.Add(detail, 0, 2);

            TableLayoutPanel detailGrid = new TableLayoutPanel();
            detailGrid.Dock = DockStyle.Fill;
            detailGrid.ColumnCount = 2;
            detailGrid.RowCount = 5;
            detailGrid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100F));
            detailGrid.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 92F));
            detailGrid.RowStyles.Add(new RowStyle(SizeType.Absolute, 30F));
            detailGrid.RowStyles.Add(new RowStyle(SizeType.Absolute, 30F));
            detailGrid.RowStyles.Add(new RowStyle(SizeType.Absolute, 28F));
            detailGrid.RowStyles.Add(new RowStyle(SizeType.Absolute, 24F));
            detailGrid.RowStyles.Add(new RowStyle(SizeType.Absolute, 24F));
            detail.Controls.Add(detailGrid);

            Label detailTitle = Theme.Label("运行详情", 10.4F, Theme.Text, true);
            detailTitle.Dock = DockStyle.Fill;
            detailGrid.Controls.Add(detailTitle, 0, 0);
            overviewRefreshButton = Theme.Button("刷新", false);
            overviewRefreshButton.Dock = DockStyle.Fill;
            overviewRefreshButton.Margin = new Padding(0);
            overviewRefreshButton.Click += delegate { ReloadAllData(false); };
            detailGrid.Controls.Add(overviewRefreshButton, 1, 0);
            overviewActive = Theme.Label("正在安装：无", 9.2F, Theme.Text, true);
            overviewActive.Dock = DockStyle.Fill;
            overviewActive.AutoSize = false;
            detailGrid.Controls.Add(overviewActive, 0, 1);
            detailGrid.SetColumnSpan(overviewActive, 2);
            overviewSummary = Theme.Label("上次维护：尚未执行", 8.8F, Theme.Text, false);
            overviewSummary.Dock = DockStyle.Fill;
            overviewSummary.AutoSize = false;
            overviewSummary.AutoEllipsis = true;
            detailGrid.Controls.Add(overviewSummary, 0, 2);
            detailGrid.SetColumnSpan(overviewSummary, 2);
            overviewPaths = Theme.Label("", 8.3F, Theme.Muted, false);
            overviewPaths.Dock = DockStyle.Fill;
            overviewPaths.AutoSize = false;
            overviewPaths.AutoEllipsis = true;
            detailGrid.Controls.Add(overviewPaths, 0, 3);
            detailGrid.SetColumnSpan(overviewPaths, 2);
            overviewLogPath = Theme.Label("", 8.3F, Theme.Muted, false);
            overviewLogPath.Dock = DockStyle.Fill;
            overviewLogPath.AutoSize = false;
            overviewLogPath.AutoEllipsis = true;
            detailGrid.Controls.Add(overviewLogPath, 0, 4);
            detailGrid.SetColumnSpan(overviewLogPath, 2);
        }

        private CardPanel BuildStatCard(string caption, out Label valueLabel, int column)
        {
            CardPanel card = new CardPanel();
            card.Dock = DockStyle.Fill;
            card.Margin = new Padding(column == 0 ? 0 : 6, 0, column == 3 ? 0 : 6, 0);
            card.Padding = new Padding(16, 13, 16, 12);
            TableLayoutPanel layout = new TableLayoutPanel();
            layout.Dock = DockStyle.Fill;
            layout.ColumnCount = 1;
            layout.RowCount = 2;
            layout.RowStyles.Add(new RowStyle(SizeType.Absolute, 24F));
            layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            card.Controls.Add(layout);
            Label cap = Theme.Label(caption, 8.3F, Theme.Muted, false);
            cap.Dock = DockStyle.Fill;
            layout.Controls.Add(cap, 0, 0);
            Label value = Theme.Label("—", 10F, Theme.Text, true);
            value.Dock = DockStyle.Fill;
            value.AutoSize = false;
            value.AutoEllipsis = true;
            layout.Controls.Add(value, 0, 1);
            valueLabel = value;
            return card;
        }

        private void BuildGeneralPage()
        {
            TableLayoutPanel root = NewResponsiveRoot();

            TableLayoutPanel basic;
            AddCard(root, "托盘与开机自启", 200, out basic);
            InitGrid(basic, 2, 3);
            AddEqualColumns(basic);
            basic.RowStyles.Add(new RowStyle(SizeType.Absolute, 38F));
            basic.RowStyles.Add(new RowStyle(SizeType.Absolute, 38F));
            basic.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));

            toggleAutoStart = new ToggleSwitch();
            toggleAutoStart.Text = "登录后自动启动";
            toggleAutoStart.Dock = DockStyle.Fill;
            toggleAutoStart.Margin = new Padding(0, 2, 16, 2);
            basic.Controls.Add(toggleAutoStart, 0, 0);
            toggleHideTray = new ToggleSwitch();
            toggleHideTray.Text = "隐藏系统托盘图标";
            toggleHideTray.Dock = DockStyle.Fill;
            toggleHideTray.Margin = new Padding(12, 2, 0, 2);
            basic.Controls.Add(toggleHideTray, 1, 0);

            Label tip = Theme.Label("隐藏托盘后继续后台运行；再次启动程序可重新打开设置。", 8.5F, Theme.Muted, false);
            tip.Dock = DockStyle.Fill;
            tip.AutoSize = false;
            tip.TextAlign = ContentAlignment.MiddleLeft;
            basic.Controls.Add(tip, 0, 1);
            basic.SetColumnSpan(tip, 2);

            TableLayoutPanel basicActions = new TableLayoutPanel();
            basicActions.Dock = DockStyle.Fill;
            basicActions.ColumnCount = 2;
            basicActions.RowCount = 1;
            basicActions.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100F));
            basicActions.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            basic.Controls.Add(basicActions, 0, 2);
            basic.SetColumnSpan(basicActions, 2);
            generalSavedLabel = Theme.Label("", 8.5F, Theme.Success, false);
            generalSavedLabel.Dock = DockStyle.Fill;
            generalSavedLabel.AutoSize = false;
            generalSavedLabel.TextAlign = ContentAlignment.MiddleLeft;
            basicActions.Controls.Add(generalSavedLabel, 0, 0);
            generalReloadButton = Theme.Button("重新载入", false);
            generalReloadButton.Size = new Size(128, 34);
            generalReloadButton.Click += delegate { ReloadAllData(false); SetGeneralSaved("已重新载入配置"); };
            generalSaveButton = Theme.Button("保存设置", true);
            generalSaveButton.Size = new Size(128, 34);
            generalSaveButton.Click += delegate { if (SaveConfigSettings()) SaveGeneralSettings(); };
            FlowLayoutPanel basicButtons = ButtonFlow(generalReloadButton, generalSaveButton);
            basicButtons.Anchor = AnchorStyles.Right;
            basicActions.Controls.Add(basicButtons, 1, 0);

            TableLayoutPanel schedule;
            AddCard(root, "空闲与检查周期", 144, out schedule);
            InitGrid(schedule, 3, 1);
            AddEqualColumns(schedule);
            schedule.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            numIdleMinutes = Theme.Number(30, 1, 10080, 1);
            numIntervalSeconds = Theme.Number(60, 5, 3600, 0);
            numStartupDelay = Theme.Number(5, 0, 300, 0);
            AddFieldCell(schedule, "空闲时间（分）", numIdleMinutes, 0, 0);
            AddFieldCell(schedule, "检查周期（秒）", numIntervalSeconds, 1, 0);
            AddFieldCell(schedule, "启动延迟（秒）", numStartupDelay, 2, 0);

            TableLayoutPanel gates;
            AddCard(root, "维护前必须通过的检查", 190, out gates);
            InitGrid(gates, 1, 1);
            gates.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            FlowLayoutPanel gateFlow = new FlowLayoutPanel();
            gateFlow.Dock = DockStyle.Fill;
            gateFlow.FlowDirection = FlowDirection.LeftToRight;
            gateFlow.WrapContents = true;
            gateFlow.BackColor = Color.Transparent;
            chkRequireAc = Theme.CheckBox("必须接通 AC 电源");
            chkRequireIdle = Theme.CheckBox("自动维护必须满足空闲阈值");
            chkCpuEnabled = Theme.CheckBox("检查 CPU 负载");
            chkDiskEnabled = Theme.CheckBox("检查磁盘负载");
            chkNetworkEnabled = Theme.CheckBox("检查更新源网络");
            gateFlow.Controls.Add(chkRequireAc);
            gateFlow.Controls.Add(chkRequireIdle);
            gateFlow.Controls.Add(chkCpuEnabled);
            gateFlow.Controls.Add(chkDiskEnabled);
            gateFlow.Controls.Add(chkNetworkEnabled);
            gates.Controls.Add(gateFlow, 0, 0);

            TableLayoutPanel thresholds;
            AddCard(root, "资源阈值与采样窗口", 300, out thresholds);
            InitGrid(thresholds, 3, 3);
            AddEqualColumns(thresholds);
            thresholds.RowStyles.Add(new RowStyle(SizeType.Absolute, 78F));
            thresholds.RowStyles.Add(new RowStyle(SizeType.Absolute, 78F));
            thresholds.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            numCpuThreshold = Theme.Number(30, 0, 100, 1);
            numCpuSamples = Theme.Number(3, 1, 30, 0);
            numCpuInterval = Theme.Number(1000, 50, 60000, 0);
            numMemMin = Theme.Number(2048, 0, 1048576, 0);
            numDiskThreshold = Theme.Number(80, 0, 100, 1);
            numDiskSamples = Theme.Number(3, 1, 30, 0);
            numDiskInterval = Theme.Number(1000, 50, 60000, 0);
            AddFieldCell(thresholds, "CPU 负载阈值（%）", numCpuThreshold, 0, 0);
            AddFieldCell(thresholds, "CPU 采样窗口数", numCpuSamples, 1, 0);
            AddFieldCell(thresholds, "CPU 采样间隔（毫秒）", numCpuInterval, 2, 0);
            AddFieldCell(thresholds, "可用内存下限（MB）", numMemMin, 0, 1);
            AddFieldCell(thresholds, "磁盘负载阈值（%）", numDiskThreshold, 1, 1);
            AddFieldCell(thresholds, "磁盘采样窗口数", numDiskSamples, 2, 1);
            AddFieldCell(thresholds, "磁盘采样间隔（毫秒）", numDiskInterval, 0, 2);
            Label thresholdTip = Theme.Label("按多个时间窗口的平均值判断，避免瞬时波动导致频繁暂停。", 8.4F, Theme.Muted, false);
            thresholdTip.Dock = DockStyle.Fill;
            thresholdTip.AutoSize = false;
            thresholdTip.TextAlign = ContentAlignment.MiddleLeft;
            thresholds.Controls.Add(thresholdTip, 1, 2);
            thresholds.SetColumnSpan(thresholdTip, 2);

            TableLayoutPanel processes;
            AddCard(root, "网络与进程保护", 368, out processes);
            InitGrid(processes, 1, 4);
            processes.RowStyles.Add(new RowStyle(SizeType.Absolute, 68F));
            processes.RowStyles.Add(new RowStyle(SizeType.Absolute, 82F));
            processes.RowStyles.Add(new RowStyle(SizeType.Absolute, 82F));
            processes.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            txtNetworkUrls = Theme.TextBox("", true);
            txtComputeNames = Theme.TextBox("", true);
            txtTransferNames = Theme.TextBox("", true);
            txtConflictNames = Theme.TextBox("", true);
            AddFieldCell(processes, "网络探测 URL（每行一个）", txtNetworkUrls, 0, 0);
            AddFieldCell(processes, "大型计算进程名（每行一个，不含 .exe）", txtComputeNames, 0, 1);
            AddFieldCell(processes, "文件传输进程名（每行一个）", txtTransferNames, 0, 2);
            AddFieldCell(processes, "安装冲突进程名（每行一个）", txtConflictNames, 0, 3);
        }

        private void BuildUpdatePolicyPage()
        {
            TableLayoutPanel root = NewResponsiveRoot();

            TableLayoutPanel sources;
            AddCard(root, "winget 来源与静默安装边界", 360, out sources);
            InitGrid(sources, 2, 4);
            AddEqualColumns(sources);
            sources.RowStyles.Add(new RowStyle(SizeType.Absolute, 68F));
            sources.RowStyles.Add(new RowStyle(SizeType.Absolute, 68F));
            sources.RowStyles.Add(new RowStyle(SizeType.Absolute, 86F));
            sources.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            txtSources = Theme.TextBox("", false);
            txtExcludedSources = Theme.TextBox("", false);
            txtAllowedInstallers = Theme.TextBox("", false);
            AddFieldCell(sources, "启用的来源（逗号分隔）", txtSources, 0, 0);
            AddFieldCell(sources, "排除的来源", txtExcludedSources, 1, 0);
            AddFieldCell(sources, "允许的静默安装器类型", txtAllowedInstallers, 0, 1);
            sources.SetColumnSpan(sources.GetControlFromPosition(0, 1), 2);

            FlowLayoutPanel policyFlow = new FlowLayoutPanel();
            policyFlow.Dock = DockStyle.Fill;
            policyFlow.WrapContents = true;
            policyFlow.BackColor = Color.Transparent;
            chkOnlyUserScope = Theme.CheckBox("只更新当前用户作用域（避免 UAC）");
            chkSkipUnknownScope = Theme.CheckBox("作用域未知时跳过");
            chkSkipUnsafeInstaller = Theme.CheckBox("无法确认静默安装时跳过");
            policyFlow.Controls.Add(chkOnlyUserScope);
            policyFlow.Controls.Add(chkSkipUnknownScope);
            policyFlow.Controls.Add(chkSkipUnsafeInstaller);
            sources.Controls.Add(policyFlow, 0, 2);
            sources.SetColumnSpan(policyFlow, 2);

            Label boundaryTip = Theme.Label("不主动更新机器级软件、驱动、运行时或 Windows 组件；不传入 --allow-reboot。\r\n建议保留以上三个开关，除非你明确接受 UAC 或交互式安装窗口的风险。", 8.4F, Theme.Muted, false);
            boundaryTip.Dock = DockStyle.Fill;
            boundaryTip.AutoSize = false;
            boundaryTip.TextAlign = ContentAlignment.MiddleLeft;
            sources.Controls.Add(boundaryTip, 0, 3);
            sources.SetColumnSpan(boundaryTip, 2);

            TableLayoutPanel excludes;
            AddCard(root, "排除项与特殊取消白名单", 296, out excludes);
            InitGrid(excludes, 2, 3);
            AddEqualColumns(excludes);
            excludes.RowStyles.Add(new RowStyle(SizeType.Absolute, 96F));
            excludes.RowStyles.Add(new RowStyle(SizeType.Absolute, 84F));
            excludes.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            txtExcludeIds = Theme.TextBox("", true);
            txtExcludePatterns = Theme.TextBox("", true);
            txtSafeCancelIds = Theme.TextBox("", true);
            AddFieldCell(excludes, "排除软件 ID（每行一个，支持 *）", txtExcludeIds, 0, 0);
            AddFieldCell(excludes, "排除正则（每行一个）", txtExcludePatterns, 1, 0);
            AddFieldCell(excludes, "安全取消白名单 ID（默认留空）", txtSafeCancelIds, 0, 1);
            excludes.SetColumnSpan(excludes.GetControlFromPosition(0, 1), 2);
            Label safeTip = Theme.Label("白名单也只会请求正常关闭窗口，绝不强制结束安装进程。", 8.4F, Theme.Muted, false);
            safeTip.Dock = DockStyle.Fill;
            safeTip.AutoSize = false;
            safeTip.TextAlign = ContentAlignment.MiddleLeft;
            excludes.Controls.Add(safeTip, 0, 2);
            excludes.SetColumnSpan(safeTip, 2);

            TableLayoutPanel retry;
            AddCard(root, "超时与失败退避", 266, out retry);
            InitGrid(retry, 3, 3);
            AddEqualColumns(retry);
            retry.RowStyles.Add(new RowStyle(SizeType.Absolute, 70F));
            retry.RowStyles.Add(new RowStyle(SizeType.Absolute, 70F));
            retry.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            numPackageTimeout = Theme.Number(45, 1, 1440, 0);
            numRetryBase = Theme.Number(180, 0, 10080, 0);
            numRetryMax = Theme.Number(1440, 0, 20160, 0);
            numRetryAttempts = Theme.Number(3, 1, 20, 0);
            numDiscoveryFailure = Theme.Number(30, 1, 1440, 0);
            AddFieldCell(retry, "单包等待上限（分钟）", numPackageTimeout, 0, 0);
            AddFieldCell(retry, "失败基础退避（分钟）", numRetryBase, 1, 0);
            AddFieldCell(retry, "最大退避（分钟）", numRetryMax, 2, 0);
            AddFieldCell(retry, "单软件每日最多尝试", numRetryAttempts, 0, 1);
            AddFieldCell(retry, "发现失败冷却（分钟）", numDiscoveryFailure, 1, 1);
            Label retryTip = Theme.Label("每天最多执行一次完整发现；新的一天会优先重新发现，再重试仍可升级的项目。", 8.4F, Theme.Muted, false);
            retryTip.Dock = DockStyle.Fill;
            retryTip.AutoSize = false;
            retryTip.TextAlign = ContentAlignment.MiddleLeft;
            retry.Controls.Add(retryTip, 2, 1);

            TableLayoutPanel actionRow = new TableLayoutPanel();
            actionRow.Dock = DockStyle.Fill;
            actionRow.ColumnCount = 2;
            actionRow.RowCount = 1;
            actionRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100F));
            actionRow.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            retry.Controls.Add(actionRow, 0, 2);
            retry.SetColumnSpan(actionRow, 3);
            updateSavedLabel = Theme.Label("", 8.5F, Theme.Success, false);
            updateSavedLabel.Dock = DockStyle.Fill;
            updateSavedLabel.AutoSize = false;
            updateSavedLabel.TextAlign = ContentAlignment.MiddleLeft;
            actionRow.Controls.Add(updateSavedLabel, 0, 0);
            updateReloadButton = Theme.Button("重新载入", false);
            updateReloadButton.Size = new Size(128, 34);
            updateReloadButton.Click += delegate { LoadConfigIntoEditors(); SetUpdateSaved("已重新载入配置"); };
            updateSaveButton = Theme.Button("保存策略", true);
            updateSaveButton.Size = new Size(128, 34);
            updateSaveButton.Click += delegate { SaveUpdatePolicy(); };
            FlowLayoutPanel updateButtons = ButtonFlow(updateReloadButton, updateSaveButton);
            updateButtons.Anchor = AnchorStyles.Right;
            actionRow.Controls.Add(updateButtons, 1, 0);
        }

        private void BuildHistoryPage()
        {
            Panel page = new Panel();
            page.Dock = DockStyle.Fill;
            page.BackColor = Theme.Background;
            pages.Add(page);
            contentHost.Controls.Add(page);

            TableLayoutPanel root = new TableLayoutPanel();
            root.Dock = DockStyle.Fill;
            root.ColumnCount = 1;
            root.RowCount = 3;
            root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100F));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 44F));
            root.RowStyles.Add(new RowStyle(SizeType.Percent, 45F));
            root.RowStyles.Add(new RowStyle(SizeType.Percent, 55F));
            page.Controls.Add(root);

            TableLayoutPanel toolbar = new TableLayoutPanel();
            toolbar.Dock = DockStyle.Fill;
            toolbar.ColumnCount = 2;
            toolbar.RowCount = 1;
            toolbar.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100F));
            toolbar.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            root.Controls.Add(toolbar, 0, 0);
            historySummaryLabel = Theme.Label("暂无历史记录", 8.8F, Theme.Muted, false);
            historySummaryLabel.Dock = DockStyle.Fill;
            historySummaryLabel.TextAlign = ContentAlignment.MiddleLeft;
            toolbar.Controls.Add(historySummaryLabel, 0, 0);
            Button openDir = Theme.Button("打开日志", false);
            openDir.Size = new Size(124, 34);
            openDir.Click += delegate { OpenPath(backend.Runtime.LogsPath); };
            Button refresh = Theme.Button("刷新", true);
            refresh.Size = new Size(82, 34);
            refresh.Click += delegate { RefreshHistory(); RefreshLogs(); };
            FlowLayoutPanel tools = ButtonFlow(openDir, refresh);
            tools.Anchor = AnchorStyles.Right;
            toolbar.Controls.Add(tools, 1, 0);

            CardPanel historyCard = new CardPanel();
            historyCard.Dock = DockStyle.Fill;
            historyCard.Margin = new Padding(0, 0, 0, 12);
            historyCard.Padding = new Padding(16);
            root.Controls.Add(historyCard, 0, 1);
            TableLayoutPanel historyLayout = new TableLayoutPanel();
            historyLayout.Dock = DockStyle.Fill;
            historyLayout.ColumnCount = 1;
            historyLayout.RowCount = 2;
            historyLayout.RowStyles.Add(new RowStyle(SizeType.Absolute, 30F));
            historyLayout.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            historyCard.Controls.Add(historyLayout);
            Label historyTitle = Theme.Label("更新历史", 10.4F, Theme.Text, true);
            historyTitle.Dock = DockStyle.Fill;
            historyLayout.Controls.Add(historyTitle, 0, 0);

            historyGrid = new DataGridView();
            historyGrid.Dock = DockStyle.Fill;
            historyGrid.BackgroundColor = Theme.Surface;
            historyGrid.BorderStyle = BorderStyle.None;
            historyGrid.ReadOnly = true;
            historyGrid.AllowUserToAddRows = false;
            historyGrid.AllowUserToDeleteRows = false;
            historyGrid.AllowUserToResizeRows = false;
            historyGrid.RowHeadersVisible = false;
            historyGrid.SelectionMode = DataGridViewSelectionMode.FullRowSelect;
            historyGrid.AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill;
            historyGrid.EnableHeadersVisualStyles = false;
            historyGrid.ColumnHeadersDefaultCellStyle.BackColor = Theme.SurfaceAlt;
            historyGrid.ColumnHeadersDefaultCellStyle.ForeColor = Theme.Muted;
            historyGrid.ColumnHeadersDefaultCellStyle.Font = Theme.Bold(8.4F);
            historyGrid.ColumnHeadersHeight = 32;
            historyGrid.ColumnHeadersBorderStyle = DataGridViewHeaderBorderStyle.None;
            historyGrid.CellBorderStyle = DataGridViewCellBorderStyle.SingleHorizontal;
            historyGrid.GridColor = Theme.Line;
            historyGrid.DefaultCellStyle.Font = Theme.Regular(8.5F);
            historyGrid.DefaultCellStyle.ForeColor = Theme.Text;
            historyGrid.DefaultCellStyle.BackColor = Theme.Surface;
            historyGrid.DefaultCellStyle.SelectionBackColor = Theme.AccentSoft;
            historyGrid.DefaultCellStyle.SelectionForeColor = Theme.Text;
            historyGrid.RowTemplate.Height = 30;
            historyGrid.Columns.Add("Time", "时间");
            historyGrid.Columns.Add("Status", "状态");
            historyGrid.Columns.Add("Name", "软件");
            historyGrid.Columns.Add("Version", "目标版本");
            historyGrid.Columns.Add("Detail", "说明");
            historyGrid.Columns[0].FillWeight = 72;
            historyGrid.Columns[1].FillWeight = 52;
            historyGrid.Columns[2].FillWeight = 145;
            historyGrid.Columns[3].FillWeight = 95;
            historyGrid.Columns[4].FillWeight = 250;
            historyLayout.Controls.Add(historyGrid, 0, 1);

            CardPanel logCard = new CardPanel();
            logCard.Dock = DockStyle.Fill;
            logCard.Padding = new Padding(16);
            root.Controls.Add(logCard, 0, 2);
            TableLayoutPanel logLayout = new TableLayoutPanel();
            logLayout.Dock = DockStyle.Fill;
            logLayout.ColumnCount = 1;
            logLayout.RowCount = 2;
            logLayout.RowStyles.Add(new RowStyle(SizeType.Absolute, 30F));
            logLayout.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            logCard.Controls.Add(logLayout);
            Label logTitle = Theme.Label("最近日志（最多 200 行）", 10.4F, Theme.Text, true);
            logTitle.Dock = DockStyle.Fill;
            logLayout.Controls.Add(logTitle, 0, 0);
            logBox = new TextBox();
            logBox.Dock = DockStyle.Fill;
            logBox.Multiline = true;
            logBox.ReadOnly = true;
            logBox.ScrollBars = ScrollBars.Vertical;
            logBox.BorderStyle = BorderStyle.None;
            logBox.BackColor = Theme.SurfaceAlt;
            logBox.ForeColor = Theme.Text;
            logBox.Font = new Font("Consolas", 8.5F);
            logBox.WordWrap = true;
            logLayout.Controls.Add(logBox, 0, 1);
        }

        private void BuildAboutPage()
        {
            TableLayoutPanel root = NewResponsiveRoot();

            TableLayoutPanel product;
            AddCard(root, "SilentUpdate", 166, out product);
            InitGrid(product, 1, 3);
            product.RowStyles.Add(new RowStyle(SizeType.Absolute, 30F));
            product.RowStyles.Add(new RowStyle(SizeType.Absolute, 26F));
            product.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            Label desc = Theme.Label("Windows 无感智能后台软件更新系统", 10F, Theme.Text, false);
            desc.Dock = DockStyle.Fill;
            product.Controls.Add(desc, 0, 0);
            aboutVersionLabel = Theme.Label("", 8.8F, Theme.Muted, false);
            aboutVersionLabel.Dock = DockStyle.Fill;
            product.Controls.Add(aboutVersionLabel, 0, 1);
            LinkLabel link = new LinkLabel();
            link.Text = "https://github.com/Wechsels/SilentUpdate";
            link.Dock = DockStyle.Fill;
            link.Font = Theme.Regular(9F);
            link.LinkColor = Theme.AccentDark;
            link.LinkClicked += delegate { OpenExternal("https://github.com/Wechsels/SilentUpdate"); };
            product.Controls.Add(link, 0, 2);

            TableLayoutPanel runtimeCard;
            AddCard(root, "运行环境", 212, out runtimeCard);
            InitGrid(runtimeCard, 1, 4);
            runtimeCard.RowStyles.Add(new RowStyle(SizeType.Absolute, 26F));
            runtimeCard.RowStyles.Add(new RowStyle(SizeType.Absolute, 26F));
            runtimeCard.RowStyles.Add(new RowStyle(SizeType.Absolute, 26F));
            runtimeCard.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            aboutRuntimeLabel = Theme.Label("运行目录：—", 8.8F, Theme.Text, false);
            aboutRuntimeLabel.Dock = DockStyle.Fill;
            aboutRuntimeLabel.AutoSize = false;
            aboutRuntimeLabel.AutoEllipsis = true;
            runtimeCard.Controls.Add(aboutRuntimeLabel, 0, 0);
            aboutTaskLabel = Theme.Label("计划任务：—", 8.8F, Theme.Text, false);
            aboutTaskLabel.Dock = DockStyle.Fill;
            aboutTaskLabel.AutoSize = false;
            aboutTaskLabel.AutoEllipsis = true;
            runtimeCard.Controls.Add(aboutTaskLabel, 0, 1);
            aboutExeLabel = Theme.Label("托盘程序：—", 8.8F, Theme.Text, false);
            aboutExeLabel.Dock = DockStyle.Fill;
            aboutExeLabel.AutoSize = false;
            aboutExeLabel.AutoEllipsis = true;
            runtimeCard.Controls.Add(aboutExeLabel, 0, 2);
            Button openRuntime = Theme.Button("打开目录", false);
            openRuntime.Size = new Size(124, 34);
            openRuntime.Click += delegate { OpenPath(backend.Runtime.RootPath); };
            Button openConfig = Theme.Button("打开配置", false);
            openConfig.Size = new Size(124, 34);
            openConfig.Click += delegate { OpenPath(backend.Runtime.ConfigPath); };
            Button openStable = Theme.Button("程序目录", false);
            openStable.Size = new Size(124, 34);
            openStable.Click += delegate { OpenPath(Path.GetDirectoryName(AppEnvironment.StableExePath)); };
            FlowLayoutPanel aboutButtons = ButtonFlow(openRuntime, openConfig, openStable);
            aboutButtons.Anchor = AnchorStyles.Left | AnchorStyles.Top;
            runtimeCard.Controls.Add(aboutButtons, 0, 3);

            TableLayoutPanel uninstall;
            CardPanel uninstallCard = AddCard(root, "完整卸载", 128, out uninstall);
            uninstallCard.BorderColor = Color.FromArgb(242, 208, 212);
            InitGrid(uninstall, 2, 1);
            uninstall.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100F));
            uninstall.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            uninstall.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            Label warning = Theme.Label("将停止并移除后台任务、命令入口和运行目录；\r\n不会删除你下载的原始程序文件。", 8.6F, Theme.Muted, false);
            warning.Dock = DockStyle.Fill;
            warning.AutoSize = false;
            warning.TextAlign = ContentAlignment.MiddleLeft;
            uninstall.Controls.Add(warning, 0, 0);
            Button uninstallButton = Theme.DangerButton("完整卸载");
            uninstallButton.Size = new Size(124, 36);
            uninstallButton.Anchor = AnchorStyles.Right;
            uninstallButton.Click += delegate { ConfirmUninstall(); };
            uninstall.Controls.Add(uninstallButton, 1, 0);
        }

        private void LoadTraySettingsIntoEditors()
        {
            traySettings = TraySettings.Load();
            toggleAutoStart.Checked = traySettings.AutoStart;
            toggleHideTray.Checked = traySettings.HideTray;
        }

        private void SaveGeneralSettings()
        {
            TraySettings next = new TraySettings();
            next.AutoStart = toggleAutoStart.Checked;
            next.HideTray = toggleHideTray.Checked;
            try
            {
                next.Save();
                traySettings = next;
                SetHeaderStatus("正在应用设置", true);
                generalSaveButton.Enabled = false;
                ThreadPool.QueueUserWorkItem(delegate
                {
                    CliResult result = backend.ApplyAutoStart(next.AutoStart, delegate { });
                    Action applyUi = delegate
                    {
                        generalSaveButton.Enabled = true;
                        SetHeaderStatus(result.Success ? "常规设置已保存" : "自启设置出现警告", false);
                        SetGeneralSaved(result.Success ? "已保存，托盘与开机自启设置已生效" : "已保存，但开机自启未完全生效");
                        if (!result.Success && !string.IsNullOrEmpty(result.Combined))
                        {
                            MessageBox.Show(this, result.Combined, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                        }
                        if (trayContext != null) trayContext.ApplyTraySettings(next);
                    };
                    if (trayContext != null) trayContext.PostToUi(applyUi);
                    else try { BeginInvoke(applyUi); } catch { }
                });
            }
            catch (Exception ex)
            {
                MessageBox.Show(this, "保存常规设置失败：" + ex.Message, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }

        private void SetGeneralSaved(string text) { generalSavedLabel.Text = text; }
        private void SetUpdateSaved(string text) { updateSavedLabel.Text = text; }

        private void LoadConfigIntoEditors()
        {
            Dictionary<string, object> config = SafeRead(backend.Runtime.ConfigPath);
            if (config.Count == 0) { SetHeaderStatus("尚未找到配置", false); return; }
            Dictionary<string, object> monitor = JsonUtil.GetDict(config, "monitor") ?? new Dictionary<string, object>();
            Dictionary<string, object> safety = JsonUtil.GetDict(config, "safety") ?? new Dictionary<string, object>();
            Dictionary<string, object> cpu = JsonUtil.GetDict(safety, "cpu") ?? new Dictionary<string, object>();
            Dictionary<string, object> memory = JsonUtil.GetDict(safety, "memory") ?? new Dictionary<string, object>();
            Dictionary<string, object> disk = JsonUtil.GetDict(safety, "disk") ?? new Dictionary<string, object>();
            Dictionary<string, object> network = JsonUtil.GetDict(safety, "network") ?? new Dictionary<string, object>();
            Dictionary<string, object> compute = JsonUtil.GetDict(safety, "compute") ?? new Dictionary<string, object>();
            Dictionary<string, object> transfer = JsonUtil.GetDict(safety, "transfer") ?? new Dictionary<string, object>();
            Dictionary<string, object> conflicts = JsonUtil.GetDict(safety, "conflicts") ?? new Dictionary<string, object>();
            Dictionary<string, object> winget = JsonUtil.GetDict(config, "winget") ?? new Dictionary<string, object>();
            Dictionary<string, object> schedule = JsonUtil.GetDict(config, "schedule") ?? new Dictionary<string, object>();
            Dictionary<string, object> retry = JsonUtil.GetDict(schedule, "retry") ?? new Dictionary<string, object>();
            Dictionary<string, object> interruption = JsonUtil.GetDict(config, "interruption") ?? new Dictionary<string, object>();

            numIdleMinutes.Value = Clamp(numIdleMinutes, (decimal)JsonUtil.GetDouble(monitor, "idleThresholdMinutes", 30));
            numIntervalSeconds.Value = Clamp(numIntervalSeconds, (decimal)JsonUtil.GetDouble(monitor, "intervalSeconds", 60));
            numStartupDelay.Value = Clamp(numStartupDelay, (decimal)JsonUtil.GetDouble(monitor, "startupDelaySeconds", 5));
            chkRequireAc.Checked = JsonUtil.GetBool(safety, "requireAcPower", true);
            chkRequireIdle.Checked = JsonUtil.GetBool(safety, "requireIdle", true);
            chkCpuEnabled.Checked = JsonUtil.GetBool(cpu, "enabled", true);
            chkDiskEnabled.Checked = JsonUtil.GetBool(disk, "enabled", true);
            chkNetworkEnabled.Checked = JsonUtil.GetBool(network, "enabled", true);
            numCpuThreshold.Value = Clamp(numCpuThreshold, (decimal)JsonUtil.GetDouble(cpu, "thresholdPercent", 30));
            numCpuSamples.Value = Clamp(numCpuSamples, (decimal)JsonUtil.GetInt(cpu, "sampleCount", 3));
            numCpuInterval.Value = Clamp(numCpuInterval, (decimal)JsonUtil.GetInt(cpu, "sampleIntervalMilliseconds", 1000));
            numMemMin.Value = Clamp(numMemMin, (decimal)JsonUtil.GetDouble(memory, "minimumAvailableMB", 2048));
            numDiskThreshold.Value = Clamp(numDiskThreshold, (decimal)JsonUtil.GetDouble(disk, "thresholdPercent", 80));
            numDiskSamples.Value = Clamp(numDiskSamples, (decimal)JsonUtil.GetInt(disk, "sampleCount", 3));
            numDiskInterval.Value = Clamp(numDiskInterval, (decimal)JsonUtil.GetInt(disk, "sampleIntervalMilliseconds", 1000));
            txtNetworkUrls.Text = JoinLines(JsonUtil.GetStringList(network, "probeUrls"));
            txtComputeNames.Text = JoinLines(JsonUtil.GetStringList(compute, "processNames"));
            txtTransferNames.Text = JoinLines(JsonUtil.GetStringList(transfer, "processNames"));
            txtConflictNames.Text = JoinLines(JsonUtil.GetStringList(conflicts, "processNames"));

            txtSources.Text = JoinCsv(JsonUtil.GetStringList(winget, "sources"));
            txtExcludedSources.Text = JoinCsv(JsonUtil.GetStringList(winget, "excludedSources"));
            txtAllowedInstallers.Text = JoinCsv(JsonUtil.GetStringList(winget, "allowedSilentInstallerTypes"));
            txtExcludeIds.Text = JoinLines(JsonUtil.GetStringList(winget, "excludeIds"));
            txtExcludePatterns.Text = JoinLines(JsonUtil.GetStringList(winget, "excludeNamePatterns"));
            txtSafeCancelIds.Text = JoinLines(JsonUtil.GetStringList(interruption, "safeCancelPackageIds"));
            chkOnlyUserScope.Checked = JsonUtil.GetBool(winget, "onlyUserScope", true);
            chkSkipUnknownScope.Checked = JsonUtil.GetBool(winget, "skipUnknownScope", true);
            chkSkipUnsafeInstaller.Checked = JsonUtil.GetBool(winget, "skipUnsafeInstaller", true);
            numPackageTimeout.Value = Clamp(numPackageTimeout, (decimal)JsonUtil.GetDouble(winget, "packageTimeoutMinutes", 45));
            numRetryBase.Value = Clamp(numRetryBase, (decimal)JsonUtil.GetDouble(retry, "baseDelayMinutes", 180));
            numRetryMax.Value = Clamp(numRetryMax, (decimal)JsonUtil.GetDouble(retry, "maxDelayMinutes", 1440));
            numRetryAttempts.Value = Clamp(numRetryAttempts, (decimal)JsonUtil.GetInt(retry, "maxAttemptsPerDay", 3));
            numDiscoveryFailure.Value = Clamp(numDiscoveryFailure, (decimal)JsonUtil.GetDouble(retry, "discoveryFailureDelayMinutes", 30));
            configLoaded = true;
        }

        private static decimal Clamp(NumericUpDown control, decimal value)
        {
            if (value < control.Minimum) return control.Minimum;
            if (value > control.Maximum) return control.Maximum;
            return value;
        }

        private void SaveUpdatePolicy()
        {
            if (!configLoaded || !backend.Runtime.Exists)
            {
                MessageBox.Show(this, "后台配置尚未载入。", "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            if (numRetryMax.Value < numRetryBase.Value)
            {
                MessageBox.Show(this, "最大退避时间不能小于基础退避时间。", "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            List<string> sources = SplitCsv(txtSources.Text);
            if (sources.Count == 0)
            {
                MessageBox.Show(this, "至少需要启用一个 winget 来源。", "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            List<string> patterns = SplitLines(txtExcludePatterns.Text);
            foreach (string pattern in patterns)
            {
                try { new Regex(pattern); }
                catch (Exception ex)
                {
                    MessageBox.Show(this, "排除正则无效：" + pattern + Environment.NewLine + ex.Message, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    return;
                }
            }
            try
            {
                Dictionary<string, object> config = JsonUtil.ReadObject(backend.Runtime.ConfigPath);
                if (config.Count == 0) throw new InvalidOperationException("当前 config.json 不存在或为空。");
                JsonUtil.SetPath(config, new string[] { "winget", "sources" }, sources.ToArray());
                JsonUtil.SetPath(config, new string[] { "winget", "excludedSources" }, SplitCsv(txtExcludedSources.Text).ToArray());
                JsonUtil.SetPath(config, new string[] { "winget", "allowedSilentInstallerTypes" }, SplitCsv(txtAllowedInstallers.Text).Select(delegate(string s) { return s.ToLowerInvariant(); }).ToArray());
                JsonUtil.SetPath(config, new string[] { "winget", "excludeIds" }, SplitLines(txtExcludeIds.Text).ToArray());
                JsonUtil.SetPath(config, new string[] { "winget", "excludeNamePatterns" }, patterns.ToArray());
                JsonUtil.SetPath(config, new string[] { "winget", "onlyUserScope" }, chkOnlyUserScope.Checked);
                JsonUtil.SetPath(config, new string[] { "winget", "skipUnknownScope" }, chkSkipUnknownScope.Checked);
                JsonUtil.SetPath(config, new string[] { "winget", "skipUnsafeInstaller" }, chkSkipUnsafeInstaller.Checked);
                JsonUtil.SetPath(config, new string[] { "winget", "packageTimeoutMinutes" }, (double)numPackageTimeout.Value);
                JsonUtil.SetPath(config, new string[] { "schedule", "retry", "baseDelayMinutes" }, (double)numRetryBase.Value);
                JsonUtil.SetPath(config, new string[] { "schedule", "retry", "maxDelayMinutes" }, (double)numRetryMax.Value);
                JsonUtil.SetPath(config, new string[] { "schedule", "retry", "maxAttemptsPerDay" }, (int)numRetryAttempts.Value);
                JsonUtil.SetPath(config, new string[] { "schedule", "retry", "discoveryFailureDelayMinutes" }, (double)numDiscoveryFailure.Value);
                JsonUtil.SetPath(config, new string[] { "interruption", "safeCancelPackageIds" }, SplitLines(txtSafeCancelIds.Text).ToArray());
                JsonUtil.WriteObjectAtomic(backend.Runtime.ConfigPath, config);
                configLoaded = true;
                SetUpdateSaved("更新策略已保存，后台监控下一周期自动生效");
                SetHeaderStatus("策略已保存", false);
            }
            catch (Exception ex)
            {
                MessageBox.Show(this, "保存更新策略失败：" + ex.Message, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }

        private bool SaveConfigSettings()
        {
            if (!configLoaded || !backend.Runtime.Exists)
            {
                MessageBox.Show(this, "后台配置尚未载入。", "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return false;
            }
            if (chkNetworkEnabled.Checked && SplitLines(txtNetworkUrls.Text).Count == 0)
            {
                MessageBox.Show(this, "启用网络检查时至少需要一个探测 URL。", "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return false;
            }
            try
            {
                Dictionary<string, object> config = JsonUtil.ReadObject(backend.Runtime.ConfigPath);
                if (config.Count == 0) throw new InvalidOperationException("当前 config.json 不存在或为空。");
                JsonUtil.SetPath(config, new string[] { "monitor", "idleThresholdMinutes" }, (double)numIdleMinutes.Value);
                JsonUtil.SetPath(config, new string[] { "monitor", "intervalSeconds" }, (int)numIntervalSeconds.Value);
                JsonUtil.SetPath(config, new string[] { "monitor", "startupDelaySeconds" }, (int)numStartupDelay.Value);
                JsonUtil.SetPath(config, new string[] { "safety", "requireAcPower" }, chkRequireAc.Checked);
                JsonUtil.SetPath(config, new string[] { "safety", "requireIdle" }, chkRequireIdle.Checked);
                JsonUtil.SetPath(config, new string[] { "safety", "cpu", "enabled" }, chkCpuEnabled.Checked);
                JsonUtil.SetPath(config, new string[] { "safety", "cpu", "thresholdPercent" }, (double)numCpuThreshold.Value);
                JsonUtil.SetPath(config, new string[] { "safety", "cpu", "sampleCount" }, (int)numCpuSamples.Value);
                JsonUtil.SetPath(config, new string[] { "safety", "cpu", "sampleIntervalMilliseconds" }, (int)numCpuInterval.Value);
                JsonUtil.SetPath(config, new string[] { "safety", "memory", "minimumAvailableMB" }, (double)numMemMin.Value);
                JsonUtil.SetPath(config, new string[] { "safety", "disk", "enabled" }, chkDiskEnabled.Checked);
                JsonUtil.SetPath(config, new string[] { "safety", "disk", "thresholdPercent" }, (double)numDiskThreshold.Value);
                JsonUtil.SetPath(config, new string[] { "safety", "disk", "sampleCount" }, (int)numDiskSamples.Value);
                JsonUtil.SetPath(config, new string[] { "safety", "disk", "sampleIntervalMilliseconds" }, (int)numDiskInterval.Value);
                JsonUtil.SetPath(config, new string[] { "safety", "network", "enabled" }, chkNetworkEnabled.Checked);
                JsonUtil.SetPath(config, new string[] { "safety", "network", "probeUrls" }, SplitLines(txtNetworkUrls.Text).ToArray());
                JsonUtil.SetPath(config, new string[] { "safety", "compute", "processNames" }, SplitLines(txtComputeNames.Text).Select(delegate(string s) { return s.ToLowerInvariant(); }).ToArray());
                JsonUtil.SetPath(config, new string[] { "safety", "transfer", "processNames" }, SplitLines(txtTransferNames.Text).Select(delegate(string s) { return s.ToLowerInvariant(); }).ToArray());
                JsonUtil.SetPath(config, new string[] { "safety", "conflicts", "processNames" }, SplitLines(txtConflictNames.Text).Select(delegate(string s) { return s.ToLowerInvariant(); }).ToArray());
                JsonUtil.WriteObjectAtomic(backend.Runtime.ConfigPath, config);
                SetGeneralSaved("设置已保存，后台监控下一周期自动生效");
                SetHeaderStatus("设置已保存", false);
                return true;
            }
            catch (Exception ex)
            {
                MessageBox.Show(this, "保存设置失败：" + ex.Message, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Error);
                return false;
            }
        }

        private void RefreshHistory()
        {
            if (historyGrid == null) return;
            RuntimeInfo info = backend.Runtime;
            historyGrid.Rows.Clear();
            if (!info.Exists || !File.Exists(info.HistoryPath))
            {
                historySummaryLabel.Text = "暂无历史记录";
                return;
            }
            try
            {
                Dictionary<string, object> history = JsonUtil.ReadObject(info.HistoryPath);
                List<Dictionary<string, object>> entries = new List<Dictionary<string, object>>();
                object rawEntries;
                if (history.TryGetValue("entries", out rawEntries) && rawEntries is object[])
                {
                    foreach (object raw in (object[])rawEntries)
                    {
                        Dictionary<string, object> entry = raw as Dictionary<string, object>;
                        if (entry != null) entries.Add(entry);
                    }
                }
                int shown = 0;
                for (int i = entries.Count - 1; i >= 0 && shown < 200; i--, shown++)
                {
                    Dictionary<string, object> e = entries[i];
                    string status = JsonUtil.GetString(e, "status", "");
                    string statusText = status == "success" ? "成功" : (status == "failed" ? "失败" : (status == "skipped" ? "跳过" : status));
                    string fromVersion = JsonUtil.GetString(e, "fromVersion", "");
                    string targetVersion = status == "success" ? JsonUtil.GetString(e, "afterVersion", "") : JsonUtil.GetString(e, "toVersion", "");
                    string detail = JsonUtil.GetString(e, "reason", "");
                    if (status == "failed")
                    {
                        detail = (JsonUtil.GetString(e, "reasonCode", "") + " " + JsonUtil.GetString(e, "exitCodeHex", "")).Trim() + "  " + detail;
                    }
                    string fullTime = FormatTime(JsonUtil.GetAny(e, "timestampUtc", null));
                    string displayTime = fullTime.Length >= 16 ? fullTime.Substring(11, 5) : fullTime;
                    string softwareName = JsonUtil.GetString(e, "name", "");
                    int row = historyGrid.Rows.Add(displayTime, statusText, ShortenText(softwareName, 16), "→ " + ShortenText(targetVersion, 12), detail);
                    historyGrid.Rows[row].Cells[0].ToolTipText = fullTime;
                    historyGrid.Rows[row].Cells[2].ToolTipText = softwareName + "  " + JsonUtil.GetString(e, "packageId", "");
                    historyGrid.Rows[row].Cells[3].ToolTipText = fromVersion + " → " + targetVersion;
                    historyGrid.Rows[row].Cells[4].ToolTipText = detail + (string.IsNullOrEmpty(JsonUtil.GetString(e, "errorText", "")) ? "" : Environment.NewLine + JsonUtil.GetString(e, "errorText", ""));
                    Color color = status == "success" ? Theme.Success : (status == "failed" ? Theme.Danger : Theme.Muted);
                    historyGrid.Rows[row].Cells[1].Style.ForeColor = color;
                    historyGrid.Rows[row].Cells[1].Style.Font = Theme.Bold(8.5F);
                }
                historySummaryLabel.Text = "共 " + entries.Count + " 条记录，显示最近 " + shown + " 条";
            }
            catch (Exception ex)
            {
                historySummaryLabel.Text = "读取历史失败：" + ex.Message;
            }
        }

        private static string ShortenText(string value, int maxLength)
        {
            if (string.IsNullOrEmpty(value) || value.Length <= maxLength) return value ?? "";
            return value.Substring(0, Math.Max(1, maxLength - 1)) + "…";
        }

        private void RefreshLogs()
        {
            if (logBox == null) return;
            RuntimeInfo info = backend.Runtime;
            if (!info.Exists) { logBox.Text = ""; return; }
            try
            {
                string active = Path.Combine(info.LogsPath, "silentupdate.log");
                List<string> files = new List<string>();
                if (Directory.Exists(info.LogsPath))
                {
                    List<KeyValuePair<int, string>> rotated = new List<KeyValuePair<int, string>>();
                    foreach (string file in Directory.GetFiles(info.LogsPath, "silentupdate.log.*"))
                    {
                        int index;
                        if (int.TryParse(Path.GetExtension(file).TrimStart('.'), out index)) rotated.Add(new KeyValuePair<int, string>(index, file));
                    }
                    rotated.Sort(delegate(KeyValuePair<int, string> a, KeyValuePair<int, string> b) { return b.Key.CompareTo(a.Key); });
                    foreach (KeyValuePair<int, string> pair in rotated) files.Add(pair.Value);
                }
                if (File.Exists(active)) files.Add(active);
                List<string> all = new List<string>();
                foreach (string file in files)
                {
                    try { all.AddRange(File.ReadAllLines(file, Encoding.UTF8)); }
                    catch { }
                }
                int start = Math.Max(0, all.Count - 200);
                StringBuilder builder = new StringBuilder();
                for (int i = start; i < all.Count; i++) builder.AppendLine(all[i]);
                logBox.Text = builder.ToString();
                logBox.SelectionStart = 0;
                logBox.ScrollToCaret();
            }
            catch (Exception ex) { logBox.Text = "读取日志失败：" + ex.Message; }
        }

        private void RefreshAbout()
        {
            RuntimeInfo info = backend.Runtime;
            aboutVersionLabel.Text = "版本 " + AppEnvironment.AppVersion + "  ·  原生 .NET Framework 4.8 WinForms 托盘程序";
            aboutRuntimeLabel.Text = "运行目录：" + info.RootPath + "    后台版本：" + (string.IsNullOrEmpty(info.Version) ? "未安装" : info.Version);
            aboutTaskLabel.Text = "计划任务：" + AppEnvironment.TaskName;
            aboutExeLabel.Text = "托盘程序：" + AppEnvironment.CurrentExePath + "    自启副本：" + AppEnvironment.StableExePath;
        }

        private void ConfirmUninstall()
        {
            if (actionRunning) return;
            DialogResult answer = MessageBox.Show(this,
                "确定完整卸载 SilentUpdate 吗？" + Environment.NewLine + Environment.NewLine +
                "将移除计划任务、开机自启、命令入口、后台运行目录和托盘点。正在运行的安装程序不会被强制终止；如有安装未结束，卸载会安全中止。",
                "完整卸载 SilentUpdate", MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2);
            if (answer != DialogResult.Yes) return;
            actionRunning = true;
            SetActionButtonsEnabled(false);
            SetHeaderStatus("正在卸载", true);
            ThreadPool.QueueUserWorkItem(delegate
            {
                CliResult result = backend.UninstallBackend();
                Action applyUi = delegate
                {
                    actionRunning = false;
                    if (result.Success) { if (trayContext != null) trayContext.ExitApplication(); }
                    else
                    {
                        SetActionButtonsEnabled(true);
                        SetHeaderStatus("卸载未完成", false);
                        MessageBox.Show(this, string.IsNullOrEmpty(result.Combined) ? "卸载失败，退出码 " + result.ExitCode : result.Combined, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    }
                };
                if (trayContext != null) trayContext.PostToUi(applyUi);
                else try { BeginInvoke(applyUi); } catch { }
            });
        }

        private void OpenPath(string path)
        {
            try
            {
                if (string.IsNullOrEmpty(path)) return;
                if (!File.Exists(path) && !Directory.Exists(path)) Directory.CreateDirectory(path);
                Process.Start(new ProcessStartInfo("explorer.exe", "\"" + path + "\"") { UseShellExecute = true });
            }
            catch (Exception ex) { MessageBox.Show(this, ex.Message, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
        }

        private void OpenExternal(string url)
        {
            try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); }
            catch (Exception ex) { MessageBox.Show(this, ex.Message, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
        }

        public void AutomationSetIdleMinutes(decimal value) { numIdleMinutes.Value = Clamp(numIdleMinutes, value); }
        public void AutomationSetPackageTimeout(decimal value) { numPackageTimeout.Value = Clamp(numPackageTimeout, value); }
        public bool AutomationSaveSettings() { return SaveConfigSettings(); }
        public bool AutomationSaveUpdatePolicy() { SaveUpdatePolicy(); return updateSavedLabel.Text.Length > 0; }
    }
}
