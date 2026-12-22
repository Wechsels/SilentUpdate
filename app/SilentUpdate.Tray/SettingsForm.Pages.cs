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
        private Label historyCount, queueNote, queueSelection, queueProgress, aboutInfo;
        private CommandButton queueTab, previewTab, queueUpdateButton;
        private CheckBox queueSelectAll;
        private DateTime historyStamp, previewTime;
        private bool showPreview;
        private List<Data> history = new List<Data>();
        private List<Data> preview = new List<Data>();
        private string queueSignature;
        private readonly HashSet<string> queueChecked = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private readonly HashSet<string> previewChecked = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private bool suppressQueueCheck;
        private string queueNotice = "";
        private string logSignature = "";
        private string aboutCopyText = "";
        private List<Data> currentQueueRows = new List<Data>();
        private string previewDiscoveryNotice = "";
        private string previewDiscoveryDetail = "";
        private const string Home = "https://github.com/Wechsels/SilentUpdate";
        private static readonly string[] HistoryStatusFilters = { "", "success", "failed", "skipped" };

        private static IEnumerable<Data> Items(Data data, string key)
        {
            return (JsonUtil.GetAny(data, key, null) as object[] ?? new object[0]).OfType<Data>();
        }

        private DataGridView MakeGrid(Canvas page, int top, int height, string[] names, params int[] weights)
        {
            return MakeGrid(page, top, height, names, false, weights);
        }

        private DataGridView MakeGrid(Canvas page, int top, int height, string[] names, bool selectable, params int[] weights)
        {
            var grid = new DataGridView
            {
                ReadOnly = !selectable, RowHeadersVisible = false, MultiSelect = false,
                SelectionMode = DataGridViewSelectionMode.FullRowSelect, BorderStyle = BorderStyle.None,
                AllowUserToAddRows = false, AllowUserToDeleteRows = false, AllowUserToResizeRows = false,
                EnableHeadersVisualStyles = false, BackgroundColor = Theme.Surface, GridColor = Theme.Line,
                ColumnHeadersBorderStyle = DataGridViewHeaderBorderStyle.None, CellBorderStyle = DataGridViewCellBorderStyle.SingleHorizontal,
                ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.DisableResizing,
                ColumnHeadersHeight = P(36), AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill,
                AccessibleName = page.AccessibleName + "列表"
            };
            if (selectable)
            {
                grid.EditMode = DataGridViewEditMode.EditOnEnter;
                var check = new DataGridViewCheckBoxColumn
                {
                    HeaderText = "", AutoSizeMode = DataGridViewAutoSizeColumnMode.None, Width = P(44),
                    MinimumWidth = P(40), ReadOnly = false, SortMode = DataGridViewColumnSortMode.NotSortable,
                    ThreeState = false
                };
                check.HeaderCell.ToolTipText = "勾选要升级的软件";
                check.DefaultCellStyle = new DataGridViewCellStyle
                {
                    Alignment = DataGridViewContentAlignment.MiddleCenter, BackColor = Theme.Surface,
                    SelectionBackColor = Theme.Selected, SelectionForeColor = Theme.Ink
                };
                grid.Columns.Add(check);
                grid.CurrentCellDirtyStateChanged += delegate
                {
                    if (grid.IsCurrentCellDirty && grid.CurrentCell is DataGridViewCheckBoxCell)
                        grid.CommitEdit(DataGridViewDataErrorContexts.Commit);
                };
            }
            grid.RowTemplate.Height = P(46);
            grid.ColumnHeadersDefaultCellStyle = new DataGridViewCellStyle
            {
                BackColor = Theme.Rail, ForeColor = Theme.Muted, Font = Theme.Face(13),
                SelectionBackColor = Theme.Rail, SelectionForeColor = Theme.Muted, Padding = new Padding(P(10), 0, 0, 0)
            };
            grid.DefaultCellStyle = new DataGridViewCellStyle
            {
                Font = Theme.Face(14), ForeColor = Theme.Ink, BackColor = Theme.Surface, SelectionBackColor = Theme.Selected,
                SelectionForeColor = Theme.Ink, Padding = new Padding(P(9), 0, 0, 0)
            };
            for (int i = 0; i < names.Length; i++)
            {
                grid.Columns.Add(new DataGridViewTextBoxColumn
                {
                    HeaderText = names[i], FillWeight = weights[i], MinimumWidth = P(60),
                    SortMode = DataGridViewColumnSortMode.NotSortable, ReadOnly = true
                });
            }
            if (selectable && grid.Columns.Count > 0 && grid.Columns[0] is DataGridViewCheckBoxColumn)
            {
                DataGridViewColumn checkColumn = grid.Columns[0];
                layoutExtras.Add(delegate
                {
                    if (grid.IsDisposed || checkColumn == null) return;
                    int width = P(44);
                    int min = P(40);
                    if (checkColumn.MinimumWidth != min) checkColumn.MinimumWidth = min;
                    if (checkColumn.Width != width) checkColumn.Width = width;
                });
            }
            grid.CellDoubleClick += delegate(object sender, DataGridViewCellEventArgs e)
            {
                if (e.RowIndex >= 0 && !(selectable && e.ColumnIndex == 0)) Inspect(grid.Rows[e.RowIndex]);
            };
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
                dialog.Controls.Add(new TextBox { Dock = DockStyle.Fill, Font = Theme.Face(14), BackColor = Theme.Surface,
                    ForeColor = Theme.Ink, Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Text = JsonUtil.SerializePretty(item) });
                Theme.ApplyTheme(dialog);
                dialog.ShowDialog(this);
            }
        }

        private static bool IsAsciiLetterOrDigit(char c)
        {
            return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
        }

        private static bool TryNormalizePackageId(string raw, out string id)
        {
            id = "";
            if (string.IsNullOrEmpty(raw) || raw.Length > 200) return false;
            if (!IsAsciiLetterOrDigit(raw[0])) return false;
            for (int i = 1; i < raw.Length; i++)
            {
                char c = raw[i];
                if (!IsAsciiLetterOrDigit(c) && c != '.' && c != '_' && c != '-' && c != '+') return false;
            }
            id = raw;
            return true;
        }

        private static string DescribeInvalidId(string raw)
        {
            if (string.IsNullOrEmpty(raw)) return "(空)";
            var builder = new StringBuilder();
            foreach (char c in raw)
            {
                if (builder.Length >= 60) { builder.Append('…'); break; }
                builder.Append(c < 0x20 || c == 0x7f ? '?' : c);
            }
            return builder.ToString();
        }

        internal static bool TryBuildSelectedUpdateCommand(IEnumerable<string> ids, out string command, out string error)
        {
            command = "";
            error = "";
            var selected = new List<string>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (ids != null)
            {
                foreach (string raw in ids)
                {
                    string id;
                    if (!TryNormalizePackageId(raw, out id))
                    {
                        error = "软件 ID 无效或不安全，已拒绝执行：" + DescribeInvalidId(raw);
                        return false;
                    }
                    if (seen.Add(id)) selected.Add(id);
                }
            }
            if (selected.Count == 0)
            {
                error = "请先勾选要升级的软件。";
                return false;
            }
            if (selected.Count > 200)
            {
                error = "一次最多选择 200 项升级。";
                return false;
            }
            var builder = new StringBuilder("update");
            foreach (string id in selected) builder.Append(" --id ").Append(id);
            builder.Append(" --json");
            command = builder.ToString();
            return true;
        }

        private static string GetQueueItemId(Data item)
        {
            if (item == null) return "";
            return JsonUtil.GetString(item, "Id", JsonUtil.GetString(item, "PackageId", ""));
        }

        private static bool IsEligiblePreviewItem(Data item)
        {
            if (item == null) return false;
            return JsonUtil.GetBool(item, "Eligible", false) ||
                string.Equals(JsonUtil.GetString(item, "Status", ""), "eligible", StringComparison.OrdinalIgnoreCase);
        }

        private static string QueueRowKey(Data item, bool previewMode)
        {
            if (item == null) return "";
            string id = GetQueueItemId(item);
            string normalized;
            if (TryNormalizePackageId(id, out normalized)) id = normalized;
            string source = (JsonUtil.GetString(item, "Source", "") ?? "").Trim();
            string from = previewMode
                ? JsonUtil.GetString(item, "Version", "")
                : JsonUtil.GetString(item, "FromVersion", JsonUtil.GetString(item, "Version", ""));
            string to = previewMode
                ? JsonUtil.GetString(item, "Available", "")
                : JsonUtil.GetString(item, "ToVersion", JsonUtil.GetString(item, "Available", ""));
            return id + "\u001f" + source + "\u001f" + from + "\u001f" + to;
        }

        private string DescribeSkipReason(Data item)
        {
            string reason = (JsonUtil.GetString(item, "Reason", "") ?? "").Trim();
            if (reason.Length == 0)
            {
                string code = (JsonUtil.GetString(item, "ReasonCode", "") ?? "").Trim();
                if (code.Length > 0)
                {
                    reason = (JsonUtil.GetString(messages, "reason." + code, "") ?? "").Trim();
                    if (reason.Length == 0) reason = code;
                }
            }
            return reason.Length == 0 ? "未满足更新条件" : reason;
        }

        private string QueueItemErrorText(Data item)
        {
            if (item == null) return "";
            string text = (JsonUtil.GetString(item, "LastErrorText", "") ?? "").Trim();
            if (text.Length == 0) text = (JsonUtil.GetString(item, "ReasonText", "") ?? "").Trim();
            if (text.Length == 0)
            {
                string code = (JsonUtil.GetString(item, "LastErrorCode", "") ?? "").Trim();
                if (code.Length == 0) code = (JsonUtil.GetString(item, "ErrorCode", "") ?? "").Trim();
                if (code.Length == 0) code = (JsonUtil.GetString(item, "ReasonCode", "") ?? "").Trim();
                if (code.Length == 0) code = (JsonUtil.GetString(item, "Reason", "") ?? "").Trim();
                text = ReasonLabel(code);
            }
            return text;
        }

        private HashSet<string> ActiveCheckedKeys()
        {
            return showPreview ? previewChecked : queueChecked;
        }

        private void ClearQueueChecks()
        {
            queueChecked.Clear();
            previewChecked.Clear();
            if (queueGrid != null)
            {
                suppressQueueCheck = true;
                try
                {
                    if (queueGrid.IsCurrentCellInEditMode) queueGrid.EndEdit();
                    foreach (DataGridViewRow row in queueGrid.Rows)
                    {
                        if (row.Cells.Count > 0) row.Cells[0].Value = false;
                    }
                }
                finally { suppressQueueCheck = false; }
            }
            UpdateQueueSelectionState();
        }

        private void BuildQueue()
        {
            Canvas page = pages[1];
            queueTab = Place(page, new CommandButton("待处理", "tab", null, delegate { SwitchQueue(false); }), 0, 0, 82, 39);
            previewTab = Place(page, new CommandButton("检查结果", "tab", null, delegate { SwitchQueue(true); }), 90, 0, 94, 39);
            queueTab.Selected = true;
            ActionButton(page, "加入排除列表", "outline", null, StageExclusion, 420, 0, 120, 38, RightTop);
            ActionButton(page, "检查更新", "outline", "search", TriggerCheck, 550, 0, 124, 38, RightTop);
            queueUpdateButton = ActionButton(page, "升级选中项", "primary", "play", TriggerSelectedQueueUpdate, 684, 0, 140, 38, RightTop);
            queueSelectAll = Place(page, new CheckBox
            {
                Text = "全选可更新", AutoSize = false, ThreeState = true, AutoCheck = false,
                FlatStyle = FlatStyle.Flat, BackColor = Theme.Surface, ForeColor = Theme.Ink,
                Font = Theme.Face(13), TextAlign = ContentAlignment.MiddleLeft,
                AccessibleName = "全选可更新", Cursor = Cursors.Hand
            }, 0, 48, 132, 32);
            queueSelectAll.Click += delegate
            {
                if (!ready || busy) return;
                SetAllSelectable(!AllSelectableSelected());
            };
            queueSelection = Place(page, Theme.Label("", 13, Theme.Muted), 140, 46, 270, 32);
            queueProgress = Place(page, Theme.Label("", 13, Theme.Blue), 420, 46, 404, 32, RightTop);
            queueProgress.AutoEllipsis = true;
            queueProgress.TextAlign = ContentAlignment.MiddleRight;
            queueProgress.AccessibleName = "升级进度";
            queueNote = Place(page, Theme.Label("", 13, Theme.Muted), 0, 82, 824, 36, Stretch);
            queueNote.AutoEllipsis = false;
            queueNote.TextAlign = ContentAlignment.MiddleLeft;
            queueGrid = MakeGrid(page, 120, 478, new[] { "软件", "当前版本", "目标版本", "状态", "说明" }, true, 25, 15, 15, 14, 24);
            queueGrid.CellValueChanged += delegate(object sender, DataGridViewCellEventArgs e)
            {
                if (e.RowIndex >= 0 && e.ColumnIndex == 0) OnQueueCheckChanged(queueGrid.Rows[e.RowIndex]);
            };
            queueGrid.KeyDown += delegate(object sender, KeyEventArgs e)
            {
                if (e.KeyCode == Keys.Space && queueGrid.CurrentRow != null)
                {
                    e.Handled = true;
                    e.SuppressKeyPress = true;
                    ToggleQueueRow(queueGrid.CurrentRow);
                }
            };
            queueNote.Text = "点击“检查更新”预览可更新软件。";
            UpdateQueueSelectionState();
        }

        private static void DescribeDiscoveryErrors(string raw, out string inline, out string detail)
        {
            inline = "";
            detail = "";
            if (string.IsNullOrWhiteSpace(raw)) return;
            var inlineParts = new List<string>();
            var detailParts = new List<string>();
            foreach (string rawPart in raw.Split(new[] { ';' }, StringSplitOptions.RemoveEmptyEntries))
            {
                string token = rawPart.Trim();
                if (token.Length == 0) continue;
                string source = "";
                string code = token;
                int colon = token.IndexOf(':');
                if (colon > 0)
                {
                    source = token.Substring(0, colon).Trim();
                    code = token.Substring(colon + 1).Trim();
                }
                bool agreement = string.Equals(code, "agreement_required", StringComparison.OrdinalIgnoreCase) ||
                    (source.Length == 0 && code.IndexOf("agreement_required", StringComparison.OrdinalIgnoreCase) >= 0);
                bool timeout = string.Equals(code, "timeout", StringComparison.OrdinalIgnoreCase);
                bool unrecognized = string.Equals(code, "unrecognized_output", StringComparison.OrdinalIgnoreCase);
                if (agreement)
                {
                    string label = source.Length > 0 ? source : "部分来源";
                    inlineParts.Add(label + " 需先在 WinGet 接受来源协议");
                    detailParts.Add("来源 " + label + " 尚未接受 WinGet 来源协议（agreement_required），请先在终端运行 winget source update --name " +
                        (source.Length > 0 ? source : "<来源名>") + " --accept-source-agreements，或接受协议后重新检查。");
                }
                else if (timeout)
                {
                    string label = source.Length > 0 ? source : "部分来源";
                    inlineParts.Add(label + " 检查超时");
                    detailParts.Add("来源 " + label + " 检查超时，请稍后重试。");
                }
                else if (unrecognized)
                {
                    string label = source.Length > 0 ? source : "部分来源";
                    inlineParts.Add(label + " 返回无法识别的结果");
                    detailParts.Add("来源 " + label + " 返回无法识别的更新列表，已保留其他来源的结果。");
                }
                else if (source.Length > 0)
                {
                    inlineParts.Add(source + " 检查失败（" + code + "）");
                    detailParts.Add("来源 " + source + " 检查失败：" + code + "。");
                }
                else
                {
                    inlineParts.Add(token);
                    detailParts.Add(token);
                }
            }
            inline = string.Join("；", inlineParts);
            detail = string.Join(Environment.NewLine, detailParts);
        }

        private void ShowPreview(Data plan)
        {
            previewTime = DateTime.Now;
            preview = Items(plan, "All").ToList();
            if (showPreview && queueGrid != null)
            {
                suppressQueueCheck = true;
                try
                {
                    if (queueGrid.IsCurrentCellInEditMode) queueGrid.EndEdit();
                    foreach (DataGridViewRow row in queueGrid.Rows)
                    {
                        if (row.Cells.Count > 0) row.Cells[0].Value = false;
                    }
                }
                finally { suppressQueueCheck = false; }
            }
            previewChecked.Clear();
            DescribeDiscoveryErrors(JsonUtil.GetString(plan, "DiscoveryErrorText", ""), out previewDiscoveryNotice, out previewDiscoveryDetail);
            queueNotice = "";
            SelectPage(1);
            SwitchQueue(true);
            if (previewDiscoveryDetail.Length > 0 && !AppEnvironment.TestMode)
                Warn("部分软件源检查失败，已保留成功来源的结果，仅显示可用结果。\r\n\r\n" + previewDiscoveryDetail);
        }

        internal static string AutomationDescribeDiscoveryErrors(string raw)
        {
            string inline, detail;
            DescribeDiscoveryErrors(raw, out inline, out detail);
            return inline + "|" + detail;
        }

        private void SwitchQueue(bool check)
        {
            SwitchQueue(check, false);
        }

        private void SwitchQueue(bool check, bool keepNotice)
        {
            showPreview = check;
            if (!keepNotice) queueNotice = "";
            queueTab.Selected = !check;
            previewTab.Selected = check;
            queueTab.Invalidate();
            previewTab.Invalidate();
            queueSignature = null;
            ShowQueue(check ? preview : Items(Read(backend.Runtime.StatePath), "queue").ToList());
        }

        private void ShowQueue(List<Data> rows)
        {
            if (queueGrid == null) return;
            string signature = (showPreview ? "P|" : "Q|") + JsonUtil.SerializePretty(rows);
            if (signature == queueSignature)
            {
                UpdateQueueSelectionState();
                return;
            }
            DataGridViewRow previous = queueGrid.CurrentRow;
            string previousKey = previous == null ? "" : QueueRowKey(previous.Tag as Data, showPreview);
            queueSignature = signature;
            currentQueueRows = rows == null ? new List<Data>() : new List<Data>(rows);
            var checkedKeys = ActiveCheckedKeys();
            var selectableKeys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var idCounts = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            int eligible = 0, skipped = 0, nonUpgradable = 0;
            foreach (var item in rows)
            {
                string rawId = GetQueueItemId(item);
                string id;
                bool validId = TryNormalizePackageId(rawId, out id);
                bool eligibleFlag = showPreview && IsEligiblePreviewItem(item);
                if (!validId || (showPreview && !eligibleFlag)) continue;
                int count;
                idCounts.TryGetValue(id, out count);
                idCounts[id] = count + 1;
            }
            suppressQueueCheck = true;
            try
            {
                if (queueGrid.IsCurrentCellInEditMode) queueGrid.EndEdit();
                queueGrid.Rows.Clear();
                bool partialPreview = showPreview && previewTime != default(DateTime) && previewDiscoveryDetail.Length > 0;
                queueGrid.Tag = !showPreview ? "当前没有待处理的更新"
                    : previewTime == default(DateTime) ? "点击“检查更新”预览可更新软件"
                    : partialPreview ? "部分来源检查失败，仅显示可用结果；不代表全部软件均为最新" : "未发现可更新的软件";
                int rowToSelect = -1;
                foreach (var item in rows)
                {
                    string rawId = GetQueueItemId(item);
                    string id;
                    bool validId = TryNormalizePackageId(rawId, out id);
                    bool eligibleFlag = showPreview && IsEligiblePreviewItem(item);
                    int sameIdCount = 0;
                    if (validId) idCounts.TryGetValue(id, out sameIdCount);
                    bool duplicateId = validId && sameIdCount > 1;
                    bool selectable = validId && (!showPreview || eligibleFlag) && !duplicateId;
                    if (showPreview)
                    {
                        if (selectable) eligible++;
                        else if (eligibleFlag) nonUpgradable++;
                        else skipped++;
                    }
                    bool failed = string.Equals(JsonUtil.GetString(item, "Status", ""), "failed", StringComparison.OrdinalIgnoreCase);
                    bool manualReview = string.Equals(JsonUtil.GetString(item, "Status", ""), "needs_manual_review", StringComparison.OrdinalIgnoreCase);
                    string status, reason;
                    if (showPreview)
                    {
                        if (eligibleFlag)
                        {
                            if (!validId)
                            {
                                status = "不可升级";
                                reason = "软件 ID 无效，无法升级";
                            }
                            else if (duplicateId)
                            {
                                status = "不可升级";
                                reason = "同一 ID 存在多个可升级候选，无法按 ID 选择升级";
                            }
                            else
                            {
                                status = "可更新";
                                string source = (JsonUtil.GetString(item, "Source", "") ?? "").Trim();
                                reason = source.Length > 0 ? "可勾选升级 · " + source : "可勾选升级";
                            }
                        }
                        else
                        {
                            status = "跳过";
                            reason = DescribeSkipReason(item);
                        }
                    }
                    else
                    {
                        if (!validId)
                        {
                            status = "无法升级";
                            reason = "缺少有效软件 ID";
                        }
                        else if (duplicateId)
                        {
                            status = "无法升级";
                            reason = "队列中同一 ID 存在多项，无法按 ID 选择升级";
                        }
                        else if (manualReview)
                        {
                            string manualLabel = (JsonUtil.GetString(messages, "queue.status.needs_manual_review", "") ?? "").Trim();
                            status = "需人工确认";
                            string lastError = QueueItemErrorText(item);
                            reason = (manualLabel.Length > 0 ? manualLabel : "需人工确认，已暂停自动重试") +
                                (lastError.Length > 0 ? " · " + lastError : "");
                        }
                        else if (failed)
                        {
                            status = "待重试";
                            string next = LocalTime(item, "NextEligibleAtUtc");
                            reason = next == "—" ? "可立即重试" : "可立即重试 · 自动重试 " + next;
                            string lastError = QueueItemErrorText(item);
                            if (lastError.Length > 0) reason += " · 失败原因：" + lastError;
                        }
                        else
                        {
                            status = "排队中";
                            string source = (JsonUtil.GetString(item, "Source", "") ?? "").Trim();
                            reason = source.Length > 0 ? "可勾选升级 · 来源 " + source : "可勾选升级";
                        }
                    }
                    int index = queueGrid.Rows.Add(false,
                        JsonUtil.GetString(item, "Name", ""),
                        JsonUtil.GetString(item, showPreview ? "Version" : "FromVersion", "—"),
                        JsonUtil.GetString(item, showPreview ? "Available" : "ToVersion", "—"),
                        status, reason);
                    var row = queueGrid.Rows[index];
                    row.Tag = item;
                    string rowKey = QueueRowKey(item, showPreview);
                    row.Cells[0].Value = selectable && checkedKeys.Contains(rowKey);
                    row.Cells[0].ReadOnly = !selectable;
                    if (selectable)
                    {
                        row.Cells[0].ToolTipText = !showPreview && (failed || manualReview)
                            ? (manualReview ? "勾选后可人工确认并立即重试；仍会重新校验策略与来源。" : "勾选后可按最新检查结果立即重试；仍会重新校验策略与来源。")
                            : "勾选后点击“升级选中项”立即升级此软件。";
                    }
                    else
                    {
                        row.Cells[0].ToolTipText = "不可选择升级：" + reason + "。可双击查看详情。";
                    }
                    row.Cells[1].ToolTipText = rawId;
                    Color statusColor = showPreview
                        ? (eligibleFlag && validId && !duplicateId ? Theme.Green : Theme.Muted)
                        : (!validId || duplicateId ? Theme.Muted : (failed || manualReview ? Theme.Amber : Theme.Blue));
                    row.Cells[4].Style.ForeColor = statusColor;
                    row.Cells[4].ToolTipText = status;
                    row.Cells[5].Style.ForeColor = selectable ? Theme.Ink : Theme.Muted;
                    row.Cells[5].ToolTipText = reason;
                    if (selectable) selectableKeys.Add(rowKey);
                    if (previousKey.Length > 0 && string.Equals(previousKey, rowKey, StringComparison.OrdinalIgnoreCase))
                        rowToSelect = index;
                }
                if (checkedKeys.Count > 0) checkedKeys.RemoveWhere(key => !selectableKeys.Contains(key));
                if (rowToSelect >= 0) queueGrid.CurrentCell = queueGrid.Rows[rowToSelect].Cells[1];
                else if (queueGrid.Rows.Count > 0 && queueGrid.CurrentRow == null)
                    queueGrid.CurrentCell = queueGrid.Rows[0].Cells[1];
            }
            finally { suppressQueueCheck = false; }

            bool partial = showPreview && previewTime != default(DateTime) && previewDiscoveryDetail.Length > 0;
            string countText = eligible + " 可更新，" + skipped + " 跳过";
            if (nonUpgradable > 0) countText += "，" + nonUpgradable + " 不可升级";
            string note;
            if (!showPreview)
                note = "共 " + rows.Count + " 项待处理。勾选后可升级，双击查看详情；选中行可加入排除列表。";
            else if (previewTime == default(DateTime))
                note = "检查只预览更新，不安装软件，也不会改变队列。";
            else if (partial)
            {
                note = previewTime.ToString("HH:mm") + " 部分来源检查失败，仅显示可用结果（" +
                    countText + "）：" + previewDiscoveryNotice;
                if (rows.Count == 0) note += " 可用结果为空，不代表全部软件均为最新。";
            }
            else
                note = previewTime.ToString("HH:mm") + " 检查完成 · " + countText + "。勾选后点击“升级选中项”。";
            if (queueNotice.Length > 0) note += "  " + queueNotice;
            queueNote.Text = note;
            if (queueNote != null)
                tips.SetToolTip(queueNote, partial ? previewDiscoveryDetail : note);
            UpdateQueueSelectionState();
            queueGrid.Invalidate();
        }

        private bool IsQueueRowSelectable(DataGridViewRow row, out string id)
        {
            id = "";
            if (row == null || row.DataGridView != queueGrid || row.Tag == null || row.Cells.Count == 0) return false;
            if (!TryNormalizePackageId(GetQueueItemId(row.Tag as Data), out id)) return false;
            return !row.Cells[0].ReadOnly;
        }

        private void OnQueueCheckChanged(DataGridViewRow row)
        {
            if (suppressQueueCheck || row == null) return;
            var item = row.Tag as Data;
            string key = QueueRowKey(item, showPreview);
            string id;
            bool selectable = IsQueueRowSelectable(row, out id);
            bool value = row.Cells[0].Value is bool && (bool)row.Cells[0].Value;
            if (!selectable || !value)
            {
                if (key.Length > 0) ActiveCheckedKeys().Remove(key);
                if (value)
                {
                    suppressQueueCheck = true;
                    try { row.Cells[0].Value = false; }
                    finally { suppressQueueCheck = false; }
                }
            }
            else if (key.Length > 0)
            {
                ActiveCheckedKeys().Add(key);
            }
            UpdateQueueSelectionState();
        }

        private void ToggleQueueRow(DataGridViewRow row)
        {
            if (!ready || busy || row == null) return;
            string id;
            if (!IsQueueRowSelectable(row, out id)) return;
            bool currentValue = row.Cells[0].Value is bool && (bool)row.Cells[0].Value;
            SetRowChecked(row, !currentValue);
        }

        private void SetRowChecked(DataGridViewRow row, bool value)
        {
            if (row == null) return;
            suppressQueueCheck = true;
            try { row.Cells[0].Value = value; }
            finally { suppressQueueCheck = false; }
            string key = QueueRowKey(row.Tag as Data, showPreview);
            string id;
            if (key.Length > 0 && IsQueueRowSelectable(row, out id))
            {
                if (value) ActiveCheckedKeys().Add(key);
                else ActiveCheckedKeys().Remove(key);
            }
            UpdateQueueSelectionState();
        }

        private bool AllSelectableSelected()
        {
            if (queueGrid == null) return false;
            int selectable = 0, selected = 0;
            foreach (DataGridViewRow row in queueGrid.Rows)
            {
                string id;
                if (!IsQueueRowSelectable(row, out id)) continue;
                selectable++;
                if (row.Cells[0].Value is bool && (bool)row.Cells[0].Value) selected++;
            }
            return selectable > 0 && selectable == selected;
        }

        private void SetAllSelectable(bool selected)
        {
            if (queueGrid == null) return;
            var set = ActiveCheckedKeys();
            var keys = new List<string>();
            suppressQueueCheck = true;
            try
            {
                if (queueGrid.IsCurrentCellInEditMode) queueGrid.EndEdit();
                foreach (DataGridViewRow row in queueGrid.Rows)
                {
                    string id;
                    bool selectable = IsQueueRowSelectable(row, out id);
                    if (!selectable)
                    {
                        row.Cells[0].Value = false;
                        continue;
                    }
                    row.Cells[0].Value = selected;
                    if (selected)
                    {
                        string key = QueueRowKey(row.Tag as Data, showPreview);
                        if (key.Length > 0) keys.Add(key);
                    }
                }
            }
            finally { suppressQueueCheck = false; }
            set.Clear();
            foreach (string key in keys) set.Add(key);
            UpdateQueueSelectionState();
        }

        private void UpdateQueueSelectionState()
        {
            if (queueGrid == null || queueSelection == null || queueSelectAll == null) return;
            int selectable = 0, selected = 0;
            var set = ActiveCheckedKeys();
            foreach (DataGridViewRow row in queueGrid.Rows)
            {
                string id;
                if (!IsQueueRowSelectable(row, out id)) continue;
                selectable++;
                string key = QueueRowKey(row.Tag as Data, showPreview);
                bool isChecked = row.Cells[0].Value is bool && (bool)row.Cells[0].Value;
                if (isChecked)
                {
                    selected++;
                    if (key.Length > 0) set.Add(key);
                }
                else if (key.Length > 0) set.Remove(key);
            }
            queueSelection.Text = selectable == 0
                ? "没有可选择升级的项目"
                : selected == 0 ? "已选 0 项 · 共 " + selectable + " 项可升级"
                : "已选 " + selected + " / " + selectable + " 项";
            queueSelection.ForeColor = selected > 0 ? Theme.Blue : Theme.Muted;
            suppressQueueCheck = true;
            try
            {
                queueSelectAll.Enabled = ready && !busy && selectable > 0;
                queueSelectAll.CheckState = selectable > 0 && selected == selectable ? CheckState.Checked
                    : selected > 0 ? CheckState.Indeterminate : CheckState.Unchecked;
            }
            finally { suppressQueueCheck = false; }
            queueSelectAll.Invalidate();
            if (queueUpdateButton != null)
            {
                queueUpdateButton.Enabled = ready && !busy && selected > 0;
                queueUpdateButton.Invalidate();
            }
        }

        private List<DataGridViewRow> SelectedQueueRows()
        {
            var rows = new List<DataGridViewRow>();
            if (queueGrid == null) return rows;
            foreach (DataGridViewRow row in queueGrid.Rows)
            {
                string id;
                if (!IsQueueRowSelectable(row, out id)) continue;
                if (row.Cells[0].Value is bool && (bool)row.Cells[0].Value) rows.Add(row);
            }
            return rows;
        }

        private void TriggerSelectedQueueUpdate()
        {
            if (!ready || busy) return;
            var rows = SelectedQueueRows();
            string command, error;
            if (!TryBuildSelectedUpdateCommand(rows.Select(row => GetQueueItemId(row.Tag as Data)), out command, out error))
            {
                Warn(error);
                return;
            }
            var labels = new List<string>();
            foreach (var row in rows.Take(6))
            {
                var item = row.Tag as Data;
                string name = (JsonUtil.GetString(item, "Name", "") ?? "").Trim();
                labels.Add(name.Length > 0 ? name : GetQueueItemId(item));
            }
            string list = string.Join("、", labels) + (rows.Count > labels.Count ? " 等" : "");
            string prompt = "将立即升级选中的 " + rows.Count + " 项软件：\r\n" + list +
                "\r\n\r\n手动升级会跳过空闲等待、暂停和维护时段，但仍检查管理员权限、电源、CPU、内存、磁盘、网络和冲突进程，" +
                "并按最新检查结果与已保存策略重新校验；不再满足条件、同 ID 存在多个候选或来源不匹配的项目会被跳过。继续吗？";
            if (MessageBox.Show(this, prompt, "升级选中项", MessageBoxButtons.OKCancel, MessageBoxIcon.Question,
                MessageBoxDefaultButton.Button2) != DialogResult.OK) return;
            ClearQueueChecks();
            StartSelectedQueueUpdate(command, rows.Count);
            UpdateQueueSelectionState();
        }

        private static string ProgressLabel(CliProgress progress)
        {
            if (progress == null) return "当前软件";
            string label = (progress.Name ?? "").Trim();
            if (label.Length == 0) label = (progress.PackageId ?? "").Trim();
            if (label.Length == 0) label = "当前软件";
            return label.Replace("\r", " ").Replace("\n", " ").Trim();
        }

        private static string TrimProgressDetail(string text, int maxLength)
        {
            string value = (text ?? "").Replace("\r", " ").Replace("\n", " ").Trim();
            if (value.Length <= maxLength) return value;
            return value.Substring(0, Math.Max(0, maxLength - 1)) + "…";
        }

        private string FormatUpdateProgressText(CliProgress progress)
        {
            if (progress == null) return "";
            string position = progress.Index > 0 && progress.Total > 0
                ? "[" + progress.Index + "/" + progress.Total + "] " : "";
            string label = ProgressLabel(progress);
            switch ((progress.Event ?? "").Trim().ToLowerInvariant())
            {
                case "update_start":
                    return progress.Total > 0 ? "正在准备升级（共 " + progress.Total + " 项）…" : "正在准备升级…";
                case "package_start":
                    return position + "正在准备升级 " + label + "…";
                case "package_progress":
                    string phase;
                    switch ((progress.Phase ?? "").Trim().ToLowerInvariant())
                    {
                        case "downloading": phase = "正在下载"; break;
                        case "installing": phase = "正在安装"; break;
                        case "verifying": phase = "正在校验"; break;
                        case "preparing": phase = "正在准备"; break;
                        default: phase = "正在处理"; break;
                    }
                    if (progress.HasPercent)
                        return position + phase + " " + label + " " + progress.Percent.Value + "%";
                    return position + phase + " " + label + "…";
                case "package_end":
                    if (string.Equals(progress.Status, "success", StringComparison.OrdinalIgnoreCase))
                        return position + label + " 升级完成";
                    string detail = (progress.ReasonText ?? "").Trim();
                    if (detail.Length == 0) detail = (progress.ErrorText ?? "").Trim();
                    if (detail.Length == 0 && !string.IsNullOrWhiteSpace(progress.ErrorCode))
                        detail = ReasonLabel(progress.ErrorCode);
                    if (detail.Length == 0) detail = "WinGet 未返回明确原因";
                    string verificationNote = string.Equals(progress.Verification, "none", StringComparison.OrdinalIgnoreCase)
                        ? "（未能核实安装后版本）" : "";
                    int detailLimit = Math.Max(20, 90 - verificationNote.Length);
                    return position + label + " 升级失败：" + TrimProgressDetail(detail, detailLimit) + verificationNote;
                case "update_end":
                    if (progress.Outcome == "completed")
                        return progress.Success || progress.Failed == 0 ? "升级完成，正在整理结果…" : "升级未全部成功，正在整理结果…";
                    if (progress.Outcome == "partial_success") return "升级部分失败，失败项目将保存待重试…";
                    if (progress.Outcome == "failed" || progress.Outcome == "discovery_failed") return "升级失败，正在整理结果…";
                    if (progress.Outcome == "blocked")
                        return progress.Processed > 0 ? "安全检查拦截了后续升级，正在整理结果…" : "安全检查未通过，升级未开始…";
                    if (progress.Outcome == "paused" || progress.Outcome == "interrupted") return "升级已中断，正在整理结果…";
                    if ((progress.Outcome == "no_updates" || progress.Outcome == "no_work") && progress.SkippedCount > 0)
                        return "候选软件全部被跳过，正在整理结果…";
                    return "升级已结束，正在整理结果…";
                default:
                    return "";
            }
        }

        internal void ShowUpdateProgress(CliProgress update)
        {
            if (update == null || IsDisposed || Disposing) return;
            if (InvokeRequired)
            {
                PostToUi(delegate { ShowUpdateProgress(update); });
                return;
            }
            if (!busy) return;
            string text = FormatUpdateProgressText(update);
            if (string.IsNullOrEmpty(text)) return;
            status.Text = text;
            status.ForeColor = Theme.Blue;
            if (queueProgress != null)
            {
                queueProgress.Text = text;
                queueProgress.ForeColor = Theme.Blue;
            }
            try
            {
                if (progress != null)
                {
                    progress.Visible = true;
                    if (update.HasPercent)
                    {
                        progress.Style = ProgressBarStyle.Continuous;
                        progress.Minimum = 0;
                        progress.Maximum = 100;
                        progress.Value = Math.Max(0, Math.Min(100, update.Percent.Value));
                    }
                    else
                    {
                        progress.Style = ProgressBarStyle.Marquee;
                    }
                }
            }
            catch { }
        }

        internal void ResetUpdateProgressUi()
        {
            if (IsDisposed || Disposing) return;
            if (InvokeRequired)
            {
                PostToUi(ResetUpdateProgressUi);
                return;
            }
            if (queueProgress != null) queueProgress.Text = "";
            try
            {
                if (progress != null && progress.Style != ProgressBarStyle.Marquee)
                {
                    progress.Value = 0;
                    progress.Style = ProgressBarStyle.Marquee;
                }
            }
            catch { }
        }

        private void StartSelectedQueueUpdate(string command, int count)
        {
            if (!CheckCanStartCommand()) return;
            if (string.IsNullOrWhiteSpace(command)) return;
            ClearCommandNotice();
            string initial = "正在准备升级选中的 " + count + " 项…";
            SetBusy(true, initial);
            if (queueProgress != null)
            {
                queueProgress.Text = initial;
                queueProgress.ForeColor = Theme.Blue;
            }
            try
            {
                backend.RunCliAsync(command, 86400,
                    delegate(CliResult result)
                    {
                        PostToUi(delegate
                        {
                            try { CompleteCommand(command, result); }
                            finally { ResetUpdateProgressUi(); }
                        });
                    },
                    delegate(CliProgress progress)
                    {
                        PostToUi(delegate { ShowUpdateProgress(progress); });
                    });
            }
            catch (Exception ex)
            {
                SetBusy(false, "");
                ResetUpdateProgressUi();
                RefreshCurrent();
                Warn("无法启动操作：" + ex.Message);
            }
        }

        internal void RefreshQueueAfterOperation()
        {
            ClearQueueChecks();
            queueSignature = null;
            preview = new List<Data>();
            previewTime = default(DateTime);
            previewDiscoveryNotice = "";
            previewDiscoveryDetail = "";
            queueNotice = "升级操作已结束，已刷新并清除选择。";
            if (showPreview) SwitchQueue(false, true);
            else ShowQueue(Items(Read(backend.Runtime.StatePath), "queue").ToList());
            UpdateQueueSelectionState();
        }

        private void StageExclusion()
        {
            if (queueGrid.CurrentRow == null) { Warn("请先选中要排除的软件。"); return; }
            string id = GetQueueItemId(queueGrid.CurrentRow.Tag as Data);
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
            historySearch = Place(page, new TextBox { AccessibleName = "软件名称或 ID", BackColor = Theme.Input, ForeColor = Theme.Ink, BorderStyle = BorderStyle.FixedSingle }, 80, 5, 216, 30);
            historyFilter = Place(page, new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, AccessibleName = "更新结果", BackColor = Theme.Input, ForeColor = Theme.Ink, FlatStyle = FlatStyle.Flat }, 312, 4, 122, 32);
            historyFilter.Items.AddRange(new string[] { "全部结果", "成功", "失败", "跳过" });
            historyFilter.SelectedIndex = 0;
            historyCount = Place(page, Theme.Label("", 13, Theme.Muted), 449, 0, 232, 35, Stretch);
            Place(page, new CommandButton("导出 JSON", "outline", null, ExportHistory), 700, 0, 124, 35, RightTop);
            historyGrid = MakeGrid(page, 51, 314, new[] { "软件", "版本变化", "结果", "时间", "说明" }, false, 24, 25, 10, 19, 22);
            historySearch.TextChanged += delegate { FilterHistory(); };
            historyFilter.SelectedIndexChanged += delegate { FilterHistory(); };
            Place(page, Theme.Label("运行日志", 17, Theme.Ink, true), 0, 386, 130, 35, AnchorStyles.Bottom | AnchorStyles.Left);
            Place(page, new CommandButton("打开日志目录", "link", null, delegate { Open(backend.Runtime.LogsPath); }),
                699, 386, 125, 35, AnchorStyles.Right | AnchorStyles.Bottom);
            logBox = Place(page, new TextBox { ReadOnly = true, Multiline = true, ScrollBars = ScrollBars.Both, WordWrap = false,
                BackColor = Theme.InputAlt, ForeColor = Theme.Ink, Font = new Font("Consolas", P(13), GraphicsUnit.Pixel),
                BorderStyle = BorderStyle.None, AccessibleName = "最近 200 行运行日志" }, 0, 434, 824, 164, AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right);
            tips.SetToolTip(logBox, "显示最近 200 行运行日志；有新日志时自动刷新，F5 可立即刷新。");
            tips.SetToolTip(historySearch, "按软件名称、ID、版本、结果或说明筛选");
            refresh.Tick += delegate
            {
                if (Visible && current == 2) RefreshLogs();
            };
        }

        private void RefreshHistory()
        {
            string path = backend.Runtime.HistoryPath;
            try
            {
                historyStamp = File.GetLastWriteTimeUtc(path);
                recent.Rows.Clear();
                history = Items(JsonUtil.ReadObject(path), "entries").Reverse().ToList();
                recent.Tag = "尚无更新记录。点击“检查更新”查看可用版本。";
                RedrawHistory();
            }
            catch (Exception ex)
            {
                history.Clear();
                recent.Rows.Clear();
                historyGrid.Rows.Clear();
                historyCount.Text = "0 / 0 条";
                recent.Tag = historyGrid.Tag = "无法读取历史：" + ex.Message;
                recent.Invalidate();
                historyGrid.Invalidate();
            }
        }

        private void RedrawHistory()
        {
            if (recent == null || historyGrid == null) return;
            recent.Rows.Clear();
            foreach (var item in history.Take(10)) AddHistoryRow(recent, item);
            recent.ClearSelection();
            recent.Invalidate();
            FilterHistory();
        }

        private static string HistoryStatusLabel(string raw)
        {
            return raw == "success" ? "成功" : raw == "failed" ? "失败" : raw == "skipped" ? "跳过"
                : string.IsNullOrEmpty(raw) ? "—" : raw;
        }

        private static string HistoryKey(Data item)
        {
            if (item == null) return "";
            return JsonUtil.GetString(item, "PackageId", "") + "|" +
                JsonUtil.GetString(item, "TimestampUtc", "") + "|" +
                JsonUtil.GetString(item, "Status", "") + "|" +
                JsonUtil.GetString(item, "FromVersion", "") + "|" +
                JsonUtil.GetString(item, "ToVersion", "");
        }

        private void FilterHistory()
        {
            if (historyGrid == null) return;
            string query = historySearch == null ? "" : historySearch.Text.Trim();
            int filterIndex = historyFilter == null ? 0 : historyFilter.SelectedIndex;
            string filter = filterIndex >= 0 && filterIndex < HistoryStatusFilters.Length ? HistoryStatusFilters[filterIndex] : "";
            string selectedKey = historyGrid.CurrentRow == null ? "" : HistoryKey(historyGrid.CurrentRow.Tag as Data);
            historyGrid.Rows.Clear();
            foreach (var item in history)
            {
                string status = JsonUtil.GetString(item, "Status", "");
                if (filter.Length > 0 && !string.Equals(status, filter, StringComparison.OrdinalIgnoreCase)) continue;
                string key = JsonUtil.GetString(item, "Name", "") + " " + JsonUtil.GetString(item, "PackageId", "") + " " +
                    HistoryStatusLabel(status) + " " + JsonUtil.GetString(item, "FromVersion", "") + " " +
                    JsonUtil.GetString(item, "ToVersion", "") + " " + JsonUtil.GetString(item, "AfterVersion", "") + " " +
                    JsonUtil.GetString(item, "Reason", "") + " " + JsonUtil.GetString(item, "ErrorText", "") + " " +
                    JsonUtil.GetString(item, "ReasonCode", "");
                if (key.IndexOf(query, StringComparison.OrdinalIgnoreCase) >= 0) AddHistoryRow(historyGrid, item);
            }
            historyCount.Text = historyGrid.Rows.Count + " / " + history.Count + " 条";
            historyGrid.Tag = history.Count == 0 ? "尚无更新记录" : historyGrid.Rows.Count == 0 ? "没有匹配的记录" : "双击记录查看详情";
            historyGrid.ClearSelection();
            if (selectedKey.Length > 0)
            {
                foreach (DataGridViewRow row in historyGrid.Rows)
                {
                    if (HistoryKey(row.Tag as Data) == selectedKey)
                    {
                        historyGrid.CurrentCell = row.Cells[0];
                        break;
                    }
                }
            }
            historyGrid.Invalidate();
        }

        private static string HistoryReason(Data item)
        {
            string reason = (JsonUtil.GetString(item, "Reason", "") ?? "").Trim();
            string error = (JsonUtil.GetString(item, "ErrorText", "") ?? "").Trim();
            if (error.Length == 0) return reason;
            if (reason.Length == 0) return error;
            return string.Equals(reason, error, StringComparison.Ordinal) ? reason : reason + " · " + error;
        }

        private static void AddHistoryRow(DataGridView grid, Data item)
        {
            string raw = JsonUtil.GetString(item, "Status", "");
            string label = HistoryStatusLabel(raw);
            string to = JsonUtil.GetString(item, "AfterVersion", "");
            if (raw != "success" || to.Length == 0) to = JsonUtil.GetString(item, "ToVersion", "—");
            if (string.IsNullOrEmpty(to)) to = "—";
            string from = JsonUtil.GetString(item, "FromVersion", "—");
            if (string.IsNullOrEmpty(from)) from = "—";
            string reason = HistoryReason(item);
            int idx = grid.Rows.Add(JsonUtil.GetString(item, "Name", ""), from + "  →  " + to,
                label, LocalTime(item, "TimestampUtc"));
            var row = grid.Rows[idx];
            row.Tag = item;
            row.Cells[0].ToolTipText = JsonUtil.GetString(item, "PackageId", "");
            row.Cells[2].Style.ForeColor = raw == "success" ? Theme.Green : raw == "failed" ? Theme.Red : Theme.Muted;
            row.Cells[2].ToolTipText = reason.Length > 0 ? reason : label;
            row.Cells[3].Style.ForeColor = Theme.Muted;
            if (grid.ColumnCount > 4)
            {
                row.Cells[4].Value = reason;
                row.Cells[4].ToolTipText = reason;
            }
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

        private static List<string> ReadLogTail(string file, int maxLines)
        {
            var tail = new Queue<string>();
            using (var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            using (var reader = new StreamReader(stream, Encoding.UTF8, true))
            {
                string line;
                while ((line = reader.ReadLine()) != null)
                {
                    tail.Enqueue(line);
                    if (tail.Count > maxLines) tail.Dequeue();
                }
            }
            return tail.ToList();
        }

        private static string LogFilesSignature(string path, int count)
        {
            var builder = new StringBuilder();
            for (int i = 0; i <= count; i++)
            {
                string file = i == 0 ? path : path + "." + i;
                try
                {
                    if (!File.Exists(file)) { builder.Append("-|"); continue; }
                    var info = new FileInfo(file);
                    builder.Append(info.Length).Append('@').Append(info.LastWriteTimeUtc.Ticks).Append('|');
                }
                catch { builder.Append("?|"); }
            }
            return builder.ToString();
        }

        private void RefreshLogs()
        {
            if (logBox == null) return;
            try
            {
                string path = Path.Combine(backend.Runtime.LogsPath, "silentupdate.log");
                int count = JsonUtil.GetInt(JsonUtil.GetDict(Read(backend.Runtime.ConfigPath), "logging"), "maxFiles", 5);
                count = Math.Max(1, Math.Min(100, count));
                string signature = LogFilesSignature(path, count);
                if (signature == logSignature) return;
                var lines = new List<string>();
                for (int i = 0; i <= count && lines.Count < 200; i++)
                {
                    string file = i == 0 ? path : path + "." + i;
                    if (!File.Exists(file)) continue;
                    List<string> tail;
                    try { tail = ReadLogTail(file, 200); }
                    catch (IOException) { continue; }
                    catch (UnauthorizedAccessException) { continue; }
                    int room = 200 - lines.Count;
                    if (tail.Count > room) tail = tail.Skip(tail.Count - room).ToList();
                    lines.InsertRange(0, tail);
                }
                bool wasAtBottom = true;
                int firstVisibleLine = 0;
                int selectionStart = logBox.SelectionStart;
                int selectionLength = logBox.SelectionLength;
                if (logBox.TextLength > 0)
                {
                    try
                    {
                        int topChar = logBox.GetCharIndexFromPosition(new Point(1, 2));
                        firstVisibleLine = Math.Max(0, logBox.GetLineFromCharIndex(topChar));
                        int bottomChar = logBox.GetCharIndexFromPosition(new Point(1, Math.Max(2, logBox.ClientSize.Height - 2)));
                        int lastLine = Math.Max(0, logBox.GetLineFromCharIndex(logBox.TextLength - 1));
                        wasAtBottom = logBox.GetLineFromCharIndex(bottomChar) >= lastLine;
                    }
                    catch { wasAtBottom = true; }
                }
                logSignature = signature;
                logBox.Lines = lines.ToArray();
                if (lines.Count == 0) return;
                if (selectionLength > 0 && selectionStart >= 0 && selectionStart + selectionLength <= logBox.TextLength)
                {
                    logBox.Select(selectionStart, selectionLength);
                    logBox.ScrollToCaret();
                }
                else if (wasAtBottom)
                {
                    logBox.SelectionStart = logBox.TextLength;
                    logBox.SelectionLength = 0;
                    logBox.ScrollToCaret();
                }
                else
                {
                    int line = Math.Min(firstVisibleLine, Math.Max(0, logBox.Lines.Length - 1));
                    int index = logBox.GetFirstCharIndexFromLine(line);
                    if (index >= 0)
                    {
                        logBox.SelectionStart = index;
                        logBox.SelectionLength = 0;
                        logBox.ScrollToCaret();
                    }
                }
            }
            catch (Exception ex)
            {
                logSignature = "";
                logBox.Text = "读取日志失败：" + ex.Message;
            }
        }

        private void BuildAbout()
        {
            var page = pages[6];
            page.Paint += delegate(object sender, PaintEventArgs e) { Brand.Draw(e.Graphics, 0, P(9), P(58)); };
            Place(page, Theme.Label("SilentUpdate   " + AppEnvironment.AppVersion, 22, Theme.Ink, true), 74, 4, 620, 37);
            Place(page, Theme.Label("Windows 桌面应用更新工具   ·   MIT License", 14, Theme.Muted), 75, 40, 540, 28);
            var home = Place(page, new CommandButton("项目主页", "outline", null, delegate { Open(Home); }), 0, 94, 115, 36);
            var latest = Place(page, new CommandButton("查看新版", "outline", null, delegate { Open(Home + "/releases/latest"); }), 128, 94, 115, 36);
            var issues = Place(page, new CommandButton("反馈问题", "outline", null, delegate { Open(Home + "/issues"); }), 256, 94, 115, 36);
            tips.SetToolTip(home, Home);
            tips.SetToolTip(latest, Home + "/releases/latest");
            tips.SetToolTip(issues, Home + "/issues");
            Place(page, Theme.Label("本机部署", 18, Theme.Ink, true), 0, 160, 300, 36);
            aboutInfo = Place(page, Theme.Label("", 14, Theme.Muted), 0, 200, 824, 120, Stretch);
            var aboutMenu = new ContextMenuStrip { Font = Theme.Face(14) };
            aboutMenu.Items.Add("复制部署信息", null, delegate { CopyAboutInfo(); });
            aboutMenu.Items.Add("打开运行目录", null, delegate { Open(backend.Runtime.RootPath); });
            Theme.StyleMenu(aboutMenu);
            aboutInfo.ContextMenuStrip = aboutMenu;
            aboutInfo.Disposed += delegate { aboutMenu.Dispose(); };
            var rootButton = Place(page, new CommandButton("运行目录", "outline", null, delegate { Open(backend.Runtime.RootPath); }), 0, 322, 115, 36);
            var configButton = Place(page, new CommandButton("编辑配置", "outline", null, delegate { Open(backend.Runtime.ConfigPath); }), 128, 322, 115, 36);
            var copyButton = Place(page, new CommandButton("复制信息", "outline", null, delegate { CopyAboutInfo(); }), 256, 322, 115, 36);
            tips.SetToolTip(rootButton, backend.Runtime.RootPath);
            tips.SetToolTip(configButton, backend.Runtime.ConfigPath);
            tips.SetToolTip(aboutInfo, "右键可复制完整部署信息，或点击“复制信息”。");
            tips.SetToolTip(copyButton, "复制完整部署信息（含配置文件、日志和历史位置）");
            ActionButton(page, "完整卸载", "danger", null, ConfirmUninstall, 0, 399, 115, 38);
            Place(page, Theme.Label("将删除本机的配置、队列、历史和日志。", 13, Theme.Muted), 130, 399, 470, 38);
            refresh.Tick += delegate
            {
                if (Visible && current == 6) RefreshAbout();
            };
        }

        private static string AboutValue(string value)
        {
            return string.IsNullOrWhiteSpace(value) ? "—" : value;
        }

        private void RefreshAbout()
        {
            if (aboutInfo == null) return;
            var info = backend.Runtime;
            string text = "后台版本    " + AboutValue(info.Version) + "     ·     计划任务    " + AboutValue(info.TaskName) +
                "\r\n管理员模式    " + (backend.IsElevationEnabled() ? "已开启" : "未开启") +
                "     ·     当前进程    " + (ElevationHelper.IsProcessElevated() ? "已提权" : "标准权限") +
                "\r\n运行目录    " + AboutValue(info.RootPath) +
                "\r\n托盘程序    " + AboutValue(AppEnvironment.CurrentExePath) +
                "\r\n自启副本    " + AboutValue(AppEnvironment.StableExePath);
            string copy = text + "\r\n配置文件    " + AboutValue(info.ConfigPath) +
                "\r\n日志目录    " + AboutValue(info.LogsPath) +
                "\r\n历史文件    " + AboutValue(info.HistoryPath);
            if (aboutInfo.Text != text)
            {
                aboutInfo.Text = text;
                tips.SetToolTip(aboutInfo, copy);
            }
            aboutCopyText = copy;
        }

        private void CopyAboutInfo()
        {
            try
            {
                string text = string.IsNullOrEmpty(aboutCopyText) ? (aboutInfo == null ? "" : aboutInfo.Text) : aboutCopyText;
                if (text.Length > 0) Clipboard.SetText(text);
            }
            catch (Exception ex) { Warn("复制失败：" + ex.Message); }
        }

        private void Open(string path)
        {
            try
            {
                if (string.IsNullOrWhiteSpace(path)) { Warn("路径不可用。"); return; }
                if (string.Equals(path, backend.Runtime.ConfigPath, StringComparison.OrdinalIgnoreCase))
                {
                    if (!File.Exists(path)) { Warn("配置文件尚不存在，请先完成后台初始化或修复后台。"); return; }
                    Process.Start(Path.Combine(Environment.SystemDirectory, "notepad.exe"), BackendService.Quote(path));
                    return;
                }
                if (!File.Exists(path) && !Directory.Exists(path))
                {
                    if (string.Equals(path, backend.Runtime.LogsPath, StringComparison.OrdinalIgnoreCase) && backend.Runtime.Exists)
                    {
                        Directory.CreateDirectory(path);
                    }
                    else
                    {
                        Warn("目标路径不存在：" + path);
                        return;
                    }
                }
                Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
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
                    if (trayContext != null) trayContext.PostToUi(trayContext.ExitApplication);
                }
                catch (Exception ex)
                {
                    if (trayContext != null)
                    {
                        trayContext.PostToUi(delegate
                        {
                            if (IsDisposed || Disposing) return;
                            SetBusy(false, "卸载未完成");
                            Warn(ex.Message);
                        });
                    }
                    else
                    {
                        PostToUi(delegate
                        {
                            if (IsDisposed || Disposing) return;
                            SetBusy(false, "卸载未完成");
                            Warn(ex.Message);
                        });
                    }
                }
            });
        }

        // Internal automation hooks used by SelfTest; they never execute real installers.
        internal int AutomationQueueRowCount { get { return queueGrid == null ? 0 : queueGrid.Rows.Count; } }
        internal int AutomationQueueSelectableCount
        {
            get
            {
                int count = 0;
                if (queueGrid != null)
                    foreach (DataGridViewRow row in queueGrid.Rows)
                    {
                        string id;
                        if (IsQueueRowSelectable(row, out id)) count++;
                    }
                return count;
            }
        }
        internal int AutomationQueueSelectedCount
        {
            get
            {
                int count = 0;
                if (queueGrid != null)
                    foreach (DataGridViewRow row in queueGrid.Rows)
                    {
                        string id;
                        if (IsQueueRowSelectable(row, out id) && row.Cells[0].Value is bool && (bool)row.Cells[0].Value) count++;
                    }
                return count;
            }
        }
        internal string AutomationQueueSelectionText { get { return queueSelection == null ? "" : queueSelection.Text; } }
        internal string AutomationQueueSelectAllState { get { return queueSelectAll == null ? "" : queueSelectAll.CheckState.ToString(); } }
        internal bool AutomationQueueUpdateEnabled { get { return queueUpdateButton != null && queueUpdateButton.Enabled; } }
        internal string AutomationQueueNoteText { get { return queueNote == null ? "" : queueNote.Text; } }

        internal void AutomationLoadPreview(Data plan) { ShowPreview(plan); Application.DoEvents(); }
        internal bool AutomationQueueRowIsSelectable(int index)
        {
            if (queueGrid == null || index < 0 || index >= queueGrid.Rows.Count) return false;
            string id;
            return IsQueueRowSelectable(queueGrid.Rows[index], out id);
        }
        internal bool AutomationQueueRowIsChecked(int index)
        {
            if (queueGrid == null || index < 0 || index >= queueGrid.Rows.Count) return false;
            return queueGrid.Rows[index].Cells[0].Value is bool && (bool)queueGrid.Rows[index].Cells[0].Value;
        }
        internal bool AutomationQueueSetRowChecked(int index, bool value)
        {
            if (queueGrid == null || index < 0 || index >= queueGrid.Rows.Count) return false;
            string id;
            var row = queueGrid.Rows[index];
            if (!IsQueueRowSelectable(row, out id)) return false;
            SetRowChecked(row, value);
            return true;
        }
        internal bool AutomationQueueToggleRow(int index)
        {
            if (queueGrid == null || index < 0 || index >= queueGrid.Rows.Count) return false;
            string id;
            var row = queueGrid.Rows[index];
            if (!IsQueueRowSelectable(row, out id)) return false;
            bool currentValue = row.Cells[0].Value is bool && (bool)row.Cells[0].Value;
            SetRowChecked(row, !currentValue);
            return true;
        }
        internal void AutomationSelectAllUpdatable(bool selected) { SetAllSelectable(selected); Application.DoEvents(); }
        internal bool AutomationBuildSelectedUpdateCommand(out string command, out string error)
        {
            return TryBuildSelectedUpdateCommand(SelectedQueueRows().Select(row => GetQueueItemId(row.Tag as Data)), out command, out error);
        }
        internal void AutomationRefreshQueueAfterOperation() { RefreshQueueAfterOperation(); Application.DoEvents(); }
    }
}
