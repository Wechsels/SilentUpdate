using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Threading;
using System.Windows.Forms;
using Data = System.Collections.Generic.Dictionary<string, object>;

namespace SilentUpdateTray
{
    internal partial class SettingsForm
    {
        private sealed class Field
        {
            public Control Input;
            public Action<object> Load;
            public Func<object> Value;
            public object Default;
            public string Initial;
        }

        private readonly Dictionary<string, Field> fields = new Dictionary<string, Field>();
        private readonly Dictionary<int, Label> saveNotes = new Dictionary<int, Label>();
        private readonly List<Canvas> editors = new List<Canvas>();
        private Canvas sheet;
        private int offset;
        private string loadedConfig;
        private bool loading;

        private void BuildEditors()
        {
            StartSheet(3);
            Group("启动与托盘");
            Toggle("tray.autoStart", "登录后自动启动", "同时启用后台监控计划任务。");
            Toggle("tray.hideTray", "隐藏托盘图标", "再次运行 SilentUpdate 即可打开此窗口。", false);
            Toggle("elevation.enabled", "以管理员权限运行更新", "开启后后台任务以管理员权限运行，可更新机器范围软件；保存时会请求 Windows 授权。", false);
            Group("自动维护时段");
            Toggle("schedule.window.enabled", "限制维护时段", "关闭时全天均可检查，手动维护不受时段限制。", false);
            Days();
            Time("schedule.window.start", "开始时间", "使用电脑的本地时间。", "22:00");
            Time("schedule.window.end", "结束时间", "早于开始时间时跨至次日。已开始的安装会继续。", "07:00");
            Group("检查频率");
            Number("monitor.idleThresholdMinutes", "空闲等待（分钟）", "最后一次键盘或鼠标输入后开始计时。", 30, 0, 1440);
            Number("monitor.intervalSeconds", "检查间隔（秒）", "监控空闲状态和待处理队列的频率。", 60, 1, 86400);
            Number("monitor.startupDelaySeconds", "启动延迟（秒）", "登录后等待系统就绪。", 5, 0, 86400);
            Number("schedule.maxPackagesPerRun", "单次更新上限", "0 表示不限。剩余项目留待下次处理。", 0, 0, 1000);

            StartSheet(4);
            Group("电源与活动");
            Toggle("safety.requireAcPower", "仅在接通电源时维护", "使用电池或无法确认电源状态时等待。");
            Toggle("safety.requireIdle", "仅在空闲时自动维护", "关闭后可能在使用电脑时启动更新。");
            Group("资源占用");
            Resource("cpu", "CPU", 30);
            Resource("disk", "磁盘", 80);
            Toggle("safety.memory.enabled", "检查可用内存", "可用内存低于下限时推迟更新。");
            Number("safety.memory.minimumAvailableMB", "可用内存下限（MB）", "", 2048, 0, 1048576);
            Group("网络与冲突");
            Toggle("safety.network.enabled", "检查网络", "在开始维护前确认软件源可以访问。");
            ListField("safety.network.probeUrls", "探测地址", "每行一个 HTTPS 地址。");
            Number("safety.network.timeoutSeconds", "连接超时（秒）", "", 8, 1, 300);
            string[] labels = { "计算任务", "文件传输", "安装冲突" };
            string[] paths = { "compute", "transfer", "conflicts" };
            for (int i = 0; i < paths.Length; i++)
            {
                Toggle("safety." + paths[i] + ".enabled", "检测" + labels[i], "检测到对应进程时推迟维护。");
                ListField("safety." + paths[i] + ".processNames", labels[i] + "进程", "每行一个进程名，省略 .exe。");
            }
            ListField("safety.conflicts.serviceNames", "冲突服务", "每行一个 Windows 服务名称。");
            Toggle("safety.conflicts.detectWingetCommandLine", "检测其他 WinGet 安装", "检查是否已有安装或卸载命令在执行。");

            StartSheet(5);
            Group("软件筛选");
            ListField("winget.includeIds", "仅更新这些 ID", "留空表示不限。每行一项，可使用 * 通配符。");
            ListField("winget.excludeIds", "排除这些 ID", "排除优先。每行一项，例如 Vendor.*。");
            ListField("winget.excludeNamePatterns", "排除名称或 ID", "每行一个正则表达式。");
            Group("来源与安装器");
            ListField("winget.sources", "启用来源", "每行一个已配置的 WinGet 来源。");
            ListField("winget.excludedSources", "排除来源", "默认排除 msstore。");
            Toggle("winget.onlyUserScope", "仅列出当前用户范围的候选", "关闭可放宽筛选。开启管理员模式后可更新机器范围软件。");
            Toggle("winget.skipUnknownScope", "跳过范围未知的软件", "无法判断用户或计算机范围时跳过。");
            Toggle("winget.skipUnsafeInstaller", "检查静默安装能力", "跳过无法确认能静默运行的安装器。");
            ListField("winget.allowedSilentInstallerTypes", "静默安装器类型", "每行一个类型。");
            ListField("interruption.safeCancelPackageIds", "允许请求关闭的 ID", "默认留空。中断时仅请求正常关闭。");
            Group("超时与重试");
            Number("winget.discoveryTimeoutSeconds", "发现超时（秒）", "", 180, 5, 7200);
            Number("winget.packageTimeoutMinutes", "单包超时（分钟）", "超时后等待进程退出，保留后续队列。", 45, 1, 1440);
            Number("schedule.retry.maxAttemptsPerDay", "每日尝试上限", "按软件分别计数。", 3, 1, 100);
            Number("schedule.retry.baseDelayMinutes", "首次重试等待（分钟）", "每次失败后，等待时间按倍数增加。", 180, 1, 43200);
            Number("schedule.retry.maxDelayMinutes", "最长重试等待（分钟）", "", 1440, 1, 43200);
            Number("schedule.retry.discoveryFailureDelayMinutes", "发现失败等待（分钟）", "", 30, 1, 43200);
            Group("记录保留");
            Number("history.maxEntries", "历史记录上限", "超过后优先移除最早的记录。", 1000, 1, 10000);
            Number("logging.maxFiles", "保留的旧日志文件数", "", 5, 1, 100);
            Number("logging.maxFileBytes", "日志大小上限（字节）", "到达上限时新建日志。", 2097152, 1024, 104857600);
            FinishSheet();
        }

        private void Resource(string key, string name, int threshold)
        {
            string prefix = "safety." + key + ".";
            Toggle(prefix + "enabled", "检查" + name + "占用", "平均占用达到上限时推迟维护。");
            Number(prefix + "thresholdPercent", name + "占用上限（%）", "", threshold, 0, 100);
            Number(prefix + "sampleCount", name + "采样次数", "", 3, 1, 60);
            Number(prefix + "sampleIntervalMilliseconds", name + "采样间隔（毫秒）", "", 1000, 10, 60000);
        }

        private void StartSheet(int index)
        {
            FinishSheet();
            offset = 0;
            var page = pages[index];
            var view = Place(page, new Canvas { AutoScroll = true }, 0, 0, 824, 534, Fill);
            editors.Add(view);
            sheet = Place(view, new Canvas(), 0, 0, 800, 1);
            Canvas content = sheet;
            view.Resize += delegate { content.Width = Math.Max(1, view.ClientSize.Width - SystemInformation.VerticalScrollBarWidth - P(6)); };
            var bottom = AnchorStyles.Bottom | AnchorStyles.Right;
            saveNotes[index] = Place(page, Theme.Label("", 13, Theme.Muted), 0, 554, 544, 42,
                AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right);
            ActionButton(page, "重新载入", "outline", null, ReloadEditors, 566, 556, 115, 40, bottom);
            ActionButton(page, "保存设置", "primary", "check", SaveSettings, 693, 556, 131, 40, bottom);
            page.Paint += delegate(object sender, PaintEventArgs e)
            {
                using (var line = new Pen(Theme.Line)) e.Graphics.DrawLine(line, 0, page.Height - P(56), page.Width, page.Height - P(56));
            };
        }

        private void FinishSheet()
        {
            if (sheet == null) return;
            sheet.Height = P(offset + 12);
            sheet = null;
        }

        private void Group(string text)
        {
            if (offset > 0) offset += 17;
            var label = Place(sheet, Theme.Label("  " + text, 14, Theme.Blue, true), 0, offset, 800, 38, Stretch);
            label.BackColor = Theme.Rail;
            offset += 40;
        }

        private void Row(string path, string label, string hint, Field field, int width, int height, bool wide = false)
        {
            fields.Add(path, field);
            int rowHeight = Math.Max(hint.Length == 0 ? 54 : 72, height + 26);
            var row = Place(sheet, new Canvas(), 0, offset, 800, rowHeight, Stretch);
            row.Paint += delegate(object sender, PaintEventArgs e)
            {
                using (var p = new Pen(Theme.Line)) e.Graphics.DrawLine(p, P(10), row.Height - 1, row.Width - P(10), row.Height - 1);
            };
            offset += rowHeight;
            int left = 800 - width - 13;
            var anchor = wide ? AnchorStyles.Top | AnchorStyles.Left : Stretch;
            Place(row, Theme.Label(label, 15, Theme.Ink), 10, hint.Length > 0 ? 10 : 0, left - 18, hint.Length > 0 ? 25 : rowHeight, anchor);
            if (hint.Length > 0)
                Place(row, Theme.Label(hint, 13, Theme.Muted), 10, 34, left - 25, 27, anchor);
            field.Input.AccessibleName = label;
            field.Input.AccessibleDescription = hint;
            Place(row, field.Input, left, (rowHeight - height) / 2, width, height, wide ? Stretch : RightTop);
        }

        private void Toggle(string key, string label, string hint, bool fallback = true)
        {
            var box = new Switch();
            box.CheckedChanged += Changed;
            Row(key, label, hint, new Field { Input = box, Default = fallback,
                Load = value => box.Checked = Convert.ToBoolean(value), Value = () => box.Checked }, 46, 26);
        }

        private void Number(string key, string label, string hint, int fallback, int min, int max)
        {
            var box = new NumericUpDown { Minimum = min, Maximum = max, TextAlign = HorizontalAlignment.Center,
                BorderStyle = BorderStyle.FixedSingle, Font = Theme.Face(15) };
            box.ValueChanged += Changed;
            Row(key, label, hint, new Field { Input = box, Default = fallback, Load = value =>
            {
                decimal n = Convert.ToDecimal(value);
                box.Minimum = Math.Min(min, n);
                box.Maximum = Math.Max(max, n);
                box.DecimalPlaces = n % 1 == 0 ? 0 : 2;
                box.Value = n;
            }, Value = () => box.Value }, 121, 29);
        }

        private static string[] Lines(string text)
        {
            return text.Split('\n').Select(s => s.Trim()).Where(s => s.Length > 0).ToArray();
        }

        private void ListField(string key, string label, string hint)
        {
            var box = new TextBox { Multiline = true, ScrollBars = ScrollBars.Vertical, AcceptsReturn = true,
                BorderStyle = BorderStyle.FixedSingle, BackColor = Theme.Rail, ForeColor = Theme.Ink };
            box.TextChanged += Changed;
            Row(key, label, hint, new Field { Input = box, Default = new object[0],
                Load = value => box.Lines = ((object[])value).Select(x => Convert.ToString(x)).ToArray(),
                Value = () => Lines(box.Text) }, 454, 86, true);
        }

        private void Time(string key, string label, string hint, string fallback)
        {
            var box = new DateTimePicker { Format = DateTimePickerFormat.Custom, CustomFormat = "HH:mm",
                ShowUpDown = true, Font = Theme.Face(15) };
            box.ValueChanged += Changed;
            Row(key, label, hint, new Field { Input = box, Default = fallback,
                Load = value => box.Value = DateTime.ParseExact((string)value, "HH:mm", System.Globalization.CultureInfo.InvariantCulture),
                Value = () => box.Value.ToString("HH:mm", System.Globalization.CultureInfo.InvariantCulture) }, 121, 30);
        }

        private void Days()
        {
            var panel = new Canvas { Size = new Size(P(330), P(34)) };
            var boxes = new CheckBox[7];
            for (int i = 0; i < 7; i++)
            {
                int day = (i + 1) % 7;
                var box = new CheckBox { Appearance = Appearance.Button, Text = "一二三四五六日"[i].ToString(), FlatStyle = FlatStyle.Flat,
                    TextAlign = ContentAlignment.MiddleCenter, ForeColor = Theme.Blue, BackColor = Color.White };
                box.AccessibleName = "周" + box.Text;
                box.FlatAppearance.CheckedBackColor = Theme.Selected;
                box.FlatAppearance.BorderColor = Theme.Line;
                box.CheckedChanged += Changed;
                boxes[day] = Place(panel, box, i * 47, 0, 43, 34);
            }
            Row("schedule.window.days", "允许开始的星期", "跨午夜时按开始日计算。", new Field { Input = panel, Default = new object[] { 1, 2, 3, 4, 5, 6, 0 },
                Load = value =>
                {
                    var days = ((object[])value).Select(x => Convert.ToInt32(x)).ToArray();
                    for (int i = 0; i < 7; i++) boxes[i].Checked = days.Contains(i);
                },
                Value = () => Enumerable.Range(0, 7).Where(i => boxes[i].Checked).ToArray() }, 330, 34);
        }

        private void Changed(object sender, EventArgs e)
        {
            if (!loading) Note("有未保存的更改。保存将应用所有设置页的修改。", Theme.Amber);
        }

        private void Note(string text, Color color)
        {
            foreach (var note in saveNotes.Values) { note.Text = text; note.ForeColor = color; }
        }

        private void ReloadEditors()
        {
            if (fields.Values.Any(f => f.Initial != JsonUtil.SerializePretty(f.Value())) &&
                MessageBox.Show(this, "重新载入会放弃所有设置页尚未保存的修改。继续吗？", "重新载入",
                    MessageBoxButtons.YesNo, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) != DialogResult.Yes) return;
            LoadEditors();
        }

        private void LoadEditors()
        {
            loading = true;
            loadedConfig = null;
            try
            {
                var source = File.ReadAllText(backend.Runtime.ConfigPath);
                var config = JsonUtil.ParseObject(source);
                if (config.Count == 0) throw new InvalidDataException("配置文件为空。");
                foreach (var pair in fields)
                {
                    var field = pair.Value;
                    object value = config;
                    foreach (var key in pair.Key.Split('.')) value = JsonUtil.GetAny(value as Data, key, null);
                    if (pair.Key == "tray.autoStart") value = traySettings.AutoStart;
                    if (pair.Key == "tray.hideTray") value = traySettings.HideTray;
                    field.Load(value ?? field.Default);
                    field.Initial = JsonUtil.SerializePretty(field.Value());
                }
                loadedConfig = source;
                Note("设置在下个监控周期生效。", Theme.Muted);
            }
            catch (Exception ex) { Note("无法载入配置：" + ex.Message, Theme.Red); }
            finally { loading = false; }
        }

        internal void SetAutoStart(bool value)
        {
            var field = fields["tray.autoStart"];
            loading = true;
            field.Load(value);
            field.Initial = JsonUtil.SerializePretty(value);
            loading = false;
        }

        private sealed class SaveOutcome
        {
            public bool Committed;
            public bool RolledBack;
            public string Error = "";
        }

        private static bool ReadElevationEnabled(Data config)
        {
            if (config == null) return false;
            var elevation = JsonUtil.GetDict(config, "elevation");
            return elevation != null && JsonUtil.GetBool(elevation, "enabled", false);
        }

        private TraySettings NextTraySettings()
        {
            return new TraySettings
            {
                AutoStart = (bool)fields["tray.autoStart"].Value(),
                HideTray = (bool)fields["tray.hideTray"].Value()
            };
        }

        private SaveOutcome SaveCore(Data candidate, TraySettings next)
        {
            SaveOutcome outcome = new SaveOutcome();
            var info = backend.Runtime;
            Data currentConfig;
            try { currentConfig = JsonUtil.ParseObject(loadedConfig ?? ""); }
            catch { currentConfig = new Data(); }
            bool oldElevation = ReadElevationEnabled(currentConfig);
            bool newElevation = ReadElevationEnabled(candidate);
            bool elevationChanged = oldElevation != newElevation;
            bool autoStartChanged = next.AutoStart != traySettings.AutoStart;
            bool needsElevation = elevationChanged || (oldElevation && autoStartChanged);
            bool needsAutoStart = !needsElevation && autoStartChanged;

            byte[] previousConfigBytes = FileSnapshot.ReadBytesOrNull(info.ConfigPath);
            byte[] previousTrayBytes = FileSnapshot.ReadBytesOrNull(AppEnvironment.SettingsPath);
            string writtenConfig = null;
            string writtenTray = null;
            bool configWritten = false;
            try
            {
                Persist(candidate);
                configWritten = true;
                writtenConfig = JsonUtil.SerializePretty(candidate);
                next.Save();
                writtenTray = next.ToJson();
            }
            catch (Exception ex)
            {
                if (configWritten && writtenConfig != null)
                {
                    FileSnapshot.RestoreIfUnchanged(info.ConfigPath, writtenConfig, previousConfigBytes);
                }
                outcome.Error = ex.Message;
                return outcome;
            }

            if (needsElevation)
            {
                CliResult result = null;
                try { result = backend.ApplyElevation(newElevation, delegate { }); }
                catch (Exception ex)
                {
                    result = new CliResult();
                    result.ExitCode = 1;
                    result.Error = ex.Message;
                }
                if (result == null || !result.Success)
                {
                    string message = result == null ? "应用管理员模式设置失败。" : result.Combined;
                    if (string.IsNullOrEmpty(message)) message = "应用管理员模式设置失败。";
                    bool configRestored = FileSnapshot.RestoreIfUnchanged(info.ConfigPath, writtenConfig, previousConfigBytes);
                    FileSnapshot.RestoreIfUnchanged(AppEnvironment.SettingsPath, writtenTray, previousTrayBytes);
                    try { backend.RefreshRuntime(); } catch { }
                    outcome.RolledBack = true;
                    outcome.Error = message + (configRestored ? "" : "（检测到配置已被外部修改，未覆盖外部内容。）");
                    return outcome;
                }
                outcome.Committed = true;
                try { backend.RefreshRuntime(); } catch { }
            }
            else
            {
                outcome.Committed = true;
                if (needsAutoStart)
                {
                    CliResult result = backend.ApplyAutoStart(next.AutoStart, delegate { });
                    if (!result.Success) outcome.Error = "开机自启设置未完全生效：" + result.Combined;
                }
            }
            return outcome;
        }

        private void SaveSettings()
        {
            if (busy || !ready) return;
            if (loadedConfig == null) { Warn("请先修复 config.json 并重新载入。"); return; }
            SetBusy(true, "正在验证设置…");
            foreach (var view in editors) view.Enabled = false;
            var candidate = Candidate();
            var next = NextTraySettings();
            ThreadPool.QueueUserWorkItem(delegate
            {
                SaveOutcome outcome = SaveCore(candidate, next);
                if (trayContext == null) return;
                trayContext.PostToUi(delegate
                {
                    foreach (var view in editors) view.Enabled = true;
                    SetBusy(false, "");
                    if (outcome.Committed)
                    {
                        traySettings = next;
                        trayContext.ApplyTraySettings(next);
                        backend.RefreshRuntime();
                        LoadEditors();
                        Note("设置已保存。下个监控周期生效。", Theme.Green);
                    }
                    else if (outcome.RolledBack)
                    {
                        trayContext.ApplyTraySettings(traySettings);
                        backend.RefreshRuntime();
                        LoadEditors();
                        Note("保存未完成，设置已还原。", Theme.Red);
                    }
                    if (!string.IsNullOrEmpty(outcome.Error))
                    {
                        string hint = ExplainValidationError(outcome.Error);
                        if (outcome.Committed) Note("已保存，请检查自启设置。", Theme.Red);
                        else if (!outcome.RolledBack) Note("保存未完成，请检查设置。", Theme.Red);
                        Warn(hint.Length > 0 ? hint + "\r\n\r\n" + outcome.Error : outcome.Error);
                    }
                    RefreshCurrent();
                });
            });
        }

        private string ExplainValidationError(string error)
        {
            if (!error.Contains("Invalid configuration:")) return "";
            foreach (var pair in fields)
            {
                if (!error.Contains(pair.Key)) continue;
                var input = pair.Value.Input;
                for (int i = 3; i <= 5; i++) if (pages[i].Contains(input)) SelectPage(i);
                input.Focus();
                string label = "“" + input.AccessibleName + "”";
                if (pair.Key == "schedule.window.days") return "请至少选择一个星期。";
                if (pair.Key.StartsWith("schedule.window.")) return "维护时段的开始时间和结束时间不能相同。";
                if (pair.Key == "schedule.retry.maxDelayMinutes") return "最长重试等待不能短于首次重试等待。";
                if (pair.Key == "winget.excludeNamePatterns") return label + "中有无效的正则表达式。";
                if (error.Contains("wildcard")) return "请检查" + label + "中的通配符和方括号。";
                if (error.Contains("at least one")) return label + "至少需要填写一项。";
                if (pair.Key == "safety.network.probeUrls") return "请为每个探测地址填写完整的 HTTP 或 HTTPS 网址。";
                return "请检查" + label + "的值。";
            }
            return "配置验证失败，请在“关于”中打开配置文件检查。";
        }

        private Data Candidate()
        {
            var config = JsonUtil.ParseObject(loadedConfig);
            foreach (var pair in fields)
            {
                if (pair.Key.StartsWith("tray.")) continue;
                var value = pair.Value.Value();
                if (JsonUtil.SerializePretty(value) != pair.Value.Initial)
                    JsonUtil.SetPath(config, pair.Key.Split('.'), value);
            }
            return config;
        }

        private void Persist(Data config)
        {
            var info = backend.Runtime;
            ConfigValidator.Validate(info, config);
            if (File.ReadAllText(info.ConfigPath) != loadedConfig)
                throw new IOException("配置文件已在其他位置修改。请先重新载入，再应用更改。");
            JsonUtil.WriteObjectAtomic(info.ConfigPath, config);
        }

        public string AutomationLastSaveError { get; private set; }
        public bool AutomationHasElevationField { get { return fields.ContainsKey("elevation.enabled"); } }
        public bool AutomationElevationEnabled { get { return fields.ContainsKey("elevation.enabled") && (bool)fields["elevation.enabled"].Value(); } }
        public bool AutomationAutoStartEnabled { get { return fields.ContainsKey("tray.autoStart") && (bool)fields["tray.autoStart"].Value(); } }
        public void AutomationSetIdleMinutes(decimal value) { ((NumericUpDown)fields["monitor.idleThresholdMinutes"].Input).Value = value; }
        public void AutomationSetPackageTimeout(decimal value) { ((NumericUpDown)fields["winget.packageTimeoutMinutes"].Input).Value = value; }
        public void AutomationSetElevation(bool value) { fields["elevation.enabled"].Load(value); }
        public void AutomationSetAutoStart(bool value) { fields["tray.autoStart"].Load(value); }
        public bool AutomationSaveSettings()
        {
            AutomationLastSaveError = "";
            if (loadedConfig == null) { AutomationLastSaveError = "config.json is not loaded."; return false; }
            var candidate = Candidate();
            var next = NextTraySettings();
            SaveOutcome outcome = SaveCore(candidate, next);
            AutomationLastSaveError = outcome.Error ?? "";
            if (outcome.Committed)
            {
                traySettings = next;
                if (trayContext != null) trayContext.ApplyTraySettings(next);
                backend.RefreshRuntime();
                LoadEditors();
                RefreshCurrent();
                return loadedConfig != null;
            }
            if (outcome.RolledBack)
            {
                if (trayContext != null) trayContext.ApplyTraySettings(traySettings);
                backend.RefreshRuntime();
                LoadEditors();
                RefreshCurrent();
            }
            return false;
        }
        public bool AutomationSaveUpdatePolicy() { return AutomationSaveSettings(); }

        internal void VerifyEditorFlows()
        {
            historySearch.Text = "Obsidian";
            historyFilter.SelectedIndex = 2;
            if (historyGrid.RowCount != 1 || recent.RowCount != 4)
                throw new InvalidDataException("Filtering or reading PowerShell history failed.");
            historySearch.Clear();
            historyFilter.SelectedIndex = 0;
            ShowPreview(JsonUtil.ParseObject("{\"All\":[{\"Name\":\"Sample\",\"Id\":\"Test.Sample\",\"Eligible\":true}]}"));
            if (queueGrid.RowCount != 1 || queueGrid.CurrentRow == null) throw new InvalidDataException("Preview row not selected.");
            StageExclusion();
            if (current != 5 || !Lines(fields["winget.excludeIds"].Input.Text).Contains("Test.Sample"))
                throw new InvalidDataException("Exclusion not staged.");
            fields["schedule.window.enabled"].Load(true);
            fields["schedule.window.days"].Load(new object[] { 1, 3, 5 });
            fields["schedule.maxPackagesPerRun"].Load(2);
            AutomationSaveSettings();
            var config = JsonUtil.ReadObject(backend.Runtime.ConfigPath);
            var schedule = JsonUtil.GetDict(config, "schedule");
            var window = JsonUtil.GetDict(schedule, "window");
            if (!JsonUtil.GetBool(window, "enabled", false) || string.Join(",", JsonUtil.GetStringList(window, "days")) != "1,3,5" ||
                JsonUtil.GetInt(schedule, "maxPackagesPerRun", 0) != 2 || !JsonUtil.GetStringList(JsonUtil.GetDict(config, "winget"), "excludeIds").Contains("Test.Sample"))
                throw new InvalidDataException("Policy changes did not survive validation and reload.");
            var invalid = Candidate();
            JsonUtil.SetPath(invalid, new[] { "schedule", "window", "end" }, "22:00");
            try { Persist(invalid); throw new InvalidDataException("Equal times were accepted."); }
            catch (InvalidOperationException) { }
            if (File.ReadAllText(backend.Runtime.ConfigPath) != loadedConfig)
                throw new InvalidDataException("Invalid candidate modified the live settings.");
            AutomationSetIdleMinutes(45);
            LoadEditors();
            if ((decimal)fields["monitor.idleThresholdMinutes"].Value() != 31)
                throw new InvalidDataException("Reload did not discard the unsaved change.");
            File.AppendAllText(backend.Runtime.ConfigPath, Environment.NewLine);
            try { Persist(Candidate()); }
            catch (IOException) { return; }
            throw new InvalidDataException("An external configuration change was silently overwritten.");
        }
    }

    internal sealed class Switch : CheckBox
    {
        public Switch()
        {
            AutoSize = false;
            Cursor = Cursors.Hand;
            SetStyle(ControlStyles.Opaque, false);
            SetStyle(ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer, true);
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics;
            g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
            using (var path = Theme.Round(new RectangleF(1, 1, Width - 2, Height - 2), Height / 2f))
            using (var brush = new SolidBrush(Enabled && Checked ? Theme.Blue : Theme.Muted))
                g.FillPath(brush, path);
            int pad = Theme.P(4);
            g.FillEllipse(Brushes.White, Checked ? Width - Height + pad : pad, pad, Height - pad * 2, Height - pad * 2);
            if (Focused && ShowFocusCues) ControlPaint.DrawFocusRectangle(g, ClientRectangle);
        }
    }
}
