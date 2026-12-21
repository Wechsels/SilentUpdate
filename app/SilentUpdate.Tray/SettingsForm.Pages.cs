using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Data = System.Collections.Generic.Dictionary<string, object>;

namespace SilentUpdateTray
{
    internal partial class SettingsForm
    {
        private DataGridView recent, historyGrid, queueGrid;
        private TextBox historySearch, logBox;
        private ComboBox historyFilter;
        private Label historyCount, queueNote, aboutInfo;
        private CommandButton queueTab, previewTab;
        private DateTime historyStamp, previewTime;
        private bool showPreview;
        private List<Data> history = new List<Data>();
        private List<Data> preview = new List<Data>();
        private string queueSignature;
        private const string Home = "https://github.com/Wechsels/SilentUpdate";

        private static IEnumerable<Data> Items(Data data, string key)
        {
            return (JsonUtil.GetAny(data, key, null) as object[] ?? new object[0]).OfType<Data>();
        }

        private DataGridView MakeGrid(Canvas page, int top, int height, string[] names, params int[] weights)
        {
            var grid = new DataGridView
            {
                ReadOnly = true, RowHeadersVisible = false, MultiSelect = false,
                SelectionMode = DataGridViewSelectionMode.FullRowSelect, BorderStyle = BorderStyle.None,
                AllowUserToAddRows = false, AllowUserToDeleteRows = false, AllowUserToResizeRows = false,
                EnableHeadersVisualStyles = false, BackgroundColor = Color.White, GridColor = Theme.Line,
                ColumnHeadersBorderStyle = DataGridViewHeaderBorderStyle.None, CellBorderStyle = DataGridViewCellBorderStyle.SingleHorizontal,
                ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.DisableResizing,
                ColumnHeadersHeight = P(36), AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill,
                AccessibleName = page.AccessibleName + "列表"
            };
            grid.RowTemplate.Height = P(46);
            grid.ColumnHeadersDefaultCellStyle = new DataGridViewCellStyle
            {
                BackColor = Theme.Rail, ForeColor = Theme.Muted, Font = Theme.Face(13),
                SelectionBackColor = Theme.Rail, SelectionForeColor = Theme.Muted, Padding = new Padding(P(10), 0, 0, 0)
            };
            grid.DefaultCellStyle = new DataGridViewCellStyle
            {
                Font = Theme.Face(14), ForeColor = Theme.Ink, BackColor = Color.White, SelectionBackColor = Theme.Selected,
                SelectionForeColor = Theme.Ink, Padding = new Padding(P(9), 0, 0, 0)
            };
            for (int i = 0; i < names.Length; i++)
            {
                grid.Columns.Add(new DataGridViewTextBoxColumn { HeaderText = names[i], FillWeight = weights[i],
                    MinimumWidth = P(60), SortMode = DataGridViewColumnSortMode.NotSortable });
            }
            grid.CellDoubleClick += delegate(object sender, DataGridViewCellEventArgs e) { if (e.RowIndex >= 0) Inspect(grid.Rows[e.RowIndex]); };
            grid.KeyDown += delegate(object sender, KeyEventArgs e)
            {
                if (e.KeyCode == Keys.Enter && grid.CurrentRow != null)
                {
                    e.Handled = true;
                    Inspect(grid.CurrentRow);
                }
            };
            grid.Paint += delegate(object sender, PaintEventArgs e)
            {
                if (grid.Rows.Count > 0) return;
                var box = new Rectangle(0, grid.ColumnHeadersHeight, grid.Width, Math.Min(P(110), grid.Height - grid.ColumnHeadersHeight));
                TextRenderer.DrawText(e.Graphics, grid.Tag as string ?? "暂无记录", Theme.Face(14), box, Theme.Muted,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak);
            };
            return Place(page, grid, 0, top, 824, height, Fill);
        }

        private void Inspect(DataGridViewRow row)
        {
            var item = row.Tag as Data;
            if (item == null) return;
            using (var dialog = new Form { Text = JsonUtil.GetString(item, "Name", "详情"), StartPosition = FormStartPosition.CenterParent,
                ClientSize = new Size(P(620), P(400)), MinimumSize = new Size(P(400), P(260)), ShowIcon = false })
            {
                dialog.Controls.Add(new TextBox { Dock = DockStyle.Fill, Font = Theme.Face(14), BackColor = Color.White,
                    Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Text = JsonUtil.SerializePretty(item) });
                dialog.ShowDialog(this);
            }
        }

        private void BuildQueue()
        {
            Canvas page = pages[1];
            queueTab = Place(page, new CommandButton("待处理", "tab", null, delegate { SwitchQueue(false); }), 0, 0, 82, 39);
            previewTab = Place(page, new CommandButton("检查结果", "tab", null, delegate { SwitchQueue(true); }), 90, 0, 94, 39);
            queueTab.Selected = true;
            ActionButton(page, "加入排除列表", "outline", null, StageExclusion, 539, 0, 135, 38, RightTop);
            ActionButton(page, "检查更新", "primary", "search", TriggerCheck, 686, 0, 138, 38, RightTop);
            queueNote = Place(page, Theme.Label("", 13, Theme.Muted), 0, 51, 824, 37, Stretch);
            queueGrid = MakeGrid(page, 98, 500, new[] { "软件", "当前版本", "目标版本", "状态", "说明" }, 27, 17, 17, 13, 26);
        }

        private void ShowPreview(Data plan)
        {
            previewTime = DateTime.Now;
            preview = Items(plan, "All").ToList();
            SelectPage(1);
            SwitchQueue(true);
            string warning = JsonUtil.GetString(plan, "DiscoveryErrorText", "");
            if (!string.IsNullOrWhiteSpace(warning)) Warn("部分软件源检查失败，仅显示可用结果。\r\n" + warning);
        }

        private void SwitchQueue(bool check)
        {
            showPreview = check;
            queueTab.Selected = !check;
            previewTab.Selected = check;
            queueTab.Invalidate();
            previewTab.Invalidate();
            queueSignature = null;
            ShowQueue(check ? preview : Items(Read(backend.Runtime.StatePath), "queue").ToList());
        }

        private void ShowQueue(List<Data> rows)
        {
            string signature = JsonUtil.SerializePretty(rows);
            if (signature == queueSignature) return;
            queueSignature = signature;
            queueGrid.Rows.Clear();
            queueGrid.Tag = !showPreview ? "当前没有待处理的更新" : previewTime == default(DateTime) ? "点击“检查更新”预览可更新软件" : "未发现可更新的软件";
            int eligible = 0;
            foreach (var item in rows)
            {
                bool can = JsonUtil.GetBool(item, "Eligible", false);
                bool failed = JsonUtil.GetString(item, "Status", "") == "failed";
                if (can) eligible++;
                string reason = showPreview ? JsonUtil.GetString(item, "Reason", "") :
                    failed ? "重试  " + LocalTime(item, "NextEligibleAtUtc") : JsonUtil.GetString(item, "Source", "winget");
                string state = showPreview ? (can ? "可更新" : "跳过") : (failed ? "待重试" : "排队中");
                int index = queueGrid.Rows.Add(JsonUtil.GetString(item, "Name", ""), JsonUtil.GetString(item, showPreview ? "Version" : "FromVersion", "—"),
                    JsonUtil.GetString(item, showPreview ? "Available" : "ToVersion", "—"), state, reason);
                var row = queueGrid.Rows[index];
                row.Tag = item;
                row.Cells[0].ToolTipText = JsonUtil.GetString(item, "Id", "");
                row.Cells[3].Style.ForeColor = showPreview ? (can ? Theme.Green : Theme.Muted) : (failed ? Theme.Amber : Theme.Blue);
                row.Cells[4].ToolTipText = reason;
            }
            queueNote.Text = !showPreview ? "共 " + rows.Count + " 项。双击查看详情，选中软件后可将其加入排除列表。" :
                previewTime == default(DateTime) ? "检查只预览更新，不安装软件，也不会改变队列。" :
                previewTime.ToString("HH:mm") + "  检查完成   ·   " + eligible + " 可更新，" + (rows.Count - eligible) + " 跳过。此预览不会改变维护队列。";
            queueGrid.Invalidate();
        }

        private void StageExclusion()
        {
            if (queueGrid.CurrentRow == null) { Warn("请先选中要排除的软件。"); return; }
            string id = JsonUtil.GetString(queueGrid.CurrentRow.Tag as Data, "Id", "");
            if (string.IsNullOrWhiteSpace(id) || id.IndexOfAny("*?[]\r\n".ToCharArray()) >= 0) { Warn("软件 ID 无效，请手动设置排除项。"); return; }
            var box = (TextBox)fields["winget.excludeIds"].Input;
            if (!Lines(box.Text).Contains(id, StringComparer.OrdinalIgnoreCase))
                box.Text = (box.Text.TrimEnd() + Environment.NewLine + id).Trim();
            SelectPage(5);
            box.Focus();
            box.Select(box.Text.IndexOf(id, StringComparison.OrdinalIgnoreCase), id.Length);
            box.ScrollToCaret();
            saveNotes[5].Text = "请确认排除列表，保存后生效。";
        }

        private void BuildHistory()
        {
            var page = pages[2];
            Place(page, Theme.Label("查找软件", 14, Theme.Muted), 0, 1, 72, 34);
            historySearch = Place(page, new TextBox { AccessibleName = "软件名称或 ID" }, 80, 5, 216, 30);
            historyFilter = Place(page, new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, AccessibleName = "更新结果" }, 312, 4, 122, 32);
            historyFilter.Items.AddRange(new string[] { "全部结果", "成功", "失败", "跳过" });
            historyFilter.SelectedIndex = 0;
            historyCount = Place(page, Theme.Label("", 13, Theme.Muted), 449, 0, 232, 35, Stretch);
            Place(page, new CommandButton("导出 JSON", "outline", null, ExportHistory), 700, 0, 124, 35, RightTop);
            historyGrid = MakeGrid(page, 51, 314, new[] { "软件", "版本变化", "结果", "时间", "说明" }, 24, 25, 10, 19, 22);
            historySearch.TextChanged += delegate { FilterHistory(); };
            historyFilter.SelectedIndexChanged += delegate { FilterHistory(); };
            Place(page, Theme.Label("运行日志", 17, Theme.Ink, true), 0, 386, 130, 35, AnchorStyles.Bottom | AnchorStyles.Left);
            Place(page, new CommandButton("打开日志目录", "link", null, delegate { Open(backend.Runtime.LogsPath); }),
                699, 386, 125, 35, AnchorStyles.Right | AnchorStyles.Bottom);
            logBox = Place(page, new TextBox { ReadOnly = true, Multiline = true, ScrollBars = ScrollBars.Both, WordWrap = false,
                BackColor = Theme.Rail, ForeColor = Theme.Ink, Font = new Font("Consolas", P(13), GraphicsUnit.Pixel),
                BorderStyle = BorderStyle.None, AccessibleName = "最近 200 行运行日志" }, 0, 434, 824, 164, AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right);
        }

        private void RefreshHistory()
        {
            string path = backend.Runtime.HistoryPath;
            historyStamp = File.GetLastWriteTimeUtc(path);
            recent.Rows.Clear();
            try
            {
                history = Items(JsonUtil.ReadObject(path), "entries").Reverse().ToList();
                recent.Tag = "尚无更新记录。点击“检查更新”查看可用版本。";
                foreach (var item in history.Take(10)) AddHistoryRow(recent, item);
                recent.ClearSelection();
                FilterHistory();
            }
            catch (Exception ex)
            {
                history.Clear();
                historyGrid.Rows.Clear();
                recent.Tag = historyGrid.Tag = "无法读取历史：" + ex.Message;
            }
        }

        private void FilterHistory()
        {
            string query = historySearch.Text.Trim();
            string filter = new[] { "", "success", "failed", "skipped" }[historyFilter.SelectedIndex];
            historyGrid.Rows.Clear();
            foreach (var item in history)
            {
                if (filter.Length > 0 && JsonUtil.GetString(item, "Status", "") != filter) continue;
                string key = JsonUtil.GetString(item, "Name", "") + " " + JsonUtil.GetString(item, "PackageId", "");
                if (key.IndexOf(query, StringComparison.OrdinalIgnoreCase) >= 0) AddHistoryRow(historyGrid, item);
            }
            historyCount.Text = historyGrid.Rows.Count + " / " + history.Count + " 条";
            historyGrid.Tag = history.Count == 0 ? "尚无更新记录" : "没有匹配的记录";
            historyGrid.ClearSelection();
            historyGrid.Invalidate();
        }

        private static void AddHistoryRow(DataGridView grid, Data item)
        {
            string raw = JsonUtil.GetString(item, "Status", "");
            string label = raw == "success" ? "成功" : raw == "failed" ? "失败" : raw == "skipped" ? "跳过" : raw;
            string to = JsonUtil.GetString(item, "AfterVersion", "");
            if (raw != "success" || to.Length == 0) to = JsonUtil.GetString(item, "ToVersion", "—");
            string reason = JsonUtil.GetString(item, "Reason", "") + " " + JsonUtil.GetString(item, "ErrorText", "");
            int idx = grid.Rows.Add(JsonUtil.GetString(item, "Name", ""), JsonUtil.GetString(item, "FromVersion", "—") + "  →  " + to,
                label, LocalTime(item, "TimestampUtc"));
            var row = grid.Rows[idx];
            row.Tag = item;
            row.Cells[0].ToolTipText = JsonUtil.GetString(item, "PackageId", "");
            row.Cells[2].Style.ForeColor = raw == "success" ? Theme.Green : raw == "failed" ? Theme.Red : Theme.Muted;
            row.Cells[2].ToolTipText = reason;
            row.Cells[3].Style.ForeColor = Theme.Muted;
            if (grid.ColumnCount > 4) row.Cells[4].Value = reason;
        }

        private void ExportHistory()
        {
            using (var dialog = new SaveFileDialog { Filter = "JSON (*.json)|*.json", FileName = "SilentUpdate-history.json" })
            {
                if (dialog.ShowDialog(this) != DialogResult.OK) return;
                try { JsonUtil.WriteObjectAtomic(dialog.FileName, historyGrid.Rows.Cast<DataGridViewRow>().Select(row => row.Tag).ToArray()); }
                catch (Exception ex) { Warn(ex.Message); }
            }
        }

        private void RefreshLogs()
        {
            try
            {
                string path = Path.Combine(backend.Runtime.LogsPath, "silentupdate.log");
                var lines = new List<string>();
                int count = JsonUtil.GetInt(JsonUtil.GetDict(Read(backend.Runtime.ConfigPath), "logging"), "maxFiles", 5);
                for (int i = 0; i <= Math.Min(100, count) && lines.Count < 200; i++)
                {
                    string file = i == 0 ? path : path + "." + i;
                    if (!File.Exists(file)) continue;
                    var tail = new Queue<string>();
                    foreach (var line in File.ReadLines(file, Encoding.UTF8)) { tail.Enqueue(line); if (tail.Count > 200) tail.Dequeue(); }
                    lines.InsertRange(0, tail.Skip(Math.Max(0, tail.Count + lines.Count - 200)));
                }
                logBox.Lines = lines.ToArray();
                if (lines.Count == 0) return;
                logBox.SelectionStart = Math.Max(0, logBox.GetFirstCharIndexFromLine(lines.Count - 1));
                logBox.ScrollToCaret();
            }
            catch (Exception ex) { logBox.Text = "读取日志失败：" + ex.Message; }
        }

        private void BuildAbout()
        {
            var page = pages[6];
            page.Paint += delegate(object sender, PaintEventArgs e) { Brand.Draw(e.Graphics, 0, P(9), P(58)); };
            Place(page, Theme.Label("SilentUpdate   " + AppEnvironment.AppVersion, 22, Theme.Ink, true), 74, 4, 620, 37);
            Place(page, Theme.Label("Windows 桌面应用更新工具   ·   MIT License", 14, Theme.Muted), 75, 40, 540, 28);
            Place(page, new CommandButton("项目主页", "outline", null, delegate { Open(Home); }), 0, 94, 115, 36);
            Place(page, new CommandButton("查看新版", "outline", null, delegate { Open(Home + "/releases/latest"); }), 128, 94, 115, 36);
            Place(page, new CommandButton("反馈问题", "outline", null, delegate { Open(Home + "/issues"); }), 256, 94, 115, 36);
            Place(page, Theme.Label("本机部署", 18, Theme.Ink, true), 0, 160, 300, 36);
            aboutInfo = Place(page, Theme.Label("", 14, Theme.Muted), 0, 200, 824, 120, Stretch);
            Place(page, new CommandButton("运行目录", "outline", null, delegate { Open(backend.Runtime.RootPath); }), 0, 322, 115, 36);
            Place(page, new CommandButton("编辑配置", "outline", null, delegate { Open(backend.Runtime.ConfigPath); }), 128, 322, 115, 36);
            ActionButton(page, "完整卸载", "danger", null, ConfirmUninstall, 0, 399, 115, 38);
            Place(page, Theme.Label("将删除本机的配置、队列、历史和日志。", 13, Theme.Muted), 130, 399, 470, 38);
        }

        private void RefreshAbout()
        {
            var info = backend.Runtime;
            aboutInfo.Text = "后台版本    " + info.Version + "     ·     计划任务    " + info.TaskName +
                "\r\n管理员模式    " + (backend.IsElevationEnabled() ? "已开启" : "未开启") +
                "     ·     当前进程    " + (ElevationHelper.IsProcessElevated() ? "已提权" : "标准权限") +
                "\r\n运行目录    " + info.RootPath + "\r\n托盘程序    " + AppEnvironment.CurrentExePath +
                "\r\n自启副本    " + AppEnvironment.StableExePath;
        }

        private void Open(string path)
        {
            try
            {
                if (path == backend.Runtime.ConfigPath)
                    Process.Start(Path.Combine(Environment.SystemDirectory, "notepad.exe"), BackendService.Quote(path));
                else Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
            }
            catch (Exception ex) { Warn(ex.Message); }
        }

        private void ConfirmUninstall()
        {
            if (busy || MessageBox.Show(this, "将删除计划任务、命令入口、自启副本、配置、队列、历史和日志。请先备份需要保留的内容。\r\n\r\n确定继续卸载？",
                "卸载 SilentUpdate", MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.Yes) return;
            SetBusy(true, "正在卸载…");
            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    var result = backend.UninstallBackend();
                    if (!result.Success) throw new Exception(result.Combined);
                    trayContext.PostToUi(trayContext.ExitApplication);
                }
                catch (Exception ex) { trayContext.PostToUi(delegate { SetBusy(false, "卸载未完成"); Warn(ex.Message); }); }
            });
        }
    }
}
