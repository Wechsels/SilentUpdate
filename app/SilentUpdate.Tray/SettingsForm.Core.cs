using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using Microsoft.Win32;
using Data = System.Collections.Generic.Dictionary<string, object>;

namespace SilentUpdateTray
{
    internal partial class SettingsForm : Form
    {
        private const int WM_SETTINGCHANGE = 0x001A;
        private const int WM_DPICHANGED = 0x02E0;
        private const int ReferenceWidth = 1080;
        private const int ReferenceHeight = 704;
        private const int MinimumReferenceWidth = 912;
        private const int MinimumReferenceHeight = 560;

        private readonly BackendService backend;
        private readonly TrayApplicationContext trayContext;
        private TraySettings traySettings;
        private readonly Timer refresh = new Timer { Interval = 2500 };
        private readonly Timer environmentTimer = new Timer { Interval = 140 };
        private readonly Timer resizeTimer = new Timer { Interval = 90 };
        private readonly ToolTip tips = new ToolTip { AutoPopDelay = 15000 };
        private readonly List<Canvas> pages = new List<Canvas>();
        private readonly List<CommandButton> nav = new List<CommandButton>();
        private readonly List<Button> actions = new List<Button>();
        private readonly string[] titles = { "维护概览", "更新队列", "历史与日志", "运行计划", "安全条件", "更新策略", "关于" };
        private readonly string[] icons = { "overview", "queue", "history", "plan", "shield", "policy", "about" };
        private Label title, status, phase, detail, lastRun;
        private readonly Label[] values = new Label[4];
        private CommandButton pause;
        private CommandButton scopeNotice;
        private CommandButton repairButton;
        private CommandButton settingsEntry;
        private Label commandNotice;
        private ProgressBar progress;
        private bool allowClose, busy, ready, bootstrapFailed, repairing;
        private int current;
        private string bootstrapMessage = "正在准备后台组件…";
        private string repairMessage = "";
        private string commandNoticeText = "";
        private string commandNoticeHeadline = "";
        private Color commandNoticeColor = Theme.Muted;
        private DateTime commandNoticeUntil = DateTime.MinValue;
        private int commandNoticeHeight = 30;
        private bool scopeNoticeShown, commandNoticeShown, repairButtonShown, prewarmed, currentElevationEnabled, resizeLayoutPending;
        private Data messages = new Data();
        private static int P(double value) { return Theme.P(value); }

        // Logical (scale independent) layout metadata. Controls are built once and
        // rescaled in place so DPI/theme/maximize changes never discard edits.
        private readonly Dictionary<Control, Rectangle> logicalBounds = new Dictionary<Control, Rectangle>();
        private readonly List<Action> layoutExtras = new List<Action>();
        private bool built, scaleApplying, layoutApplying, environmentHooked;
        private float activeDpiScale = 1f;
        private float restingScale = 1f;
        private float appliedScale = 1f;
        private readonly int testDpiValue;

        internal bool CommandBusy { get { return busy; } }

        public SettingsForm(BackendService service, TrayApplicationContext context, TraySettings settings, int testDpi = 0)
        {
            backend = service;
            trayContext = context;
            traySettings = settings;
            testDpiValue = testDpi;
            AutoScaleMode = AutoScaleMode.None;
            DoubleBuffered = true;
            InitializeVisualScale(testDpi);
            var area = Screen.PrimaryScreen.WorkingArea;
            Text = "SilentUpdate";
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(Math.Min(P(ReferenceWidth), area.Width - 40), Math.Min(P(ReferenceHeight), area.Height - 95));
            MinimumSize = SizeFromClientSize(new Size(P(MinimumReferenceWidth), P(MinimumReferenceHeight)));
            Font = Theme.Face(14);
            ForeColor = Theme.Ink;
            BackColor = Theme.Background;
            Icon = ExtractAssociatedIconOrNull();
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
            Theme.ApplyTheme(this);
            appliedScale = Theme.Scale;

            refresh.Tick += delegate { if (!IsDisposed && !Disposing && Visible) ReadStatus(); };
            VisibleChanged += delegate
            {
                if (refresh == null) return;
                try { refresh.Enabled = Visible && !allowClose; } catch (ObjectDisposedException) { }
            };
            Shown += delegate
            {
                if (prewarmed) return;
                try
                {
                    BeginInvoke(new Action(PrewarmEditorPages));
                    prewarmed = true;
                }
                catch { }
            };
            environmentTimer.Tick += delegate
            {
                if (IsDisposed || Disposing || environmentTimer == null) return;
                try { environmentTimer.Stop(); } catch (ObjectDisposedException) { return; }
                RefreshEnvironment();
            };
            resizeTimer.Tick += delegate
            {
                if (IsDisposed || Disposing || resizeTimer == null) return;
                try { resizeTimer.Stop(); } catch (ObjectDisposedException) { return; }
                ApplyWindowScaleNow();
            };
            try
            {
                SystemEvents.DisplaySettingsChanged += OnSystemDisplayChanged;
                SystemEvents.UserPreferenceChanged += OnSystemUserPreferenceChanged;
                environmentHooked = true;
            }
            catch { }
            FormClosing += delegate(object sender, FormClosingEventArgs e)
            {
                // WM_CLOSE sent directly (e.g. Process.CloseMainWindow) is TaskManagerClosing.
                if (!allowClose && (e.CloseReason == CloseReason.UserClosing || e.CloseReason == CloseReason.TaskManagerClosing))
                {
                    e.Cancel = true;
                    try { if (refresh != null) refresh.Stop(); } catch { }
                    try { if (environmentTimer != null) environmentTimer.Stop(); } catch { }
                    try { if (resizeTimer != null) resizeTimer.Stop(); } catch { }
                    Hide();
                }
            };
            FormClosed += delegate
            {
                UnhookEnvironment();
                try { if (refresh != null) refresh.Dispose(); } catch { }
                try { if (environmentTimer != null) environmentTimer.Dispose(); } catch { }
                try { if (resizeTimer != null) resizeTimer.Dispose(); } catch { }
                try { if (tips != null) tips.Dispose(); } catch { }
            };
            built = true;
        }

        internal static Icon ExtractAssociatedIconOrNull()
        {
            try { return Icon.ExtractAssociatedIcon(Application.ExecutablePath); }
            catch { return null; }
        }

        // ------------------------------------------------------------------
        // Scaling and layout
        // ------------------------------------------------------------------

        private static float DetectSystemDpiScale()
        {
            try
            {
                using (var graphics = Graphics.FromHwnd(IntPtr.Zero))
                {
                    float value = graphics.DpiX / 96f;
                    if (!float.IsNaN(value) && !float.IsInfinity(value)) return ClampScale(value);
                }
            }
            catch { }
            return 1f;
        }

        private static float ClampScale(float value)
        {
            if (float.IsNaN(value) || float.IsInfinity(value) || value <= 0f) return 1f;
            return Math.Max(0.5f, Math.Min(value, 4f));
        }

        private static float ComputeRestingScale(float dpiScale, Rectangle area)
        {
            dpiScale = ClampScale(dpiScale);
            float full = Math.Min(Math.Max(0.01f, (area.Width - 40) / (float)ReferenceWidth),
                                  Math.Max(0.01f, (area.Height - 95) / (float)ReferenceHeight));
            float minFit = Math.Min(Math.Max(0.01f, (area.Width - 40) / (float)MinimumReferenceWidth),
                                    Math.Max(0.01f, (area.Height - 95) / 580f));
            return ClampScale(Math.Min(Math.Max(dpiScale, full), minFit));
        }

        private void InitializeVisualScale(int testDpi)
        {
            activeDpiScale = testDpi > 0 ? ClampScale(testDpi / 96f) : DetectSystemDpiScale();
            restingScale = ComputeRestingScale(activeDpiScale, Screen.PrimaryScreen.WorkingArea);
            scaleApplying = true;
            try
            {
                Theme.SetDpiScale(activeDpiScale);
                Theme.SetWindowScale(restingScale / Math.Max(0.01f, Theme.BaseDpiScale));
            }
            finally { scaleApplying = false; }
            appliedScale = Theme.Scale;
        }

        private void Remember(Control control, Rectangle logical)
        {
            if (control == null) return;
            logicalBounds[control] = logical;
        }

        private void Remember(Control control, int x, int y, int width, int height)
        {
            Remember(control, new Rectangle(x, y, width, height));
        }

        private void UpdateLogicalHeight(Control control, int height)
        {
            Rectangle bounds;
            if (control != null && logicalBounds.TryGetValue(control, out bounds))
            {
                bounds.Height = Math.Max(1, height);
                logicalBounds[control] = bounds;
            }
        }

        private Size LogicalSizeOf(Control control)
        {
            if (control == this) return new Size(ReferenceWidth, ReferenceHeight);
            Rectangle bounds;
            if (control != null && logicalBounds.TryGetValue(control, out bounds))
                return new Size(bounds.Width, bounds.Height);
            return control != null ? control.ClientSize : Size.Empty;
        }

        private static Rectangle ComputeAnchoredBounds(Rectangle logical, AnchorStyles anchor, Size parentDesign, Size parentActual)
        {
            int left = P(logical.X), top = P(logical.Y), width = P(logical.Width), height = P(logical.Height);
            bool anchoredLeft = (anchor & AnchorStyles.Left) != 0;
            bool anchoredRight = (anchor & AnchorStyles.Right) != 0;
            bool anchoredTop = (anchor & AnchorStyles.Top) != 0;
            bool anchoredBottom = (anchor & AnchorStyles.Bottom) != 0;
            if (anchoredRight)
            {
                int rightMargin = Math.Max(0, parentDesign.Width - (logical.X + logical.Width));
                if (anchoredLeft)
                {
                    width = Math.Max(1, parentActual.Width - P(logical.X) - P(rightMargin));
                }
                else
                {
                    width = P(logical.Width);
                    left = parentActual.Width - P(rightMargin) - width;
                }
            }
            else if (left + width > parentActual.Width && parentActual.Width > 0)
            {
                // Keep controls that are wider than the squeezed window inside its client area.
                left = Math.Max(0, Math.Min(left, parentActual.Width - 1));
                width = Math.Max(1, Math.Min(width, parentActual.Width - left));
            }
            if (anchoredBottom)
            {
                int bottomMargin = Math.Max(0, parentDesign.Height - (logical.Y + logical.Height));
                if (anchoredTop)
                {
                    height = Math.Max(1, parentActual.Height - P(logical.Y) - P(bottomMargin));
                }
                else
                {
                    height = P(logical.Height);
                    top = parentActual.Height - P(bottomMargin) - height;
                }
            }
            return new Rectangle(left, top, width, height);
        }

        private void ApplyControlTree(Control parent, Size designSize)
        {
            if (parent == null || parent.IsDisposed) return;
            foreach (Control child in parent.Controls)
            {
                if (child == null || child.IsDisposed) continue;
                Rectangle logical;
                if (!logicalBounds.TryGetValue(child, out logical)) continue;
                if (IsEditorSheet(child))
                {
                    Size sheetDesign = LayoutEditorSheetForScale(child);
                    ApplyControlTree(child, sheetDesign);
                    continue;
                }
                Rectangle target = ComputeAnchoredBounds(logical, child.Anchor, designSize, parent.ClientSize);
                if (child.Bounds != target) child.SetBounds(target.X, target.Y, target.Width, target.Height);
                ApplyControlTree(child, new Size(logical.Width, logical.Height));
            }
        }

        private void ApplyLogicalLayout()
        {
            if (IsDisposed || Disposing || layoutApplying) return;
            layoutApplying = true;
            Dictionary<Canvas, Point> editorScroll = CaptureEditorScrollPositions();
            SuspendLayout();
            try
            {
                ApplyControlTree(this, new Size(ReferenceWidth, ReferenceHeight));
                for (int i = 0; i < layoutExtras.Count; i++)
                {
                    try { layoutExtras[i](); } catch { }
                }
                RestoreEditorScrollPositions(editorScroll);
            }
            finally
            {
                ResumeLayout(true);
                layoutApplying = false;
                Invalidate(true);
            }
        }

        private void UpdateMinimumSizeForScale()
        {
            try
            {
                Size minimum = SizeFromClientSize(new Size(P(MinimumReferenceWidth), P(MinimumReferenceHeight)));
                if (MinimumSize != minimum) MinimumSize = minimum;
            }
            catch { }
        }

        private void ApplyTotalScale(float totalScale, bool resizeWindow, bool dpiChanged)
        {
            if (IsDisposed || Disposing) return;
            totalScale = ClampScale(totalScale);
            float oldScale = Theme.Scale;
            bool changed = dpiChanged || Math.Abs(totalScale - oldScale) > 0.0005f;
            if (!changed)
            {
                appliedScale = Theme.Scale;
                return;
            }
            Size oldClient = ClientSize;
            scaleApplying = true;
            try
            {
                if (dpiChanged) Theme.SetDpiScale(activeDpiScale);
                float zoom = totalScale / Math.Max(0.01f, Theme.BaseDpiScale);
                Theme.SetWindowScale(zoom);
                appliedScale = Theme.Scale;
                if (resizeWindow && WindowState == FormWindowState.Normal && oldScale > 0.01f && !IsDisposed)
                {
                    UpdateMinimumSizeForScale();
                    float ratio = Theme.Scale / oldScale;
                    Rectangle area = Screen.FromControl(this).WorkingArea;
                    int minWidth = P(MinimumReferenceWidth), minHeight = P(MinimumReferenceHeight);
                    int width = Math.Max(minWidth, (int)Math.Round(oldClient.Width * ratio));
                    int height = Math.Max(minHeight, (int)Math.Round(oldClient.Height * ratio));
                    width = Math.Min(width, Math.Max(minWidth, area.Width));
                    height = Math.Min(height, Math.Max(minHeight, area.Height));
                    ClientSize = new Size(width, height);
                }
                UpdateMinimumSizeForScale();
            }
            finally { scaleApplying = false; }
            ApplyLogicalLayout();
        }

        private float ComputeWindowFitScale()
        {
            Size client = ClientSize;
            if (client.Width <= 0 || client.Height <= 0) return restingScale;
            float fit = Math.Min(client.Width / (float)ReferenceWidth, client.Height / (float)ReferenceHeight);
            if (float.IsNaN(fit) || float.IsInfinity(fit) || fit <= 0f) return restingScale;
            return ClampScale(fit);
        }

        private float ComputeTargetWindowScale()
        {
            float fit = ComputeWindowFitScale();
            return ClampScale(Math.Max(restingScale, fit));
        }

        private void ApplyWindowScaleNow()
        {
            if (!built || IsDisposed || Disposing || scaleApplying || layoutApplying) return;
            if (WindowState == FormWindowState.Minimized) return;
            float target = ComputeTargetWindowScale();
            if (Math.Abs(target - Theme.Scale) > 0.008f)
            {
                resizeLayoutPending = false;
                ApplyTotalScale(target, false, false);
            }
            else if (resizeLayoutPending)
            {
                resizeLayoutPending = false;
                ApplyLogicalLayout();
            }
        }

        protected override void OnResize(EventArgs e)
        {
            base.OnResize(e);
            if (!built || IsDisposed || Disposing || scaleApplying || layoutApplying) return;
            if (WindowState == FormWindowState.Minimized) return;
            resizeLayoutPending = true;
            try
            {
                resizeTimer.Stop();
                if (WindowState == FormWindowState.Maximized) ApplyWindowScaleNow();
                else resizeTimer.Start();
            }
            catch (ObjectDisposedException) { return; }
        }

        protected override void WndProc(ref Message m)
        {
            base.WndProc(ref m);
            if (!built || IsDisposed || Disposing) return;
            if (m.Msg == WM_DPICHANGED)
            {
                int dpi = (int)(m.WParam.ToInt64() & 0xFFFF);
                if (dpi > 0) HandleDpiChanged(dpi);
            }
            else if (m.Msg == WM_SETTINGCHANGE)
            {
                ScheduleEnvironmentRefresh();
            }
        }

        private void HandleDpiChanged(int dpi)
        {
            if (IsDisposed || Disposing) return;
            if (InvokeRequired)
            {
                try { BeginInvoke(new Action(delegate { HandleDpiChanged(dpi); })); } catch { }
                return;
            }
            if (testDpiValue > 0) return; // tests keep their requested simulated DPI
            activeDpiScale = ClampScale(dpi / 96f);
            Rectangle area = Screen.FromControl(this).WorkingArea;
            restingScale = ComputeRestingScale(activeDpiScale, area);
            float target = WindowState == FormWindowState.Maximized ? ComputeTargetWindowScale() : restingScale;
            try { resizeTimer.Stop(); } catch (ObjectDisposedException) { }
            ApplyTotalScale(target, true, true);
        }

        private void ScheduleEnvironmentRefresh()
        {
            if (IsDisposed || Disposing || !built) return;
            if (InvokeRequired)
            {
                try { BeginInvoke(new Action(ScheduleEnvironmentRefresh)); } catch { }
                return;
            }
            try { environmentTimer.Stop(); environmentTimer.Start(); } catch (ObjectDisposedException) { }
        }

        private void RefreshEnvironment()
        {
            if (IsDisposed || Disposing || !built) return;
            if (InvokeRequired)
            {
                try { BeginInvoke(new Action(RefreshEnvironment)); } catch { }
                return;
            }
            float newDpiScale = activeDpiScale;
            if (testDpiValue <= 0)
            {
                try
                {
                    using (Graphics g = Graphics.FromHwnd(Handle))
                        newDpiScale = ClampScale(g.DpiX / 96f);
                }
                catch { }
            }
            bool dpiChanged = Math.Abs(newDpiScale - activeDpiScale) > 0.002f;
            if (dpiChanged) activeDpiScale = newDpiScale;
            Rectangle area = Screen.FromControl(this).WorkingArea;
            float newResting = ComputeRestingScale(activeDpiScale, area);
            bool restingChanged = Math.Abs(newResting - restingScale) > 0.002f;
            if (restingChanged) restingScale = newResting;
            float target = ComputeTargetWindowScale();
            bool scaleChanged = dpiChanged || restingChanged || Math.Abs(target - Theme.Scale) > 0.008f;

            bool themeChanged = false;
            scaleApplying = true;
            try { themeChanged = Theme.RefreshSystemTheme(); }
            catch { }
            finally { scaleApplying = false; }

            if (scaleChanged)
            {
                try { resizeTimer.Stop(); } catch (ObjectDisposedException) { }
                ApplyTotalScale(target, true, dpiChanged);
            }
            else if (themeChanged)
            {
                // Theme.RefreshSystemTheme refreshed tracked controls; repaint the frame.
                Invalidate(true);
            }
        }

        private void OnSystemDisplayChanged(object sender, EventArgs e) { ScheduleEnvironmentRefresh(); }

        private void OnSystemUserPreferenceChanged(object sender, UserPreferenceChangedEventArgs e) { ScheduleEnvironmentRefresh(); }

        private void UnhookEnvironment()
        {
            if (environmentHooked)
            {
                environmentHooked = false;
                try { SystemEvents.DisplaySettingsChanged -= OnSystemDisplayChanged; } catch { }
                try { SystemEvents.UserPreferenceChanged -= OnSystemUserPreferenceChanged; } catch { }
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) UnhookEnvironment();
            base.Dispose(disposing);
        }

        private T Place<T>(Control host, T child, int x, int y, int width, int height,
                           AnchorStyles anchor = AnchorStyles.Left | AnchorStyles.Top) where T : Control
        {
            child.SetBounds(P(x), P(y), P(width), P(height));
            host.Controls.Add(child);
            child.Anchor = anchor;
            Remember(child, x, y, width, height);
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
                    e.Graphics.DrawLine(p, P(36), P(316), P(36), P(430));
                }
            };
            Place(rail, Theme.Label("SilentUpdate", 17, Theme.Ink, true), 60, 23, 131, 40);
            for (int i = 0; i < titles.Length; i++)
            {
                int n = i;
                int navX = i >= 3 && i <= 5 ? 28 : 13;
                int navWidth = i >= 3 && i <= 5 ? 151 : 166;
                int navY = i <= 2 ? 94 + 48 * i : (i <= 5 ? 304 + 48 * (i - 3) : 94 + 48 * i + 35);
                var item = Place(rail, new CommandButton(titles[i], "nav", icons[i], delegate { SelectPage(n); }),
                    navX, navY, navWidth, 42);
                if (i == 6)
                {
                    item.Top = rail.Height - P(92);
                    item.Anchor = AnchorStyles.Left | AnchorStyles.Bottom;
                    Remember(item, 13, ReferenceHeight - 92, 166, 42);
                }
                nav.Add(item);
            }
            settingsEntry = Place(rail, new CommandButton("设置", "nav", "policy", OpenSettingsSection), 13, 264, 166, 32);
            settingsEntry.AccessibleName = "设置分组";
            tips.SetToolTip(settingsEntry, "打开设置：运行计划、安全条件、更新策略");
            var version = Place(rail, Theme.Label("v" + AppEnvironment.AppVersion + "   ·   当前用户", 12, Theme.Muted), 28, 0, 152, 24);
            version.Top = rail.Height - P(44);
            version.Anchor = AnchorStyles.Left | AnchorStyles.Bottom;
            Remember(version, 28, ReferenceHeight - 44, 152, 24);
            title = Place(this, Theme.Label("", 24, Theme.Ink, true), 222, 19, 230, 48);
            status = Place(this, Theme.Label("", 13, Theme.Muted), 456, 27, 220, 32);
            status.TextAlign = ContentAlignment.MiddleRight;
            status.Width = ClientSize.Width - status.Left - P(85);
            status.Anchor = Stretch;
            Remember(status, 456, 27, ReferenceWidth - 456 - 85, 32);
            var reload = Place(this, new CommandButton("", "outline", "refresh", RefreshCurrent), 0, 26, 36, 34);
            reload.Left = ClientSize.Width - P(68);
            reload.Anchor = RightTop;
            Remember(reload, ReferenceWidth - 68, 26, 36, 34);
            reload.AccessibleName = "刷新";
            tips.SetToolTip(reload, "刷新运行状态  (F5)");
            progress = Place(this, new ProgressBar { Style = ProgressBarStyle.Marquee, Visible = false }, 224, 72, 824, 3, Stretch);
            progress.Width = ClientSize.Width - progress.Left - P(32);
            Remember(progress, 224, 72, ReferenceWidth - 224 - 32, 3);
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
                Remember(page, 224, 82, 824, 598);
                page.Anchor = Fill;
                page.Bounds = ComputeAnchoredBounds(new Rectangle(224, 82, 824, 598), Fill,
                    new Size(ReferenceWidth, ReferenceHeight), ClientSize);
            }
        }

        private void PrewarmEditorPages()
        {
            if (IsDisposed || Disposing) return;
            // Create handles for the two long settings pages off the navigation click
            // path so switching to 安全条件 / 更新策略 does not stall the UI.
            for (int i = 4; i <= 5 && i < pages.Count; i++) PrewarmHandles(pages[i]);
        }

        private static void PrewarmHandles(Control control)
        {
            if (control == null || control.IsDisposed) return;
            try
            {
                IntPtr ignored = control.Handle;
                if (ignored == IntPtr.Zero) return;
            }
            catch { return; }
            foreach (Control child in control.Controls) PrewarmHandles(child);
        }

        private void OpenSettingsSection()
        {
            SelectPage(current >= 3 && current <= 5 ? current : 3);
        }

        private void SelectPage(int index)
        {
            if (index < 0 || index >= pages.Count) return;
            int previous = current;
            bool changed = previous != index || !pages[index].Visible;
            if (changed)
            {
                SuspendLayout();
                try
                {
                    if (previous != index && previous >= 0 && previous < pages.Count)
                    {
                        pages[previous].Visible = false;
                        nav[previous].Selected = false;
                        nav[previous].Invalidate();
                    }
                    current = index;
                    pages[index].Visible = true;
                    nav[index].Selected = true;
                    nav[index].Invalidate();
                    title.Text = titles[index];
                }
                finally { ResumeLayout(true); }
            }
            else
            {
                title.Text = titles[index];
            }
            if (settingsEntry != null)
            {
                bool inSettings = current >= 3 && current <= 5;
                if (settingsEntry.Selected != inSettings)
                {
                    settingsEntry.Selected = inSettings;
                    settingsEntry.Invalidate();
                }
            }
            RefreshCurrent();
        }

        protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
        {
            if (keyData == Keys.F5) { RefreshCurrent(); return true; }
            if (keyData == (Keys.Control | Keys.S) && current >= 3 && current <= 5) { SaveSettings(); return true; }
            if (keyData == (Keys.Control | Keys.Tab)) { SelectPage((current + 1) % pages.Count); return true; }
            return base.ProcessCmdKey(ref msg, keyData);
        }

        public void PrepareForExit()
        {
            allowClose = true;
            try { refresh.Stop(); } catch { }
            try { environmentTimer.Stop(); } catch { }
            try { resizeTimer.Stop(); } catch { }
        }

        public void RestoreFromTray()
        {
            if (IsDisposed || Disposing) return;
            if (!Visible) Show();
            if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
            ScheduleEnvironmentRefresh();
            ApplyWindowScaleNow();
            RefreshCurrent();
        }

        public void OnBootstrapCompleted(bool success, string message)
        {
            if (IsDisposed || Disposing) return;
            ready = success && backend.Runtime.Exists;
            bootstrapFailed = !success;
            bootstrapMessage = message;
            if (!success) ClearCommandNotice();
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
            if (current == 2)
            {
                RefreshHistory();
                RefreshLogs();
            }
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
            repairButton = new CommandButton("授权修复后台", "white", "shield", RepairBackend);
            repairButton.AccessibleName = "授权修复后台";
            repairButton.Visible = false;
            Place(sky, repairButton, 404, 125, 158, 39);
            tips.SetToolTip(repairButton, "旧版管理员后台需要升级或权限不一致。点击后由 Windows 请求授权修复后台；不会自动提权，取消后可再次点击重试。");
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
            Action layoutStrip = delegate
            {
                if (strip.IsDisposed) return;
                for (int i = 0; i < strip.Controls.Count; i++)
                {
                    var cell = strip.Controls[i];
                    cell.SetBounds(i * strip.Width / 4, 0, strip.Width / 4, strip.Height);
                    ApplyControlTree(cell, new Size(206, 100));
                }
            };
            strip.Resize += delegate { layoutStrip(); };
            layoutExtras.Add(layoutStrip);
            strip.Paint += delegate(object sender, PaintEventArgs e)
            {
                using (var pen = new Pen(Theme.Line)) e.Graphics.DrawLine(pen, 0, strip.Height - 1, strip.Width, strip.Height - 1);
            };
            Place(page, Theme.Label("最近更新", 18, Theme.Ink, true), 0, 324, 100, 37);
            lastRun = Place(page, Theme.Label("", 13, Theme.Muted), 102, 325, 600, 37, Stretch);
            Place(page, new CommandButton("查看全部", "link", "history", delegate { SelectPage(2); }), 719, 326, 105, 34, RightTop);
            scopeNotice = Place(page, new CommandButton("", "link", "shield", OpenScopeSettings), 0, 368, 824, 30, Stretch);
            scopeNotice.Visible = false;
            commandNotice = Theme.Label("", 13, Theme.Ink);
            commandNotice.AutoEllipsis = false;
            commandNotice.AccessibleName = "维护结果提示";
            commandNotice.Visible = false;
            Place(page, commandNotice, 0, 404, 824, 30, Stretch);
            recent = MakeGrid(page, 372, 226, new[] { "软件", "版本变化", "结果", "时间" }, 32, 32, 15, 21);
        }

        private void OpenScopeSettings()
        {
            SelectPage(3);
            FocusEditorField(3, "elevation.enabled");
        }

        private bool IsAdminRepairNeeded()
        {
            if (ready || backend == null) return false;
            try { return backend.NeedsAdminRepairNonBlocking; }
            catch { return false; }
        }

        private void RepairBackend()
        {
            if (IsDisposed || Disposing) return;
            if (repairing || busy) { WarnBusy(); return; }
            if (!IsAdminRepairNeeded()) { RefreshCurrent(); return; }
            ClearCommandNotice();
            repairing = true;
            repairMessage = "";
            SetBusy(true, "正在请求管理员授权并修复后台…");
            if (repairButton != null) { repairButton.Enabled = false; repairButton.Invalidate(); }
            System.Threading.ThreadPool.QueueUserWorkItem(delegate
            {
                string lastLog = "";
                CliResult result = null;
                try
                {
                    result = backend.RepairAdminBackend(delegate(string message)
                    {
                        if (!string.IsNullOrEmpty(message)) lastLog = message;
                    });
                }
                catch (Exception ex)
                {
                    result = new CliResult();
                    result.ExitCode = 1;
                    result.Error = ex.Message;
                }
                PostToUi(delegate { FinishRepair(result, lastLog); });
            });
        }

        private static bool IsCancellationMessage(string message)
        {
            if (string.IsNullOrEmpty(message)) return false;
            return message.IndexOf("取消", StringComparison.Ordinal) >= 0 ||
                   message.IndexOf("cancel", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        private void FinishRepair(CliResult result, string lastLog)
        {
            if (IsDisposed || Disposing) { repairing = false; busy = false; return; }
            repairing = false;
            if (result != null && result.Success)
            {
                repairMessage = "";
                SetBusy(false, "");
                try { backend.RefreshRuntime(); } catch { }
                OnBootstrapCompleted(true, "后台组件已修复并就绪。");
                if (trayContext != null)
                {
                    try { trayContext.OnBackendRepaired(); } catch { }
                }
                if (!IsDisposed) Note("后台已修复，可以继续保存设置。", Theme.Green);
                RefreshCurrent();
                return;
            }
            string failure = result == null ? "" : (result.Combined ?? "").Trim();
            if (failure.Length == 0) failure = lastLog ?? "";
            if (failure.Length == 0) failure = "管理员授权未完成。";
            repairMessage = IsCancellationMessage(failure)
                ? "授权已取消，可再次点击“授权修复后台”重试。"
                : "后台修复未完成：" + failure + " 可再次点击“授权修复后台”重试。";
            SetBusy(false, "");
            RefreshCurrent();
            try
            {
                AppEnvironment.WriteTrayLog("backend repair failed: " + failure);
            }
            catch { }
            Warn(repairMessage);
        }

        private static bool IsOrphanProcessActive(Data orphan)
        {
            if (orphan == null) return false;
            int pid = JsonUtil.GetInt(orphan, "processId", 0);
            if (pid <= 0) return false;
            try
            {
                using (Process process = Process.GetProcessById(pid))
                {
                    if (process.HasExited) return false;
                    DateTime startedUtc = DateTime.MinValue;
                    bool hasStarted = false;
                    try
                    {
                        startedUtc = process.StartTime.ToUniversalTime();
                        hasStarted = true;
                    }
                    catch { }
                    string expectedText = JsonUtil.GetString(orphan, "processStartTimeUtc", "");
                    DateTime expectedUtc;
                    if (!string.IsNullOrEmpty(expectedText) &&
                        DateTime.TryParse(expectedText, CultureInfo.InvariantCulture,
                            DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out expectedUtc))
                    {
                        if (!hasStarted) return true;
                        return Math.Abs((startedUtc - expectedUtc.ToUniversalTime()).TotalSeconds) <= 2.0;
                    }
                    string detectedText = JsonUtil.GetString(orphan, "detectedAtUtc", "");
                    DateTime detectedUtc;
                    if (hasStarted && !string.IsNullOrEmpty(detectedText) &&
                        DateTime.TryParse(detectedText, CultureInfo.InvariantCulture,
                            DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out detectedUtc))
                    {
                        if (startedUtc > detectedUtc.ToUniversalTime().AddSeconds(30)) return false;
                    }
                    return true;
                }
            }
            catch (ArgumentException) { return false; }
            catch (InvalidOperationException) { return false; }
            catch { return false; }
        }

        private static bool HasFreshHeartbeat(Data monitor, Data config)
        {
            if (monitor == null) return false;
            string raw = JsonUtil.GetString(monitor, "lastHeartbeatAt", "");
            DateTime heartbeat;
            if (string.IsNullOrEmpty(raw) ||
                !DateTime.TryParse(raw, CultureInfo.InvariantCulture,
                    DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out heartbeat))
                return false;
            double interval = JsonUtil.GetDouble(JsonUtil.GetDict(config, "monitor"), "intervalSeconds", 60);
            double maxAge = Math.Max(180, Math.Max(1, interval) * 3 + 30);
            double age = (DateTime.UtcNow - heartbeat).TotalSeconds;
            return age <= maxAge && age >= -300;
        }

        private bool HasActiveCommandNotice()
        {
            return commandNotice != null && !string.IsNullOrEmpty(commandNoticeText) &&
                DateTime.UtcNow < commandNoticeUntil;
        }

        private void ShowCommandNotice(string summary, Color color, int seconds)
        {
            if (IsDisposed || commandNotice == null) return;
            string text = string.IsNullOrWhiteSpace(summary) ? "维护命令已完成。" : summary.Trim();
            string[] rawLines = text.Replace("\r", "").Split('\n')
                .Select(line => line.Trim()).Where(line => line.Length > 0).Take(7).ToArray();
            if (rawLines.Length == 0) rawLines = new[] { "维护命令已完成。" };
            text = string.Join("\r\n", rawLines);
            commandNoticeText = text;
            commandNoticeHeadline = rawLines[0];
            commandNoticeColor = color;
            commandNoticeUntil = DateTime.UtcNow.AddSeconds(Math.Max(5, seconds));
            int visualLines = 0;
            foreach (string line in rawLines) visualLines += Math.Max(1, (line.Length + 59) / 60);
            commandNoticeHeight = Math.Min(140, Math.Max(28, 18 * visualLines + 8));
            if (commandNotice.Text != text) commandNotice.Text = text;
            commandNotice.ForeColor = color;
            commandNoticeShown = true;
            commandNotice.Visible = true;
            RefreshOverviewNoticeLayout();
            ApplyCommandNoticeToStateLabels();
        }

        private void ClearCommandNotice()
        {
            if (commandNotice == null) return;
            bool wasVisible = commandNoticeShown;
            commandNoticeText = "";
            commandNoticeHeadline = "";
            commandNoticeUntil = DateTime.MinValue;
            commandNotice.Visible = false;
            commandNoticeShown = false;
            if (commandNotice.Text.Length > 0) commandNotice.Text = "";
            if (wasVisible && built && !layoutApplying && !scaleApplying) RefreshOverviewNoticeLayout();
        }

        private void ExpireCommandNoticeIfNeeded()
        {
            if (commandNotice == null) return;
            if (!string.IsNullOrEmpty(commandNoticeText) && DateTime.UtcNow >= commandNoticeUntil)
            {
                commandNoticeText = "";
                commandNoticeHeadline = "";
                commandNoticeUntil = DateTime.MinValue;
                commandNoticeShown = false;
                commandNotice.Visible = false;
                if (commandNotice.Text.Length > 0) commandNotice.Text = "";
                if (built && !layoutApplying && !scaleApplying) RefreshOverviewNoticeLayout();
            }
        }

        private void ApplyCommandNoticeToStateLabels()
        {
            if (!HasActiveCommandNotice()) return;
            if (status != null && !status.IsDisposed)
            {
                status.Text = commandNoticeHeadline;
                status.ForeColor = commandNoticeColor;
            }
            if (detail != null && !detail.IsDisposed)
            {
                detail.Text = commandNoticeHeadline;
                detail.ForeColor = Color.White;
            }
        }

        private void RefreshOverviewNoticeLayout()
        {
            if (recent == null) return;
            int top = 368;
            bool scopeVisible = scopeNotice != null && scopeNoticeShown;
            bool noticeVisible = commandNotice != null && commandNoticeShown;
            if (scopeVisible)
            {
                Remember(scopeNotice, 0, top, 824, 30);
                top += 36;
            }
            if (noticeVisible)
            {
                int height = Math.Max(28, Math.Min(140, commandNoticeHeight));
                Remember(commandNotice, 0, top, 824, height);
                top += height + 6;
            }
            int gridTop = (!scopeVisible && !noticeVisible) ? 372 : top;
            int gridHeight = Math.Max(0, 598 - gridTop);
            Remember(recent, 0, gridTop, 824, gridHeight);
            if (built && !layoutApplying && !scaleApplying) ApplyLogicalLayout();
        }

        private void UpdateScopeNotice()
        {
            if (scopeNotice == null || IsDisposed) return;
            bool show = ready && !currentElevationEnabled;
            string text = show ? "普通权限下仅更新当前用户范围 · 开启管理员模式以允许机器范围软件" : "";
            bool changed = scopeNoticeShown != show;
            if (scopeNotice.Text != text) scopeNotice.Text = text;
            if (changed)
            {
                scopeNoticeShown = show;
                scopeNotice.Visible = show;
                if (recent != null) RefreshOverviewNoticeLayout();
            }
            UpdateScopeGuide();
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
            ExpireCommandNoticeIfNeeded();
            var info = backend.Runtime;
            var state = Read(info.StatePath);
            var control = Read(info.ControlPath);
            var config = Read(info.ConfigPath);
            var monitor = JsonUtil.GetDict(state, "monitor");
            var maintenance = JsonUtil.GetDict(state, "lastMaintenance");
            var window = JsonUtil.GetDict(JsonUtil.GetDict(config, "schedule"), "window");
            var active = JsonUtil.GetDict(state, "activePackage");
            var orphan = JsonUtil.GetDict(state, "orphanProcess");
            bool orphanActive = IsOrphanProcessActive(orphan);
            var reasons = JsonUtil.GetStringList(state, "lastPauseReasons");
            bool paused = IsPaused(control);
            bool reportedRunning = JsonUtil.GetBool(monitor, "running", false);
            bool heartbeatFresh = HasFreshHeartbeat(monitor, config);
            string stage = JsonUtil.GetString(state, "phase", "starting");
            // A stale heartbeat (for example after auto-start was disabled) must not
            // leave the window claiming the background monitor is still running. A
            // long package installation can legitimately outlive the heartbeat window.
            bool running = reportedRunning && (heartbeatFresh || (stage == "maintaining" && active != null));
            bool repairNeeded = bootstrapFailed && !ready && IsAdminRepairNeeded();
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
            if (orphanActive) { heading = "等待安装程序退出"; text = JsonUtil.GetString(orphan, "packageId", "") + " 已超时，后续更新暂缓。"; }
            else if (orphan != null) { heading = "安装程序已结束"; text = JsonUtil.GetString(orphan, "packageId", "") + " 的超时安装程序已结束，不再阻塞后续更新。"; }
            if (!ready)
            {
                if (repairNeeded)
                {
                    heading = "需要授权修复后台";
                    text = (repairMessage.Length > 0 ? repairMessage + "\r\n" : "旧版管理员后台需要升级，或计划任务权限不一致。\r\n") +
                        "点击“授权修复后台”，在 Windows 授权后完成修复；不会自动提权，取消后可再次点击重试。";
                }
                else
                {
                    heading = bootstrapFailed ? "后台启动失败" : "正在启动";
                    text = bootstrapMessage;
                }
            }
            if (ready && running && stage == "paused" && !paused && reasons.Contains("manual_paused"))
                { heading = "等待重新评估"; text = "自动维护已恢复，下次检查时重新评估。"; }
            if (repairButton != null)
            {
                if (repairButtonShown != repairNeeded)
                {
                    repairButtonShown = repairNeeded;
                    repairButton.Visible = repairNeeded;
                }
                bool canRepair = repairNeeded && !busy && !repairing;
                if (repairButton.Enabled != canRepair) repairButton.Enabled = canRepair;
                if (repairNeeded) repairButton.Invalidate();
            }
            if (!busy)
            {
                status.Text = !ready ? (repairNeeded ? "需要授权修复后台" : heading) : paused ? "自动维护已暂停" : running ? "后台监控中" : "监控未运行";
                status.ForeColor = repairNeeded ? Theme.Amber : ready && running && !paused ? Theme.Green : Theme.Muted;
                foreach (var button in actions) button.Enabled = ready;
                UpdateQueueSelectionState();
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
            if (HasActiveCommandNotice()) ApplyCommandNoticeToStateLabels();
            else if (detail != null && !detail.IsDisposed)
                detail.ForeColor = Color.FromArgb(228, 238, 255);
            if (current == 1 && !showPreview) ShowQueue(queue);
            if (current == 0 || current == 2)
            {
                try
                {
                    if (File.GetLastWriteTimeUtc(info.HistoryPath) != historyStamp) RefreshHistory();
                }
                catch { }
            }
            currentElevationEnabled = ReadElevationEnabled(config);
            UpdateScopeNotice();
        }

        private void PauseMenu()
        {
            if (IsDisposed) return;
            if (busy) { WarnBusy(); return; }
            if (!ready) { Warn("后台组件尚未就绪，请稍候再试。"); return; }
            if (IsPaused(Read(backend.Runtime.ControlPath))) { TriggerPauseToggle(); return; }
            var menu = new ContextMenuStrip { Font = Theme.Face(14) };
            menu.Items.Add("暂停 1 小时", null, delegate { PauseFor(60); });
            menu.Items.Add("暂停 4 小时", null, delegate { PauseFor(240); });
            menu.Items.Add("暂停 24 小时", null, delegate { PauseFor(1440); });
            menu.Items.Add("暂停至手动恢复", null, delegate { PauseFor(0); });
            menu.Closed += delegate { menu.Dispose(); };
            Theme.StyleMenu(menu);
            menu.Show(pause, 0, pause.Height);
        }

        private void WarnBusy()
        {
            Warn("已有操作正在进行，请等待当前操作完成后再试。");
        }

        private bool CheckCanStartCommand()
        {
            if (IsDisposed || Disposing) return false;
            if (busy) { WarnBusy(); return false; }
            if (!ready)
            {
                Warn(bootstrapFailed ? "后台启动失败，暂时无法执行操作。" : "后台组件尚未就绪，请稍候再试。");
                return false;
            }
            return true;
        }

        public void TriggerPauseToggle()
        {
            if (!CheckCanStartCommand()) return;
            if (IsPaused(Read(backend.Runtime.ControlPath))) RunCommand("resume", "正在恢复自动维护…", 40);
            else PauseFor(0);
        }
        public void PauseFor(int minutes)
        {
            if (!CheckCanStartCommand()) return;
            RunCommand(minutes > 0 ? "pause --minutes " + minutes : "pause", "正在暂停自动维护…", 40);
        }
        public void TriggerCheck()
        {
            if (!CheckCanStartCommand()) return;
            RunCommand("check --json", "正在检查更新…", 600);
        }
        public void TriggerUpdate()
        {
            if (!CheckCanStartCommand()) return;
            if (MessageBox.Show(this, "手动维护将跳过空闲等待、暂停和维护时段，仍会检查电源与资源。将按已保存的策略处理队列或执行到期的发现。继续吗？",
                "立即维护", MessageBoxButtons.OKCancel, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) == DialogResult.OK)
                RunCommand("update --json", "正在执行手动维护…", 86400);
        }

        private void SetBusy(bool value, string text)
        {
            busy = value;
            foreach (var button in actions) button.Enabled = !busy && ready;
            progress.Visible = busy;
            status.Text = text;
            status.ForeColor = Theme.Blue;
            if (built)
            {
                try { UpdateQueueSelectionState(); } catch { }
            }
        }

        private bool IsUpdateCommand(string command)
        {
            if (string.IsNullOrEmpty(command)) return false;
            string trimmed = command.TrimStart();
            return trimmed.Equals("update", StringComparison.OrdinalIgnoreCase) ||
                   trimmed.StartsWith("update ", StringComparison.OrdinalIgnoreCase);
        }

        private void PostToUi(Action action)
        {
            if (action == null) return;
            if (trayContext != null)
            {
                trayContext.PostToUi(action);
                return;
            }
            if (IsDisposed || Disposing) return;
            if (IsHandleCreated)
            {
                try { BeginInvoke(action); return; }
                catch { }
            }
            if (IsDisposed || Disposing) return;
            action();
        }

        private void RunCommand(string command, string text, int timeout)
        {
            if (!CheckCanStartCommand()) return;
            if (string.IsNullOrWhiteSpace(command)) return;
            ClearCommandNotice();
            SetBusy(true, text);
            try
            {
                backend.RunCliAsync(command, timeout, delegate(CliResult result)
                {
                    PostToUi(delegate
                    {
                        try { CompleteCommand(command, result); }
                        finally { if (IsUpdateCommand(command)) ResetUpdateProgressUi(); }
                    });
                }, delegate(CliProgress progress)
                {
                    PostToUi(delegate
                    {
                        if (IsUpdateCommand(command)) ShowUpdateProgress(progress);
                    });
                });
            }
            catch (Exception ex)
            {
                SetBusy(false, "");
                RefreshCurrent();
                Warn("无法启动操作：" + ex.Message);
            }
        }

        private void CompleteCommand(string command, CliResult result)
        {
            if (IsDisposed || Disposing) { busy = false; return; }
            bool updateCommand = IsUpdateCommand(command);
            bool selectedUpdate = updateCommand && command.IndexOf("--id", StringComparison.OrdinalIgnoreCase) >= 0;
            bool jsonOutput = command.IndexOf("--json", StringComparison.OrdinalIgnoreCase) >= 0;
            SetBusy(false, "");
            try
            {
                if (updateCommand)
                {
                    try { RefreshQueueAfterOperation(); } catch { }
                }
                RefreshCurrent();
                if (result == null) throw new InvalidOperationException("后台命令未返回结果。");
                if (result.TimedOut)
                    throw new TimeoutException("等待命令超时。请在“历史与日志”中确认进度；正在运行的进程会继续。");
                if (command == "check --json")
                {
                    var plan = JsonUtil.ParseObject(result.Output);
                    if (!result.Success || !JsonUtil.GetBool(plan, "DiscoverySucceeded", false))
                        throw new Exception(JsonUtil.GetString(plan, "DiscoveryErrorText", FallbackResultText(result, "检查更新失败。")));
                    ShowPreview(plan);
                }
                else if (updateCommand)
                {
                    Data json = null;
                    bool parsedJson = TryParseUpdateJson(result, out json);
                    if (parsedJson)
                    {
                        UpdateFeedback feedback = BuildUpdateFeedback(json, selectedUpdate, result);
                        ShowCommandNotice(feedback.Text, feedback.Color, 30);
                    }
                    else if (jsonOutput && LooksLikeJson(result.Output) || jsonOutput && LooksLikeJson(result.Combined))
                    {
                        string fallback = result != null && result.Success
                            ? "维护结果：操作已完成。\r\n命令返回了无法解析的结果，请查看“历史与日志”。"
                            : "维护未完成：结果无法解析，请查看“历史与日志”或稍后重试。";
                        ShowCommandNotice(fallback, result != null && result.Success ? Theme.Green : Theme.Red, 30);
                    }
                    else
                    {
                        string output = FallbackResultText(result, result.Success
                            ? (selectedUpdate ? "选中的项目已完成处理。" : "手动维护已完成。")
                            : "维护未完成，退出码 " + result.ExitCode + "。");
                        if (!result.Success)
                        {
                            if (IsCancellationMessage(output))
                                MessageBox.Show(this, "操作已取消，未执行任何更改。", "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Information);
                            else
                                MessageBox.Show(this, output, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                        }
                        else
                        {
                            // Non-JSON success (legacy/test adapters) retains the single result dialog.
                            MessageBox.Show(this, output, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Information);
                        }
                    }
                }
                else if (!result.Success)
                {
                    string output = FallbackResultText(result, "命令失败，退出码 " + result.ExitCode + "。");
                    MessageBox.Show(this, output, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                }
            }
            catch (Exception ex)
            {
                string extra = result == null || string.IsNullOrEmpty(result.Error) ? "" : Environment.NewLine + result.Error;
                Warn(ex.Message + extra);
            }
            finally
            {
                if (!IsDisposed && !Disposing) RefreshCurrent();
            }
        }

        private static string FallbackResultText(CliResult result, string fallback)
        {
            if (result == null) return fallback ?? "";
            string combined = (result.Combined ?? "").Trim();
            if (combined.Length > 0) return combined;
            string output = (result.Output ?? "").Trim();
            if (output.Length > 0) return output;
            string error = (result.Error ?? "").Trim();
            if (error.Length > 0) return error;
            return fallback ?? "";
        }

        private sealed class UpdateFeedback
        {
            public string Text = "";
            public Color Color = Theme.Muted;
        }

        private static bool LooksLikeJson(string text)
        {
            if (string.IsNullOrWhiteSpace(text)) return false;
            string trimmed = text.TrimStart();
            return trimmed.StartsWith("{", StringComparison.Ordinal) || trimmed.StartsWith("[", StringComparison.Ordinal);
        }

        private static bool TryParseUpdateJson(CliResult result, out Data data)
        {
            data = null;
            if (result == null) return false;
            string[] candidates = new string[] { result.Output, result.Combined };
            for (int i = 0; i < candidates.Length; i++)
            {
                string raw = candidates[i];
                if (string.IsNullOrWhiteSpace(raw)) continue;
                string trimmed = raw.Trim();
                int first = trimmed.IndexOf('{');
                int last = trimmed.LastIndexOf('}');
                if (first < 0 || last <= first) continue;
                try
                {
                    Data parsed = JsonUtil.ParseObject(trimmed.Substring(first, last - first + 1));
                    if (parsed != null && parsed.Count > 0 &&
                        JsonUtil.GetAny(parsed, "Outcome", null) != null)
                    {
                        data = parsed;
                        return true;
                    }
                }
                catch { }
            }
            return false;
        }

        private string OutcomeLabel(string outcome)
        {
            string key = "outcome." + (outcome ?? "");
            string mapped = messages != null ? JsonUtil.GetString(messages, key, "") : "";
            if (!string.IsNullOrEmpty(mapped) && mapped != key) return mapped;
            switch ((outcome ?? "").Trim().ToLowerInvariant())
            {
                case "completed": return "全部成功";
                case "partial_success": return "部分成功，失败项目已保存待重试";
                case "interrupted": return "已中断，剩余项目已保存";
                case "blocked": return "安全检查未通过";
                case "busy": return "已有维护任务正在运行";
                case "paused": return "维护已暂停";
                case "no_work": return "当前无需维护";
                case "no_updates": return "没有可自动更新的软件";
                case "discovery_failed": return "检查可更新软件失败";
                case "failed": return "维护失败";
                default: return "维护已结束";
            }
        }

        private static bool IsAsciiCode(string text)
        {
            if (string.IsNullOrWhiteSpace(text)) return false;
            foreach (char c in text)
            {
                if (c > 127) return false;
                if (!(char.IsLetterOrDigit(c) || c == '_' || c == '-' || c == '.' || c == ' ')) return false;
            }
            return true;
        }

        private string ReasonLabel(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return "";
            string text = raw.Trim();
            if (text.StartsWith("reason.", StringComparison.OrdinalIgnoreCase)) text = text.Substring(7);
            string key = "reason." + text;
            string mapped = messages != null ? JsonUtil.GetString(messages, key, "") : "";
            if (!string.IsNullOrEmpty(mapped) && mapped != key) return mapped;
            if (!IsAsciiCode(text)) return text; // already a human readable message (for example Chinese)
            switch (text.ToLowerInvariant())
            {
                case "cpu_high": return "CPU 持续高负载";
                case "disk_high": return "磁盘持续高负载";
                case "low_memory": return "可用内存不足";
                case "installer_conflict": return "检测到 Windows 更新、安装程序或 WinGet 冲突";
                case "compute_process": return "检测到大型计算进程";
                case "file_transfer": return "检测到文件传输或大文件操作进程";
                case "network_unavailable": return "无法访问更新源";
                case "on_battery": return "当前使用电池供电";
                case "power_probe_failed": return "无法确认电源状态";
                case "cpu_probe_failed": return "无法采样 CPU 负载";
                case "memory_probe_failed": return "无法读取可用内存";
                case "disk_probe_failed": return "无法采样磁盘负载";
                case "safety_probe_failed": return "安全检查执行失败";
                case "scope_machine": return "机器级安装需要管理员权限";
                case "scope_unknown": return "无法确认安装范围，已按安全策略跳过";
                case "elevation_required": return "管理员模式已启用，但当前进程未提权";
                case "excluded_id": return "软件 ID 在排除列表中";
                case "excluded_source": return "软件来源不在允许范围内";
                case "unsafe_interactive_installer": return "安装器无法确认可静默运行";
                case "package_timeout": return "安装程序超时";
                case "winget_failed": return "WinGet 更新失败";
                case "internal_exception": return "维护任务内部异常";
                case "manual_paused": return "已由用户手动暂停";
                case "stop_requested": return "收到停止请求";
                case "pause_requested": return "收到暂停请求";
                case "maintenance_busy": return "另一个维护任务正在运行";
                case "config_invalid": return "配置文件无效";
                case "winget_discovery_timeout": return "WinGet 检查超时";
                case "winget_discovery_failed": return "WinGet 检查失败";
                case "no_enabled_sources": return "没有启用的 WinGet 来源";
                case "version_mismatch": return "安装后版本低于目标版本";
                case "version_unverified": return "无法确认安装后版本，未判定更新成功";
                case "version_not_changed": return "WinGet 报告成功，但安装后版本没有变化；安装程序可能需要手动完成或重启电脑";
                case "version_unverified_stale_arp": return "WinGet 报告成功但 ARP 版本未变化；疑似 ARP 记录陈旧，需人工确认";
                case "needs_manual_review": return "连续多次更新后版本仍未变化，已暂停自动重试，请人工确认软件状态";
                case "unknown_id": return "未找到该软件 ID 对应的可更新候选";
                case "source_mismatch": return "队列中的软件来源与本次检查结果不一致";
                case "source_unverified": return "软件来源未通过验证或发现不完整，已跳过";
                case "ambiguous_source": return "多个来源存在同名软件，无法确定唯一来源";
                case "ambiguous_candidate": return "存在多个匹配的候选项，无法确定唯一目标";
                case "downgrade_blocked": return "目标版本低于已安装版本，已拒绝降级";
                case "version_downgrade": return "更新后版本低于更新前版本，疑似发生了降级";
                case "version_unparseable": return "无法可靠解析版本号，未判定更新成功";
                case "user_active": return "检测到用户键鼠活动";
                case "idle_probe_failed": return "无法读取空闲时间";
                case "retry_cooldown": return "失败项目处于重试冷却期";
                case "daily_limit": return "今日完整更新已完成";
                case "discovery_cooldown": return "更新源检查处于失败冷却期";
                case "queue_due": return "存在到期的待处理项目";
                case "discovery_partial_failure": return "部分软件源检查失败，结果可能不完整";
                case "no_applicable_update": return "没有适用于此电脑的更新";
                case "no_applicable_installer": return "清单中没有适用于此电脑的安装程序";
                case "inspection_failed": return "无法读取安装包静默安装能力";
                case "outside_window": return "当前时间不在允许的自动更新时段内";
                case "batch_limit": return "已达到本轮批量更新数量上限";
                case "not_included": return "该软件未包含在本次自动更新范围内";
                case "not_eligible": return "该候选当前不满足更新条件";
                case "invalid_candidate": return "候选信息无效，已跳过";
                case "architecture_mismatch": return "安装包架构与当前电脑不匹配";
                case "id_mismatch": return "安装包清单返回的 ID 与目标不一致";
                case "publisher_mismatch": return "已安装软件的发布者与清单不一致";
                case "publisher_missing": return "清单缺少发布者信息，无法确认软件身份";
                case "signature_unverified": return "无法验证安装包签名，已跳过";
                case "source_not_allowed": return "软件来源未被允许";
                case "store_product_id_mismatch": return "Microsoft Store 产品 ID 与目标不一致";
                case "store_signature_unverified": return "无法验证 Microsoft Store 应用身份";
                default: return "其他安全或维护条件";
            }
        }

        private static string DisplayName(Data item, string fallback)
        {
            if (item == null) return fallback ?? "";
            string name = JsonUtil.GetString(item, "Name", "").Trim();
            if (name.Length > 0) return name;
            string id = JsonUtil.GetString(item, "PackageId", "").Trim();
            if (id.Length == 0) id = JsonUtil.GetString(item, "Id", "").Trim();
            return id.Length > 0 ? id : (fallback ?? "");
        }

        private static List<string> ListLineNames(IEnumerable<Data> items, int limit, out int total)
        {
            var names = new List<string>();
            total = 0;
            if (items == null) return names;
            foreach (Data item in items)
            {
                if (item == null) continue;
                total++;
                if (names.Count < limit) names.Add(DisplayName(item, ""));
            }
            return names;
        }

        private string TranslateDiscoveryText(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return "";
            var parts = new List<string>();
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
                string lower = code.ToLowerInvariant();
                string label = source.Length > 0 ? source : "部分来源";
                if (lower == "agreement_required" || lower == "source_agreement_required")
                    parts.Add(label + " 需先在 WinGet 中交互接受来源协议");
                else if (lower == "timeout" || lower == "winget_discovery_timeout")
                    parts.Add(label + " 检查超时");
                else if (lower == "unrecognized_output" || lower == "unrecognized")
                    parts.Add(label + " 返回无法识别的结果");
                else if (source.Length > 0)
                    parts.Add(source + " 检查失败");
                else if (!IsAsciiCode(token))
                    parts.Add(token);
                else
                    parts.Add("部分来源检查失败");
            }
            return string.Join("；", parts.Distinct());
        }

        private UpdateFeedback BuildUpdateFeedback(Data data, bool selectedUpdate, CliResult result)
        {
            UpdateFeedback feedback = new UpdateFeedback();
            var lines = new List<string>();
            string outcome = JsonUtil.GetString(data, "Outcome", "");
            string lowerOutcome = outcome.Trim().ToLowerInvariant();
            bool allSkipped = JsonUtil.GetBool(data, "AllSkipped", false);
            bool partialDiscovery = JsonUtil.GetBool(data, "PartialDiscovery", false);
            int skippedCountField = JsonUtil.GetInt(data, "SkippedCount", -1);
            string outcomeText = OutcomeLabel(outcome);
            if (allSkipped && (lowerOutcome == "no_updates" || lowerOutcome == "no_work" || lowerOutcome.Length == 0))
                outcomeText = "未执行更新：候选软件全部被跳过，请检查下方原因";
            lines.Add((selectedUpdate ? "升级结果：" : "维护结果：") + outcomeText);

            int processed = JsonUtil.GetInt(data, "Processed", 0);
            int succeeded = JsonUtil.GetInt(data, "Succeeded", 0);
            int failed = JsonUtil.GetInt(data, "Failed", 0);
            int pending = JsonUtil.GetInt(data, "Pending", 0);
            string countsLine = "已处理 " + processed + " 项：成功 " + succeeded + "，失败 " + failed + "，待处理 " + pending + "。";
            if (skippedCountField > 0) countsLine += "跳过 " + skippedCountField + " 项。";
            lines.Add(countsLine);

            var reasons = new List<string>();
            var reasonCodes = JsonUtil.GetStringList(data, "Reasons");
            foreach (string code in reasonCodes)
            {
                string label = ReasonLabel(code);
                if (label.Length > 0 && !reasons.Contains(label)) reasons.Add(label);
            }
            string singleReason = ReasonLabel(JsonUtil.GetString(data, "Reason", ""));
            if (singleReason.Length > 0 && !reasons.Contains(singleReason)) reasons.Add(singleReason);
            if (reasons.Count > 0) lines.Add("原因：" + string.Join("；", reasons.Take(4)) + (reasons.Count > 4 ? " 等" : ""));
            if (lowerOutcome == "blocked" && processed == 0)
            {
                lines[0] = (selectedUpdate ? "升级未开始：" : "维护未开始：") + (reasons.Count > 0 ? reasons[0] : outcomeText);
                if (reasonCodes.Contains("cpu_high") || reasonCodes.Contains("disk_high"))
                    lines.Add("等电脑负载下降后重试，可在“安全条件”页查看阈值。");
                else if (reasonCodes.Contains("installer_conflict"))
                    lines.Add("等 Windows 更新或其他安装程序结束后重试。");
            }
            else if (lowerOutcome == "blocked" && failed > 0)
            {
                lines[0] = (selectedUpdate ? "升级结果：" : "维护结果：") + "部分项目失败，后续操作被安全检查拦截。";
            }

            var skipped = new List<string>();
            int skippedTotal = 0;
            foreach (Data item in Items(data, "Skipped"))
            {
                if (item == null) continue;
                skippedTotal++;
                if (skipped.Count >= 4) continue;
                string name = DisplayName(item, "未命名软件");
                string reasonRaw = JsonUtil.GetString(item, "Reason", "");
                if (string.IsNullOrWhiteSpace(reasonRaw) || IsAsciiCode(reasonRaw))
                    reasonRaw = JsonUtil.GetString(item, "ReasonCode", reasonRaw);
                string reason = ReasonLabel(reasonRaw);
                skipped.Add(name + (reason.Length > 0 ? "（" + reason + "）" : ""));
            }
            if (skipped.Count > 0)
                lines.Add("跳过：" + string.Join("；", skipped) + (skippedTotal > skipped.Count ? " 等 " + skippedTotal + " 项" : ""));
            else if (allSkipped && skippedCountField > 0)
                lines.Add("跳过：共 " + skippedCountField + " 项，请检查原因或调整更新策略。");

            List<Data> results = Items(data, "Items").ToList();
            if (results.Count == 0) results = Items(data, "Results").ToList();
            if (results.Count > 0)
            {
                var itemParts = new List<string>();
                int shown = 0;
                foreach (Data item in results)
                {
                    if (item == null) continue;
                    if (shown >= 4) break;
                    string statusRaw = JsonUtil.GetString(item, "Status", "");
                    string statusLabel;
                    switch (statusRaw.Trim().ToLowerInvariant())
                    {
                        case "success": statusLabel = "成功"; break;
                        case "failed": statusLabel = "失败"; break;
                        case "skipped": statusLabel = "跳过"; break;
                        case "pending": statusLabel = "待处理"; break;
                        case "interrupted": statusLabel = "已中断"; break;
                        default: statusLabel = "已处理"; break;
                    }
                    string entry = DisplayName(item, "软件") + " " + statusLabel;
                    string errorText = JsonUtil.GetString(item, "ErrorText", "").Trim();
                    if (errorText.Length == 0) errorText = JsonUtil.GetString(item, "ReasonText", "").Trim();
                    if (errorText.Length == 0)
                    {
                        string code = JsonUtil.GetString(item, "ReasonCode", "").Trim();
                        if (code.Length == 0) code = JsonUtil.GetString(item, "ErrorCode", "").Trim();
                        if (code.Length == 0) code = JsonUtil.GetString(item, "Reason", "").Trim();
                        errorText = ReasonLabel(code);
                    }
                    if (errorText.Length == 0 && statusRaw.Trim().ToLowerInvariant() == "failed")
                        errorText = "未返回明确原因";
                    if (errorText.Length > 0) entry += "：" + errorText;
                    itemParts.Add(entry);
                    shown++;
                }
                if (itemParts.Count > 0)
                    lines.Add("项目：" + string.Join("；", itemParts) + (results.Count > itemParts.Count ? " 等 " + results.Count + " 项" : ""));
            }

            string discovery = JsonUtil.GetString(data, "DiscoveryErrorText", "").Trim();
            var sourceParts = new List<string>();
            if (discovery.Length > 0) sourceParts.Add(TranslateDiscoveryText(discovery));
            var failedSources = new List<string>();
            object[] rawFailedSources = JsonUtil.GetAny(data, "FailedSources", null) as object[];
            if (rawFailedSources != null)
            {
                foreach (object rawSource in rawFailedSources)
                {
                    if (rawSource == null) continue;
                    Data sourceData = rawSource as Data;
                    if (sourceData != null)
                    {
                        string sourceName = JsonUtil.GetString(sourceData, "Source", "");
                        if (sourceName.Length == 0) sourceName = JsonUtil.GetString(sourceData, "Name", "");
                        if (sourceName.Length == 0) sourceName = "部分来源";
                        string code = JsonUtil.GetString(sourceData, "ReasonCode", "");
                        if (code.Length == 0) code = JsonUtil.GetString(sourceData, "ErrorCode", "");
                        if (code.Length == 0) code = JsonUtil.GetString(sourceData, "Reason", "");
                        string reason = code.Length > 0 ? ReasonLabel(code) : "检查失败";
                        failedSources.Add(sourceName + "（" + reason + "）");
                    }
                    else
                    {
                        string sourceName = Convert.ToString(rawSource, CultureInfo.InvariantCulture);
                        if (!string.IsNullOrWhiteSpace(sourceName))
                        {
                            if (IsAsciiCode(sourceName)) failedSources.Add(sourceName.Trim() + " 检查失败");
                            else failedSources.Add(sourceName.Trim());
                        }
                    }
                }
            }
            if (failedSources.Count > 0) sourceParts.Add("失败来源：" + string.Join("、", failedSources.Distinct()));
            if (partialDiscovery && sourceParts.Count == 0) sourceParts.Add("部分来源未完成，结果可能不完整");
            if (sourceParts.Count > 0) lines.Add("来源检查：" + string.Join("；", sourceParts));
            string topError = JsonUtil.GetString(data, "ErrorText", "").Trim();
            if (topError.Length == 0) topError = JsonUtil.GetString(data, "ReasonText", "").Trim();
            if (topError.Length > 0) lines.Add("错误：" + topError);

            feedback.Text = string.Join("\r\n", lines);
            bool hasFailures = failed > 0;
            if ((lowerOutcome == "completed" || lowerOutcome == "no_updates" || lowerOutcome == "no_work") &&
                !allSkipped && !hasFailures && (result == null || result.Success))
                feedback.Color = Theme.Green;
            else if (lowerOutcome == "partial_success" || lowerOutcome == "failed" ||
                lowerOutcome == "discovery_failed" || hasFailures)
                feedback.Color = Theme.Red;
            else
                feedback.Color = Theme.Amber;
            return feedback;
        }

        private void Warn(string text)
        {
            bool visibleOwner = false;
            try
            {
                if (!IsDisposed && (!Visible || WindowState == FormWindowState.Minimized))
                {
                    if (trayContext != null) trayContext.ShowSettings();
                    if (!IsDisposed && !Visible) Show();
                    if (!IsDisposed && WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
                    if (!IsDisposed) Activate();
                }
                visibleOwner = !IsDisposed && Visible && WindowState != FormWindowState.Minimized;
            }
            catch { visibleOwner = false; }
            if (visibleOwner) MessageBox.Show(this, text, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            else MessageBox.Show(text, "SilentUpdate", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
        public int AutomationPageCount { get { return pages.Count; } }
        public string AutomationOverviewPathText { get { return backend.Runtime.RootPath; } }
        public void ShowPageForAutomation(int index) { SelectPage(index); Application.DoEvents(); }
        public void ReloadForAutomation() { OnBootstrapCompleted(true, ""); Application.DoEvents(); }
        internal string AutomationScopeNoticeText { get { return scopeNotice == null || !scopeNoticeShown ? "" : scopeNotice.Text; } }
        internal bool AutomationHasScopeSettingsEntry { get { return scopeNotice != null && fields.ContainsKey("elevation.enabled") && fields.ContainsKey("winget.onlyUserScope"); } }
        internal bool AutomationRepairVisible { get { return repairButtonShown; } }
        internal bool AutomationRepairEnabled { get { return repairButton != null && repairButtonShown && repairButton.Enabled; } }
        internal string AutomationCommandNoticeText { get { return HasActiveCommandNotice() ? commandNoticeText : ""; } }
    }
}
