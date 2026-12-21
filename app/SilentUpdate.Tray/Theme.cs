using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.CompilerServices;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    internal static class Theme
    {
        // DESIGN.md palette. Light values are unchanged; dark values stay in the same navy family.
        public static Color Ink;
        public static Color Muted;
        public static Color Rail;
        public static Color Line;
        public static Color Blue;
        public static Color Selected;
        public static Color Green;
        public static Color Red;
        public static Color Amber;

        // Extra roles used by the forms, native controls and the title bar.
        public static Color Background;
        public static Color Surface;
        public static Color Input;
        public static Color InputAlt;
        public static Color Hover;
        public static Color Border;
        public static Color OnAccent;
        public static Color Primary;
        public static Color PrimaryHover;
        public static Color Disabled;

        private static Color titleBarColor;
        private static Color titleBarTextColor;
        private static Color titleBarBorderColor;

        private static float scale = 1f;
        private static float baseDpiScale = 1f;
        private static float zoom = 1f;
        private static bool isDark;
        private static bool isHighContrast;
        private static bool nativeUpdates = true;

        public static float Scale
        {
            get { return scale; }
            set { SetScaleInternal(value); }
        }

        // DPI scale captured from the original system DPI, and the multiplier passed to SetWindowScale.
        public static float BaseDpiScale { get { return baseDpiScale; } }
        public static float Zoom { get { return zoom; } }

        // Fonts live for the process lifetime and are keyed by actual integer pixel size,
        // family and weight. Equal sizes therefore reuse the same instance (WinForms ignores
        // assigning an equal-value Font while still holding the old instance), old fonts are
        // never disposed while controls may still reference them, and the cache is bounded to
        // MaxFontPixelSize * 2 families * 2 weights entries.
        private const int MaxFontPixelSize = 512;
        private static readonly Dictionary<int, Font> fontCache = new Dictionary<int, Font>();
        private static readonly object fontLock = new object();
        private static readonly ConditionalWeakTable<Control, ControlMeta> metas = new ConditionalWeakTable<Control, ControlMeta>();
        private static readonly List<WeakReference> tracked = new List<WeakReference>();

        private sealed class ControlMeta
        {
            public ThemeRole ForeRole;
            public ThemeRole BackRole;
            public Color CustomFore = Color.Empty;
            public Color CustomBack = Color.Empty;
            public int FontPx;
            public bool FontBold;
            public bool FontMono;
            public bool FontFixed;
            public bool RepaintOnly;
            public bool ComboPrepared;
            public bool GridCheckBoxMousePrepared;
        }

        private sealed class RoleSnapshot
        {
            public readonly Dictionary<int, ThemeRole> Foreground = new Dictionary<int, ThemeRole>();
            public readonly Dictionary<int, ThemeRole> Background = new Dictionary<int, ThemeRole>();
        }

        private enum ThemeRole
        {
            None = 0, Ink, Muted, Rail, Line, Blue, Selected, Green, Red, Amber,
            Background, Surface, Input, InputAlt, Hover, Border, OnAccent,
            Primary, Disabled, Custom
        }

        static Theme()
        {
            baseDpiScale = DetectDpiScale();
            try { isDark = NativeMethods.IsSystemDarkTheme(); } catch { isDark = false; }
            try { isHighContrast = SystemInformation.HighContrast; } catch { isHighContrast = false; }
            ApplyPalette();
        }

        private static float DetectDpiScale()
        {
            try
            {
                using (Graphics graphics = Graphics.FromHwnd(IntPtr.Zero))
                {
                    float value = graphics.DpiX / 96f;
                    if (!float.IsNaN(value) && !float.IsInfinity(value) && value >= 0.5f && value <= 4f) return value;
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

        // factor multiplies the original DPI scale captured at startup. Pass 1 for the original DPI,
        // or the window zoom/fit multiplier; use SetDpiScale first when the monitor DPI changes.
        public static void SetWindowScale(float factor)
        {
            if (float.IsNaN(factor) || float.IsInfinity(factor) || factor <= 0f) factor = 1f;
            zoom = factor;
            SetScaleInternal(baseDpiScale * zoom);
        }

        // Updates the original DPI base after a monitor DPI change and keeps the current zoom multiplier.
        public static void SetDpiScale(float dpiScale)
        {
            baseDpiScale = ClampScale(dpiScale);
            SetScaleInternal(baseDpiScale * zoom);
        }

        private static void SetScaleInternal(float value)
        {
            value = ClampScale(value);
            if (Math.Abs(value - scale) < 0.0005f) return;
            scale = value;
            nativeUpdates = false;
            try { RefreshTracked(null); }
            finally { nativeUpdates = true; }
        }

        public static int P(double n) { return (int)Math.Round(n * scale); }

        public static Font Face(int px, bool bold = false)
        {
            return CachedFont(P(px), bold, false);
        }

        private static Font Mono(int px, bool bold = false)
        {
            return CachedFont(P(px), bold, true);
        }

        private static Font CachedFont(int pixelSize, bool bold, bool mono)
        {
            int size = Math.Max(1, Math.Min(MaxFontPixelSize, pixelSize));
            int key = (size << 2) | (bold ? 1 : 0) | (mono ? 2 : 0);
            lock (fontLock)
            {
                Font font;
                if (!fontCache.TryGetValue(key, out font))
                {
                    font = new Font(mono ? "Consolas" : "Microsoft YaHei UI", size,
                        bold ? FontStyle.Bold : FontStyle.Regular, GraphicsUnit.Pixel);
                    fontCache.Add(key, font);
                }
                return font;
            }
        }

        // Re-reads Windows app theme (and high contrast). Safe to call on every WM_SETTINGCHANGE.
        // Returns true when the appearance changed. Tracked controls are refreshed automatically.
        public static bool RefreshSystemTheme()
        {
            bool dark = isDark;
            bool contrast = isHighContrast;
            try { dark = NativeMethods.IsSystemDarkTheme(); } catch { }
            try { contrast = SystemInformation.HighContrast; } catch { }
            // Nothing changed: do not touch controls or native handles.
            if (dark == isDark && contrast == isHighContrast) return false;
            RoleSnapshot oldRoles = SnapshotRoles();
            isDark = dark;
            isHighContrast = contrast;
            ApplyPalette();
            RefreshTracked(oldRoles);
            return true;
        }

        private static void ApplyPalette()
        {
            if (isHighContrast)
            {
                Color window = SystemColors.Window;
                Color text = SystemColors.WindowText;
                Background = window;
                Surface = window;
                Rail = SystemColors.Control;
                Line = SystemColors.ControlDark;
                Border = SystemColors.ControlDark;
                Ink = text;
                Muted = SystemColors.GrayText;
                Blue = SystemColors.Highlight;
                Primary = SystemColors.Highlight;
                PrimaryHover = SystemColors.Highlight;
                OnAccent = SystemColors.HighlightText;
                Selected = SystemColors.Highlight;
                Green = text;
                Red = text;
                Amber = text;
                Input = window;
                InputAlt = window;
                Hover = SystemColors.Control;
                Disabled = SystemColors.GrayText;
                titleBarColor = SystemColors.ActiveCaption;
                titleBarTextColor = SystemColors.ActiveCaptionText;
                titleBarBorderColor = SystemColors.ControlDark;
                return;
            }
            if (isDark)
            {
                Background = Color.FromArgb(11, 17, 30);
                Surface = Color.FromArgb(18, 27, 46);
                Rail = Color.FromArgb(15, 23, 40);
                Line = Color.FromArgb(36, 50, 76);
                Border = Color.FromArgb(52, 68, 98);
                Ink = Color.FromArgb(230, 236, 247);
                Muted = Color.FromArgb(152, 166, 192);
                Blue = Color.FromArgb(110, 155, 255);
                Primary = Color.FromArgb(47, 86, 214);
                PrimaryHover = Color.FromArgb(64, 104, 235);
                Selected = Color.FromArgb(29, 50, 92);
                Green = Color.FromArgb(65, 196, 156);
                Red = Color.FromArgb(255, 112, 124);
                Amber = Color.FromArgb(232, 170, 86);
                Input = Color.FromArgb(13, 21, 36);
                InputAlt = Color.FromArgb(15, 23, 40);
                Hover = Color.FromArgb(25, 37, 62);
                OnAccent = Color.White;
                Disabled = Color.FromArgb(108, 122, 148);
                titleBarColor = Color.FromArgb(11, 17, 30);
                titleBarTextColor = Ink;
                titleBarBorderColor = Line;
                return;
            }
            Ink = Color.FromArgb(24, 36, 61);
            Muted = Color.FromArgb(85, 103, 130);
            Rail = Color.FromArgb(244, 247, 252);
            Line = Color.FromArgb(225, 231, 241);
            Blue = Color.FromArgb(37, 83, 212);
            Selected = Color.FromArgb(225, 234, 255);
            Green = Color.FromArgb(7, 125, 96);
            Red = Color.FromArgb(182, 53, 62);
            Amber = Color.FromArgb(158, 91, 12);
            Background = Color.White;
            Surface = Color.White;
            Input = Color.White;
            InputAlt = Rail;
            Hover = Rail;
            Border = Color.FromArgb(207, 216, 230);
            OnAccent = Color.White;
            Primary = Blue;
            PrimaryHover = Color.FromArgb(25, 62, 173);
            Disabled = Color.FromArgb(148, 163, 184);
            titleBarColor = Rail;
            titleBarTextColor = Ink;
            titleBarBorderColor = Line;
        }

        private static bool Same(Color a, Color b) { return a.ToArgb() == b.ToArgb(); }

        private static Color RoleColor(ThemeRole role)
        {
            switch (role)
            {
                case ThemeRole.Ink: return Ink;
                case ThemeRole.Muted: return Muted;
                case ThemeRole.Rail: return Rail;
                case ThemeRole.Line: return Line;
                case ThemeRole.Blue: return Blue;
                case ThemeRole.Selected: return Selected;
                case ThemeRole.Green: return Green;
                case ThemeRole.Red: return Red;
                case ThemeRole.Amber: return Amber;
                case ThemeRole.Background: return Background;
                case ThemeRole.Surface: return Surface;
                case ThemeRole.Input: return Input;
                case ThemeRole.InputAlt: return InputAlt;
                case ThemeRole.Hover: return Hover;
                case ThemeRole.Border: return Border;
                case ThemeRole.OnAccent: return OnAccent;
                case ThemeRole.Primary: return Primary;
                case ThemeRole.Disabled: return Disabled;
                default: return Color.Empty;
            }
        }

        private static ThemeRole ForeRoleFor(Color color)
        {
            if (color.IsEmpty || color.A == 0) return ThemeRole.None;
            if (Same(color, Ink) || Same(color, SystemColors.ControlText) || Same(color, SystemColors.WindowText) || Same(color, Color.Black)) return ThemeRole.Ink;
            if (Same(color, Muted)) return ThemeRole.Muted;
            if (Same(color, Blue)) return ThemeRole.Blue;
            if (Same(color, Green)) return ThemeRole.Green;
            if (Same(color, Red)) return ThemeRole.Red;
            if (Same(color, Amber)) return ThemeRole.Amber;
            if (Same(color, Primary)) return ThemeRole.Primary;
            if (Same(color, Disabled)) return ThemeRole.Disabled;
            if (Same(color, Color.White)) return ThemeRole.OnAccent;
            return ThemeRole.Custom;
        }

        private static ThemeRole BackRoleFor(Color color)
        {
            if (color.IsEmpty || color.A == 0 || Same(color, Color.Transparent)) return ThemeRole.None;
            if (Same(color, Rail)) return ThemeRole.Rail;
            if (Same(color, Line)) return ThemeRole.Line;
            if (Same(color, Selected)) return ThemeRole.Selected;
            if (Same(color, Background)) return ThemeRole.Background;
            if (Same(color, Surface)) return ThemeRole.Surface;
            if (Same(color, Input)) return ThemeRole.Input;
            if (Same(color, Hover)) return ThemeRole.Hover;
            if (Same(color, SystemColors.Control) || Same(color, SystemColors.Window)) return ThemeRole.Background;
            if (Same(color, Color.White)) return ThemeRole.Surface;
            return ThemeRole.Custom;
        }

        private static RoleSnapshot SnapshotRoles()
        {
            RoleSnapshot snapshot = new RoleSnapshot();
            AddRole(snapshot.Foreground, Ink, ThemeRole.Ink);
            AddRole(snapshot.Foreground, Muted, ThemeRole.Muted);
            AddRole(snapshot.Foreground, Blue, ThemeRole.Blue);
            AddRole(snapshot.Foreground, Green, ThemeRole.Green);
            AddRole(snapshot.Foreground, Red, ThemeRole.Red);
            AddRole(snapshot.Foreground, Amber, ThemeRole.Amber);
            AddRole(snapshot.Foreground, Primary, ThemeRole.Primary);
            AddRole(snapshot.Foreground, Disabled, ThemeRole.Disabled);
            AddRole(snapshot.Foreground, Color.White, ThemeRole.OnAccent);
            AddRole(snapshot.Background, Rail, ThemeRole.Rail);
            AddRole(snapshot.Background, Line, ThemeRole.Line);
            AddRole(snapshot.Background, Selected, ThemeRole.Selected);
            AddRole(snapshot.Background, Surface, ThemeRole.Surface);
            AddRole(snapshot.Background, Background, ThemeRole.Background);
            AddRole(snapshot.Background, Input, ThemeRole.Input);
            AddRole(snapshot.Background, InputAlt, ThemeRole.InputAlt);
            AddRole(snapshot.Background, Hover, ThemeRole.Hover);
            AddRole(snapshot.Background, Border, ThemeRole.Border);
            AddRole(snapshot.Background, Color.White, ThemeRole.Surface);
            return snapshot;
        }

        private static void AddRole(Dictionary<int, ThemeRole> map, Color color, ThemeRole role)
        {
            int key = color.ToArgb();
            if (!map.ContainsKey(key)) map.Add(key, role);
        }

        private static ControlMeta Attach(Control control)
        {
            ControlMeta meta;
            if (metas.TryGetValue(control, out meta)) return meta;
            meta = new ControlMeta();
            metas.Add(control, meta);
            tracked.Add(new WeakReference(control));
            control.HandleCreated += HandleCreatedHook;
            return meta;
        }

        private static void HandleCreatedHook(object sender, EventArgs e)
        {
            Control control = sender as Control;
            if (control == null || control.IsDisposed) return;
            ApplyNative(control);
            control.Invalidate();
        }

        // Custom painted controls created by Theme can call this to be invalidated on theme/scale changes.
        internal static void RegisterCustomPaint(Control control)
        {
            if (control == null) return;
            ControlMeta meta = Attach(control);
            meta.RepaintOnly = true;
        }

        // Re-applies palette, fonts and native theme (title bar, scrollbars, controls) to a control tree.
        // Call once after building the form and again after creating dialogs or menus.
        public static void ApplyTheme(Control root)
        {
            if (root == null || root.IsDisposed) return;
            ApplyTree(root);
        }

        private static void ApplyTree(Control control)
        {
            if (control == null || control.IsDisposed) return;
            ApplySingle(control, null);
            foreach (Control child in control.Controls) ApplyTree(child);
        }

        private static void RefreshTracked(RoleSnapshot oldRoles)
        {
            if (tracked.Count == 0) return;
            WeakReference[] snapshot = tracked.ToArray();
            tracked.Clear();
            foreach (WeakReference reference in snapshot)
            {
                Control control = reference.Target as Control;
                if (control == null || control.IsDisposed) continue;
                tracked.Add(reference);
                ControlMeta meta;
                if (!metas.TryGetValue(control, out meta)) continue;
                if (meta.RepaintOnly)
                {
                    CommandButton button = control as CommandButton;
                    if (button != null)
                    {
                        Font target = Face(14);
                        if (!ReferenceEquals(button.Font, target)) button.Font = target;
                    }
                    ApplyNative(control);
                    control.Invalidate();
                    continue;
                }
                ApplySingle(control, oldRoles);
            }
        }

        private static void ApplyNative(Control control)
        {
            if (!nativeUpdates || control == null || control.IsDisposed || !control.IsHandleCreated) return;
            try
            {
                if (control is Form)
                {
                    Form form = (Form)control;
                    NativeMethods.ApplyTitleBar(form.Handle, isDark && !isHighContrast,
                        ToColorRef(titleBarColor), ToColorRef(titleBarTextColor), ToColorRef(titleBarBorderColor), isHighContrast);
                    return;
                }
                if (control is ToolStrip) return;
                NativeMethods.ApplyControlTheme(control.Handle, isDark, isHighContrast);
                DataGridView grid = control as DataGridView;
                if (grid != null)
                {
                    foreach (Control child in grid.Controls)
                    {
                        if (child is ScrollBar && child.IsHandleCreated)
                            NativeMethods.ApplyControlTheme(child.Handle, isDark, isHighContrast);
                    }
                }
            }
            catch { }
        }

        private static int ToColorRef(Color color)
        {
            return color.R | (color.G << 8) | (color.B << 16);
        }

        private static void EnsureFontMeta(Control control, ControlMeta meta)
        {
            if (meta.FontFixed) return;
            Font font = control.Font;
            if (font == null) return;
            string name = font.Name ?? "";
            bool mono = name.IndexOf("Consolas", StringComparison.OrdinalIgnoreCase) >= 0;
            bool yahei = name.IndexOf("Microsoft YaHei", StringComparison.OrdinalIgnoreCase) >= 0;
            if (!mono && !yahei) return;
            float raw = font.Size;
            if (font.Unit == GraphicsUnit.Point) raw = raw * 96f / 72f;
            else if (font.Unit == GraphicsUnit.Inch) raw = raw * 96f;
            float px = raw / (scale > 0f ? scale : 1f);
            meta.FontPx = Math.Max(1, (int)Math.Round(px));
            meta.FontBold = font.Bold;
            meta.FontMono = mono;
            meta.FontFixed = true;
        }

        private static void ApplyFont(Control control, ControlMeta meta)
        {
            if (!meta.FontFixed) return;
            Font target = meta.FontMono ? Mono(meta.FontPx, meta.FontBold) : Face(meta.FontPx, meta.FontBold);
            if (!ReferenceEquals(control.Font, target)) control.Font = target;
        }

        private static void ApplyRoleFore(Control control, ControlMeta meta, Color current)
        {
            if (meta.ForeRole == ThemeRole.None && meta.CustomFore.IsEmpty)
            {
                meta.ForeRole = ForeRoleFor(current);
                if (meta.ForeRole == ThemeRole.Custom) meta.CustomFore = current;
            }
            Color target = meta.ForeRole == ThemeRole.Custom ? meta.CustomFore
                : meta.ForeRole == ThemeRole.None ? Color.Empty : RoleColor(meta.ForeRole);
            if (!target.IsEmpty && !Same(control.ForeColor, target)) control.ForeColor = target;
        }

        private static void ApplyRoleBack(Control control, ControlMeta meta, Color current)
        {
            if (meta.BackRole == ThemeRole.None && meta.CustomBack.IsEmpty && current.A > 0)
            {
                meta.BackRole = BackRoleFor(current);
                if (meta.BackRole == ThemeRole.Custom) meta.CustomBack = current;
            }
            Color target = meta.BackRole == ThemeRole.Custom ? meta.CustomBack
                : meta.BackRole == ThemeRole.None ? Color.Empty : RoleColor(meta.BackRole);
            if (!target.IsEmpty && !Same(control.BackColor, target)) control.BackColor = target;
        }

        private static void ApplySingle(Control control, RoleSnapshot oldRoles)
        {
            if (control == null || control.IsDisposed) return;
            Form form = control as Form;
            if (form != null)
            {
                ControlMeta fm = Attach(form);
                fm.ForeRole = ThemeRole.Ink;
                fm.BackRole = ThemeRole.Background;
                if (!Same(form.BackColor, Background)) form.BackColor = Background;
                if (!Same(form.ForeColor, Ink)) form.ForeColor = Ink;
                EnsureFontMeta(form, fm);
                ApplyFont(form, fm);
                ApplyNative(form);
                form.Invalidate(true);
                return;
            }
            CommandButton button = control as CommandButton;
            if (button != null)
            {
                Attach(button);
                button.Invalidate();
                ApplyNative(button);
                return;
            }
            Label label = control as Label;
            if (label != null) { ApplyLabel(label); return; }
            TextBox textBox = control as TextBox;
            if (textBox != null) { ApplyTextBox(textBox); return; }
            ComboBox combo = control as ComboBox;
            if (combo != null) { ApplyComboBox(combo); return; }
            NumericUpDown numeric = control as NumericUpDown;
            if (numeric != null) { ApplyNumeric(numeric); return; }
            DateTimePicker picker = control as DateTimePicker;
            if (picker != null) { ApplyDate(picker); return; }
            CheckBox check = control as CheckBox;
            if (check != null) { ApplyCheck(check); return; }
            DataGridView grid = control as DataGridView;
            if (grid != null) { ApplyGrid(grid, oldRoles); return; }
            ToolStrip strip = control as ToolStrip;
            if (strip != null) { StyleToolStrip(strip); return; }
            if (control is ProgressBar) { ApplyNative(control); control.Invalidate(); return; }
            ApplyGeneric(control);
        }

        private static void ApplyLabel(Label label)
        {
            ControlMeta meta = Attach(label);
            ApplyRoleFore(label, meta, label.ForeColor);
            ApplyRoleBack(label, meta, label.BackColor);
            EnsureFontMeta(label, meta);
            ApplyFont(label, meta);
            label.Invalidate();
        }

        private static void ApplyTextBox(TextBox box)
        {
            ControlMeta meta = Attach(box);
            if (meta.ForeRole == ThemeRole.None) meta.ForeRole = ThemeRole.Ink;
            if (meta.BackRole == ThemeRole.None)
            {
                Color old = box.BackColor;
                if (Same(old, Rail) || Same(old, InputAlt)) meta.BackRole = ThemeRole.InputAlt;
                else if (Same(old, Surface) && (box.Multiline || box.ReadOnly)) meta.BackRole = ThemeRole.Surface;
                else if (Same(old, Input)) meta.BackRole = ThemeRole.Input;
                else if (box.Multiline || box.ReadOnly) meta.BackRole = ThemeRole.InputAlt;
                else meta.BackRole = ThemeRole.Input;
            }
            Color back = RoleColor(meta.BackRole);
            if (!Same(box.BackColor, back)) box.BackColor = back;
            if (!Same(box.ForeColor, Ink)) box.ForeColor = Ink;
            if (box.BorderStyle == BorderStyle.Fixed3D) box.BorderStyle = BorderStyle.FixedSingle;
            EnsureFontMeta(box, meta);
            ApplyFont(box, meta);
            ApplyNative(box);
            box.Invalidate();
        }

        private static void ApplyComboBox(ComboBox combo)
        {
            ControlMeta meta = Attach(combo);
            meta.ForeRole = ThemeRole.Ink;
            meta.BackRole = ThemeRole.Input;
            if (!Same(combo.BackColor, Input)) combo.BackColor = Input;
            if (!Same(combo.ForeColor, Ink)) combo.ForeColor = Ink;
            combo.FlatStyle = FlatStyle.Flat;
            int itemHeight = Math.Max(P(16), P(24));
            if (!meta.ComboPrepared && combo.DropDownStyle == ComboBoxStyle.DropDownList && combo.DrawMode == DrawMode.Normal)
            {
                combo.DrawMode = DrawMode.OwnerDrawFixed;
                combo.DrawItem += ComboDrawItem;
                meta.ComboPrepared = true;
            }
            if (meta.ComboPrepared)
            {
                if (combo.DrawMode != DrawMode.OwnerDrawFixed) combo.DrawMode = DrawMode.OwnerDrawFixed;
                if (combo.ItemHeight != itemHeight) combo.ItemHeight = itemHeight;
            }
            EnsureFontMeta(combo, meta);
            ApplyFont(combo, meta);
            ApplyNative(combo);
            combo.Invalidate();
        }

        private static void ComboDrawItem(object sender, DrawItemEventArgs e)
        {
            ComboBox combo = sender as ComboBox;
            if (combo == null) return;
            bool editing = (e.State & DrawItemState.ComboBoxEdit) != 0;
            bool selected = !editing && (e.State & DrawItemState.Selected) != 0 && combo.Enabled;
            Color back = selected ? Selected : Surface;
            using (var brush = new SolidBrush(back)) e.Graphics.FillRectangle(brush, e.Bounds);
            if (e.Index >= 0 && e.Index < combo.Items.Count)
            {
                Color ink = combo.Enabled ? Ink : Disabled;
                int pad = P(6);
                Rectangle text = new Rectangle(e.Bounds.X + pad, e.Bounds.Y, Math.Max(0, e.Bounds.Width - pad * 2), e.Bounds.Height);
                TextRenderer.DrawText(e.Graphics, Convert.ToString(combo.Items[e.Index]), combo.Font, text, ink,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine |
                    TextFormatFlags.NoPrefix | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPadding);
            }
        }

        private static void ApplyNumeric(NumericUpDown numeric)
        {
            ControlMeta meta = Attach(numeric);
            meta.ForeRole = ThemeRole.Ink;
            meta.BackRole = ThemeRole.Input;
            if (!Same(numeric.BackColor, Input)) numeric.BackColor = Input;
            if (!Same(numeric.ForeColor, Ink)) numeric.ForeColor = Ink;
            if (numeric.BorderStyle != BorderStyle.FixedSingle) numeric.BorderStyle = BorderStyle.FixedSingle;
            EnsureFontMeta(numeric, meta);
            ApplyFont(numeric, meta);
            ApplyNative(numeric);
            numeric.Invalidate();
        }

        private static void ApplyDate(DateTimePicker picker)
        {
            ControlMeta meta = Attach(picker);
            meta.ForeRole = ThemeRole.Ink;
            meta.BackRole = ThemeRole.Input;
            if (!Same(picker.BackColor, Input)) picker.BackColor = Input;
            if (!Same(picker.ForeColor, Ink)) picker.ForeColor = Ink;
            try
            {
                picker.CalendarForeColor = Ink;
                picker.CalendarTitleBackColor = Rail;
                picker.CalendarTitleForeColor = Ink;
                picker.CalendarTrailingForeColor = Muted;
                picker.CalendarMonthBackground = Surface;
            }
            catch { }
            EnsureFontMeta(picker, meta);
            ApplyFont(picker, meta);
            ApplyNative(picker);
            picker.Invalidate();
        }

        private static void ApplyCheck(CheckBox check)
        {
            ControlMeta meta = Attach(check);
            if (check.Appearance == Appearance.Button)
            {
                meta.BackRole = ThemeRole.Surface;
                meta.ForeRole = ThemeRole.Blue;
                meta.CustomBack = Color.Empty;
                meta.CustomFore = Color.Empty;
                check.FlatStyle = FlatStyle.Flat;
                check.BackColor = Surface;
                check.ForeColor = Blue;
                check.FlatAppearance.BorderColor = Line;
                check.FlatAppearance.CheckedBackColor = Selected;
                check.FlatAppearance.MouseOverBackColor = Hover;
                check.FlatAppearance.MouseDownBackColor = Selected;
            }
            else
            {
                meta.ForeRole = ThemeRole.Ink;
                if (!Same(check.ForeColor, Ink)) check.ForeColor = Ink;
                if (meta.BackRole == ThemeRole.None && meta.CustomBack.IsEmpty &&
                    (Same(check.BackColor, Surface) || Same(check.BackColor, Color.White)))
                    meta.BackRole = ThemeRole.Surface;
                ApplyRoleBack(check, meta, check.BackColor);
            }
            EnsureFontMeta(check, meta);
            ApplyFont(check, meta);
            ApplyNative(check);
            check.Invalidate();
        }

        private static void ApplyGrid(DataGridView grid, RoleSnapshot oldRoles)
        {
            ControlMeta meta = Attach(grid);
            meta.ForeRole = ThemeRole.Ink;
            meta.BackRole = ThemeRole.Surface;
            grid.EnableHeadersVisualStyles = false;
            if (!Same(grid.BackgroundColor, Surface)) grid.BackgroundColor = Surface;
            if (!Same(grid.GridColor, Line)) grid.GridColor = Line;
            if (!Same(grid.ForeColor, Ink)) grid.ForeColor = Ink;

            DataGridViewCellStyle header = grid.ColumnHeadersDefaultCellStyle;
            if (header == null) { header = new DataGridViewCellStyle(); grid.ColumnHeadersDefaultCellStyle = header; }
            header.BackColor = Rail;
            header.ForeColor = Muted;
            header.SelectionBackColor = Rail;
            header.SelectionForeColor = Muted;
            header.Font = Face(13);

            DataGridViewCellStyle cell = grid.DefaultCellStyle;
            if (cell == null) { cell = new DataGridViewCellStyle(); grid.DefaultCellStyle = cell; }
            cell.BackColor = Surface;
            cell.ForeColor = Ink;
            cell.SelectionBackColor = Selected;
            cell.SelectionForeColor = Ink;
            cell.Font = Face(14);
            // DataGridView.DefaultCellStyle returns a copy after it has been explicitly set;
            // assign it back so rows actually inherit the new palette.
            grid.DefaultCellStyle = cell;

            DataGridViewCellStyle rowHeader = grid.RowHeadersDefaultCellStyle;
            if (rowHeader != null)
            {
                rowHeader.BackColor = Rail;
                rowHeader.ForeColor = Muted;
                rowHeader.SelectionBackColor = Selected;
                rowHeader.SelectionForeColor = Ink;
                rowHeader.Font = Face(13);
            }
            DataGridViewCellStyle alternating = grid.AlternatingRowsDefaultCellStyle;
            if (alternating != null)
            {
                alternating.BackColor = Surface;
                alternating.ForeColor = Ink;
                alternating.SelectionBackColor = Selected;
                alternating.SelectionForeColor = Ink;
                alternating.Font = Face(14);
            }
            RemapStyle(grid.RowsDefaultCellStyle, oldRoles);
            if (grid.RowTemplate != null && grid.RowTemplate.HasDefaultCellStyle)
                RemapStyle(grid.RowTemplate.DefaultCellStyle, oldRoles);

            int headerHeight = P(36);
            if (grid.ColumnHeadersHeight != headerHeight) grid.ColumnHeadersHeight = headerHeight;
            int rowHeight = P(46);
            if (grid.RowTemplate.Height != rowHeight) grid.RowTemplate.Height = rowHeight;
            foreach (DataGridViewColumn column in grid.Columns)
            {
                if (column.HasDefaultCellStyle) RemapStyle(column.DefaultCellStyle, oldRoles);
            }
            foreach (DataGridViewRow row in grid.Rows)
            {
                if (row.Height != rowHeight) row.Height = rowHeight;
                if (row.HasDefaultCellStyle) RemapStyle(row.DefaultCellStyle, oldRoles);
                if (oldRoles != null)
                {
                    foreach (DataGridViewCell dataCell in row.Cells)
                        if (dataCell.HasStyle) RemapStyle(dataCell.Style, oldRoles);
                }
            }
            EnsureFontMeta(grid, meta);
            ApplyFont(grid, meta);
            PrepareGridCheckBoxMouse(grid, meta);
            ApplyNative(grid);
            grid.Invalidate();
        }

        private static void PrepareGridCheckBoxMouse(DataGridView grid, ControlMeta meta)
        {
            if (meta.GridCheckBoxMousePrepared) return;
            meta.GridCheckBoxMousePrepared = true;
            DataGridViewCell pressedCell = null;
            object pressedValue = null;
            grid.CellMouseDown += delegate(object sender, DataGridViewCellMouseEventArgs e)
            {
                pressedCell = null;
                pressedValue = null;
                if (e.Button != MouseButtons.Left || e.RowIndex < 0 || e.ColumnIndex < 0) return;
                DataGridViewCell cell = grid.Rows[e.RowIndex].Cells[e.ColumnIndex];
                if (!(cell is DataGridViewCheckBoxCell) || grid.ReadOnly || cell.ReadOnly) return;
                pressedCell = cell;
                pressedValue = cell.Value;
            };
            grid.CellMouseUp += delegate(object sender, DataGridViewCellMouseEventArgs e)
            {
                DataGridViewCell cell = pressedCell;
                object before = pressedValue;
                pressedCell = null;
                pressedValue = null;
                if (cell == null || e.Button != MouseButtons.Left || e.RowIndex < 0 || e.ColumnIndex < 0) return;
                DataGridViewCell released = grid.Rows[e.RowIndex].Cells[e.ColumnIndex];
                if (!ReferenceEquals(released, cell)) return;
                CompleteGridCheckBoxClick(grid, cell, before);
            };
        }

        internal static bool CompleteGridCheckBoxClick(DataGridView grid, DataGridViewCell cell, object beforeValue)
        {
            if (grid == null || grid.IsDisposed || cell == null || cell.DataGridView != grid) return false;
            if (!(cell is DataGridViewCheckBoxCell) || grid.ReadOnly || cell.ReadOnly) return false;
            // The native glyph only receives clicks when the pointer hits the unscaled
            // 13px hit box, while high-DPI visual styles paint a larger checkbox. If the
            // native click did not toggle the cell, treat the rest of the cell as the target.
            if (!object.Equals(cell.Value, beforeValue)) return false;
            cell.Value = !(beforeValue is bool && (bool)beforeValue);
            try { grid.EndEdit(); } catch { }
            return true;
        }

        private static void RemapStyle(DataGridViewCellStyle style, RoleSnapshot oldRoles)
        {
            if (style == null || oldRoles == null) return;
            ThemeRole role;
            if (style.ForeColor.A > 0 && oldRoles.Foreground.TryGetValue(style.ForeColor.ToArgb(), out role))
                style.ForeColor = RoleColor(role);
            if (style.BackColor.A > 0 && oldRoles.Background.TryGetValue(style.BackColor.ToArgb(), out role))
                style.BackColor = RoleColor(role);
            if (style.SelectionForeColor.A > 0 && oldRoles.Foreground.TryGetValue(style.SelectionForeColor.ToArgb(), out role))
                style.SelectionForeColor = RoleColor(role);
            if (style.SelectionBackColor.A > 0 && oldRoles.Background.TryGetValue(style.SelectionBackColor.ToArgb(), out role))
                style.SelectionBackColor = RoleColor(role);
        }

        private static void ApplyGeneric(Control control)
        {
            ControlMeta meta = Attach(control);
            ApplyRoleBack(control, meta, control.BackColor);
            if (!(control is Panel)) ApplyRoleFore(control, meta, control.ForeColor);
            EnsureFontMeta(control, meta);
            ApplyFont(control, meta);
            ApplyNative(control);
            control.Invalidate();
        }

        // Styles a ContextMenuStrip / ToolStrip with the current palette.
        public static void StyleMenu(ToolStrip menu)
        {
            if (menu == null) return;
            StyleToolStrip(menu);
        }

        private static void StyleToolStrip(ToolStrip strip)
        {
            Attach(strip);
            strip.Renderer = new ThemeMenuRenderer();
            strip.BackColor = Surface;
            strip.ForeColor = Ink;
            strip.Font = Face(14);
            foreach (ToolStripItem item in strip.Items) StyleToolStripItem(item);
            strip.Invalidate();
        }

        private static void StyleToolStripItem(ToolStripItem item)
        {
            if (item == null) return;
            item.ForeColor = item.Enabled ? Ink : Disabled;
            ToolStripDropDownItem dropDown = item as ToolStripDropDownItem;
            if (dropDown != null)
                foreach (ToolStripItem child in dropDown.DropDownItems) StyleToolStripItem(child);
        }

        public static Label Label(string text, int size, Color color, bool bold = false, bool opaque = false)
        {
            var label = new Label { Text = text, AutoEllipsis = true, AutoSize = false, ForeColor = color,
                Font = Face(size, bold), BackColor = opaque ? Surface : Color.Transparent, TextAlign = ContentAlignment.MiddleLeft,
                UseMnemonic = false, Margin = Padding.Empty };
            ControlMeta meta = Attach(label);
            meta.ForeRole = ForeRoleFor(color);
            if (meta.ForeRole == ThemeRole.Custom) meta.CustomFore = color;
            meta.FontPx = size;
            meta.FontBold = bold;
            meta.FontFixed = true;
            return label;
        }

        public static GraphicsPath Round(RectangleF rect, float r)
        {
            var path = new GraphicsPath();
            if (rect.Width <= 0f || rect.Height <= 0f) return path;
            float d = Math.Min(Math.Max(0f, r) * 2f, Math.Min(rect.Height, rect.Width));
            if (d < 0.5f)
            {
                path.AddRectangle(rect);
                return path;
            }
            path.AddArc(rect.Left, rect.Top, d, d, 180, 90);
            path.AddArc(rect.Right - d, rect.Top, d, d, 270, 90);
            path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
            path.AddArc(rect.Left, rect.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }

        // All icons share a 24-unit grid. Buttons keep native keyboard and accessibility behavior.
        public static void Glyph(Graphics g, string name, Color color, float x, float y, float size)
        {
            if (g == null || string.IsNullOrEmpty(name) || size <= 0f) return;
            GraphicsState saved = g.Save();
            try
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.TranslateTransform(x, y);
                g.ScaleTransform(size / 24f, size / 24f);
                using (var p = new Pen(color, 1.85f) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round })
                using (var b = new SolidBrush(color))
                {
                    switch (name)
                    {
                        case "overview":
                            foreach (int a in new int[] { 3, 14 })
                                foreach (int c in new int[] { 3, 14 })
                                    using (var r = Round(new RectangleF(a, c, 7, 7), 1.6f)) g.DrawPath(p, r);
                            break;
                        case "queue":
                            g.DrawPolygon(p, new Point[] { new Point(2, 7), new Point(12, 2), new Point(22, 7), new Point(12, 12) });
                            for (int j = 12; j <= 17; j += 5) { g.DrawLine(p, 2, j, 12, j + 5); g.DrawLine(p, 12, j + 5, 22, j); }
                            break;
                        case "history":
                            g.DrawArc(p, 3, 3, 18, 18, 213, 286);
                            g.DrawLine(p, 2, 4, 2, 9); g.DrawLine(p, 2, 9, 7, 9);
                            g.DrawLine(p, 12, 7, 12, 12); g.DrawLine(p, 12, 12, 15, 14);
                            break;
                        case "clock":
                            g.DrawEllipse(p, 3, 3, 18, 18);
                            g.DrawLine(p, 12, 7, 12, 12); g.DrawLine(p, 12, 12, 16, 14);
                            break;
                        case "power":
                            g.DrawLine(p, 8, 3, 8, 8); g.DrawLine(p, 16, 3, 16, 8);
                            g.DrawLine(p, 4, 8, 20, 8); g.DrawLine(p, 6, 8, 6, 12); g.DrawLine(p, 18, 8, 18, 12);
                            g.DrawArc(p, 6, 6, 12, 12, 0, 180); g.DrawLine(p, 12, 18, 12, 22); break;
                        case "plan":
                            using (var r = Round(new RectangleF(3, 5, 18, 16), 3)) g.DrawPath(p, r);
                            g.DrawLine(p, 3, 10, 21, 10); g.DrawLine(p, 8, 3, 8, 7); g.DrawLine(p, 16, 3, 16, 7);
                            g.DrawLine(p, 8, 15, 11, 15); break;
                        case "shield":
                            g.DrawPolygon(p, new Point[] { new Point(12, 2), new Point(20, 5), new Point(20, 12), new Point(18, 17),
                                new Point(12, 22), new Point(6, 17), new Point(4, 12), new Point(4, 5) });
                            g.DrawLine(p, 8, 12, 11, 15); g.DrawLine(p, 11, 15, 16, 9); break;
                        case "policy":
                            for (int i = 0; i < 3; i++)
                            {
                                int cy = 5 + i * 7, cx = i == 1 ? 15 : 9;
                                g.DrawLine(p, 3, cy, cx - 3, cy); g.DrawLine(p, cx + 3, cy, 21, cy); g.DrawEllipse(p, cx - 2.5f, cy - 2.5f, 5, 5);
                            }
                            break;
                        case "about":
                            g.DrawEllipse(p, 3, 3, 18, 18); g.FillEllipse(b, 10.5f, 6.5f, 3, 3); g.DrawLine(p, 12, 12, 12, 17); break;
                        case "search":
                            g.DrawEllipse(p, 3, 3, 14, 14); g.DrawLine(p, 15, 15, 21, 21); break;
                        case "refresh":
                            g.DrawArc(p, 4, 4, 16, 16, -38, 300); g.DrawLine(p, 19, 2, 19, 8); g.DrawLine(p, 19, 8, 13, 8); break;
                        case "play": g.FillPolygon(b, new Point[] { new Point(6, 3), new Point(21, 12), new Point(6, 21) }); break;
                        case "pause": g.FillRectangle(b, 6, 4, 4, 16); g.FillRectangle(b, 14, 4, 4, 16); break;
                        case "next": g.DrawLine(p, 9, 5, 16, 12); g.DrawLine(p, 16, 12, 9, 19); break;
                        case "down": g.DrawLine(p, 5, 9, 12, 16); g.DrawLine(p, 12, 16, 19, 9); break;
                        case "check": g.DrawLine(p, 4, 12, 10, 18); g.DrawLine(p, 10, 18, 20, 6); break;
                        case "dot": g.FillEllipse(b, 6, 6, 12, 12); break;
                    }
                }
            }
            finally { g.Restore(saved); }
        }
    }

    internal class Canvas : Panel
    {
        public Canvas()
        {
            DoubleBuffered = true;
            ResizeRedraw = true;
            BackColor = Theme.Background;
            ForeColor = Theme.Ink;
        }
    }

    internal sealed class CommandButton : Button
    {
        public string Glyph, Kind;
        public bool Selected;
        private bool hover;

        public CommandButton(string text, string kind, string glyph, Action action)
        {
            Text = text;
            Kind = kind;
            Glyph = glyph;
            FlatStyle = FlatStyle.Flat;
            FlatAppearance.BorderSize = 0;
            // ButtonBase skips the background by default. The rounded edges and
            // translucent fills need the parent painted into each reused buffer.
            SetStyle(ControlStyles.Opaque, false);
            SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint, true);
            BackColor = Color.Transparent;
            Cursor = Cursors.Hand;
            Font = Theme.Face(14);
            DoubleBuffered = true;
            if (action != null) Click += delegate { action(); };
            Theme.RegisterCustomPaint(this);
        }

        protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); hover = true; Invalidate(); }
        protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); hover = false; Invalidate(); }
        protected override void OnEnabledChanged(EventArgs e) { base.OnEnabledChanged(e); Invalidate(); }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Color fill = Color.Transparent, ink = Theme.Ink, border = Color.Transparent;
            bool hot = hover && Enabled;
            switch (Kind)
            {
                case "nav":
                    fill = Selected ? Theme.Selected : hot ? Theme.Line : Color.Transparent;
                    ink = Selected ? Theme.Blue : Theme.Muted; break;
                case "primary": fill = hot ? Theme.PrimaryHover : Theme.Primary; ink = Theme.OnAccent; break;
                case "white":
                    // These buttons sit on the fixed night-sky artwork, so keep the light treatment in both themes.
                    fill = hot ? Color.FromArgb(225, 234, 255) : Color.White;
                    ink = Color.FromArgb(37, 83, 212); break;
                case "glass":
                    fill = Color.FromArgb(hot ? 54 : 22, Color.White);
                    ink = Color.White; border = Color.FromArgb(116, Color.White); break;
                case "link": ink = Theme.Blue; if (hot) fill = Theme.Hover; break;
                case "tab": ink = Selected || hot ? Theme.Blue : Theme.Muted; break;
                default:
                    fill = hot ? Theme.Hover : Theme.Surface; border = Theme.Border;
                    if (Kind == "danger") ink = Theme.Red;
                    break;
            }
            if (!Enabled) { ink = Theme.Muted; fill = Theme.Rail; }
            using (var path = Theme.Round(new RectangleF(.5f, .5f, Width - 1, Height - 1), Theme.P(7)))
            using (var brush = new SolidBrush(fill))
            using (var pen = new Pen(border))
            {
                if (fill.A > 0) g.FillPath(brush, path);
                if (border.A > 0) g.DrawPath(pen, path);
            }
            if (Kind == "tab" && Selected)
                using (var brush = new SolidBrush(Theme.Blue)) g.FillRectangle(brush, Theme.P(6), Height - Theme.P(3), Width - Theme.P(12), Theme.P(3));
            bool nav = Kind == "nav";
            Font face = Theme.Face(nav ? 15 : 14, Selected || Kind == "primary" || Kind == "white");
            int icon = string.IsNullOrEmpty(Glyph) ? 0 : Theme.P(nav ? 20 : 17);
            int gap = icon > 0 && Text.Length > 0 ? Theme.P(nav ? 13 : 7) : 0;
            var flags = TextFormatFlags.NoPadding | TextFormatFlags.SingleLine | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix;
            int length = TextRenderer.MeasureText(g, Text, face, Size.Empty, flags).Width;
            int x = nav ? Theme.P(15) : (Width - icon - gap - length) / 2;
            if (icon > 0)
            {
                Theme.Glyph(g, Glyph, ink, x, (Height - icon) / 2f, icon);
                x += icon + gap;
            }
            TextRenderer.DrawText(g, Text, face, new Rectangle(x, 0, Width - x, Height), ink, flags);
            if (Focused && ShowFocusCues) ControlPaint.DrawFocusRectangle(g, Rectangle.Inflate(ClientRectangle, -4, -4), ink, fill);
        }
    }

    internal sealed class ThemeMenuRenderer : ToolStripProfessionalRenderer
    {
        public ThemeMenuRenderer() : base(new ThemeColorTable())
        {
            RoundedEdges = false;
        }

        protected override void OnRenderToolStripBackground(ToolStripRenderEventArgs e)
        {
            using (var brush = new SolidBrush(Theme.Surface)) e.Graphics.FillRectangle(brush, e.AffectedBounds);
        }

        protected override void OnRenderImageMargin(ToolStripRenderEventArgs e)
        {
            using (var brush = new SolidBrush(Theme.Rail)) e.Graphics.FillRectangle(brush, e.AffectedBounds);
        }

        protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e)
        {
            if (!e.Item.Enabled || (!e.Item.Selected && !e.Item.Pressed)) return;
            Rectangle bounds = new Rectangle(Point.Empty, e.Item.Size);
            using (var brush = new SolidBrush(Theme.Selected)) e.Graphics.FillRectangle(brush, bounds);
        }

        protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
        {
            e.TextColor = e.Item.Enabled ? Theme.Ink : Theme.Disabled;
            base.OnRenderItemText(e);
        }

        protected override void OnRenderArrow(ToolStripArrowRenderEventArgs e)
        {
            e.ArrowColor = e.Item.Enabled ? Theme.Ink : Theme.Disabled;
            base.OnRenderArrow(e);
        }

        protected override void OnRenderSeparator(ToolStripSeparatorRenderEventArgs e)
        {
            Rectangle bounds = e.Item.Bounds;
            using (var pen = new Pen(Theme.Line))
                e.Graphics.DrawLine(pen, bounds.Left + Theme.P(8), bounds.Height / 2, bounds.Right - Theme.P(8), bounds.Height / 2);
        }

        protected override void OnRenderToolStripBorder(ToolStripRenderEventArgs e)
        {
            Rectangle bounds = new Rectangle(0, 0, Math.Max(0, e.ToolStrip.Width - 1), Math.Max(0, e.ToolStrip.Height - 1));
            using (var pen = new Pen(Theme.Border)) e.Graphics.DrawRectangle(pen, bounds);
        }
    }

    internal sealed class ThemeColorTable : ProfessionalColorTable
    {
        public override Color ToolStripDropDownBackground { get { return Theme.Surface; } }
        public override Color MenuBorder { get { return Theme.Border; } }
        public override Color MenuItemBorder { get { return Theme.Selected; } }
        public override Color MenuItemSelected { get { return Theme.Selected; } }
        public override Color MenuItemSelectedGradientBegin { get { return Theme.Selected; } }
        public override Color MenuItemSelectedGradientEnd { get { return Theme.Selected; } }
        public override Color ImageMarginGradientBegin { get { return Theme.Rail; } }
        public override Color ImageMarginGradientMiddle { get { return Theme.Rail; } }
        public override Color ImageMarginGradientEnd { get { return Theme.Rail; } }
        public override Color SeparatorDark { get { return Theme.Line; } }
        public override Color SeparatorLight { get { return Theme.Line; } }
    }
}
