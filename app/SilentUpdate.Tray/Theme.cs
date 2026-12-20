using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    internal static class Theme
    {
        public static readonly Color Background = Color.FromArgb(244, 246, 248);
        public static readonly Color Surface = Color.White;
        public static readonly Color SurfaceAlt = Color.FromArgb(248, 250, 252);
        public static readonly Color Sidebar = Color.White;
        public static readonly Color SidebarHover = Color.FromArgb(242, 246, 245);
        public static readonly Color SidebarSelected = Color.FromArgb(231, 245, 239);
        public static readonly Color Accent = Color.FromArgb(21, 138, 104);
        public static readonly Color AccentDark = Color.FromArgb(15, 110, 83);
        public static readonly Color AccentSoft = Color.FromArgb(234, 246, 241);
        public static readonly Color Text = Color.FromArgb(23, 33, 43);
        public static readonly Color Muted = Color.FromArgb(102, 112, 133);
        public static readonly Color Line = Color.FromArgb(226, 232, 238);
        public static readonly Color Success = Color.FromArgb(19, 138, 91);
        public static readonly Color Warn = Color.FromArgb(183, 110, 0);
        public static readonly Color WarnSoft = Color.FromArgb(255, 245, 229);
        public static readonly Color Danger = Color.FromArgb(196, 61, 75);
        public static readonly Color DangerSoft = Color.FromArgb(255, 240, 241);

        public static Font Font(float size, FontStyle style)
        {
            return new Font("Microsoft YaHei UI", size, style, GraphicsUnit.Point);
        }

        public static Font Regular(float size) { return Font(size, FontStyle.Regular); }
        public static Font Bold(float size) { return Font(size, FontStyle.Bold); }

        public static Button Button(string text, bool primary)
        {
            Button button = new Button();
            button.Text = text;
            button.AutoSize = false;
            button.Height = 34;
            button.MinimumSize = new Size(84, 34);
            button.FlatStyle = FlatStyle.Flat;
            button.FlatAppearance.BorderSize = primary ? 0 : 1;
            button.FlatAppearance.BorderColor = Theme.Line;
            button.FlatAppearance.MouseOverBackColor = primary ? Theme.AccentDark : Theme.SurfaceAlt;
            button.FlatAppearance.MouseDownBackColor = primary ? Theme.AccentDark : Theme.Line;
            button.BackColor = primary ? Theme.Accent : Theme.Surface;
            button.ForeColor = primary ? Color.White : Theme.Text;
            button.Font = Theme.Font(8.7F, primary ? FontStyle.Bold : FontStyle.Regular);
            button.Cursor = Cursors.Hand;
            button.Margin = new Padding(0, 0, 8, 0);
            button.UseVisualStyleBackColor = false;
            button.Resize += delegate(object sender, EventArgs e)
            {
                Button b = (Button)sender;
                if (b.Width <= 1 || b.Height <= 1) return;
                using (GraphicsPath path = RoundedPath(new Rectangle(0, 0, b.Width - 1, b.Height - 1), 6))
                {
                    b.Region = new Region(path);
                }
            };
            return button;
        }

        public static Button DangerButton(string text)
        {
            Button button = Button(text, false);
            button.ForeColor = Theme.Danger;
            button.FlatAppearance.BorderColor = Color.FromArgb(240, 196, 201);
            button.FlatAppearance.MouseOverBackColor = Theme.DangerSoft;
            return button;
        }

        public static Label Label(string text, float size, Color color, bool bold)
        {
            Label label = new Label();
            label.Text = text;
            label.AutoSize = true;
            label.ForeColor = color;
            label.Font = Theme.Font(size, bold ? FontStyle.Bold : FontStyle.Regular);
            label.BackColor = Color.Transparent;
            label.Margin = new Padding(0);
            return label;
        }

        public static TextBox TextBox(string value, bool multiline)
        {
            TextBox box = new TextBox();
            box.Text = value ?? "";
            box.Multiline = multiline;
            box.BorderStyle = BorderStyle.FixedSingle;
            box.Font = Theme.Regular(multiline ? 8.9F : 9.1F);
            box.ForeColor = Theme.Text;
            box.BackColor = Theme.Surface;
            if (multiline)
            {
                box.ScrollBars = ScrollBars.Vertical;
                box.AcceptsReturn = true;
                box.WordWrap = true;
            }
            return box;
        }

        public static NumericUpDown Number(decimal value, decimal minimum, decimal maximum, int decimals)
        {
            NumericUpDown number = new NumericUpDown();
            number.Minimum = minimum;
            number.Maximum = maximum;
            number.DecimalPlaces = decimals;
            number.Increment = decimals > 0 ? 0.1M : 1M;
            number.Value = Math.Max(minimum, Math.Min(maximum, value));
            number.Font = Theme.Regular(9.1F);
            number.ForeColor = Theme.Text;
            number.BackColor = Theme.Surface;
            number.BorderStyle = BorderStyle.FixedSingle;
            number.MinimumSize = new Size(110, 28);
            number.Height = 28;
            number.TextAlign = HorizontalAlignment.Left;
            number.Dock = DockStyle.Fill;
            return number;
        }

        public static CheckBox CheckBox(string text)
        {
            CheckBox check = new CheckBox();
            check.Text = text;
            check.AutoSize = true;
            check.Font = Theme.Regular(9F);
            check.ForeColor = Theme.Text;
            check.BackColor = Color.Transparent;
            check.Cursor = Cursors.Hand;
            check.Margin = new Padding(0, 4, 22, 4);
            return check;
        }

        public static GraphicsPath RoundedPath(Rectangle bounds, int radius)
        {
            int diameter = radius * 2;
            GraphicsPath path = new GraphicsPath();
            if (radius <= 0 || bounds.Width <= 1 || bounds.Height <= 1)
            {
                path.AddRectangle(bounds);
                return path;
            }
            path.AddArc(bounds.X, bounds.Y, diameter, diameter, 180, 90);
            path.AddArc(bounds.Right - diameter, bounds.Y, diameter, diameter, 270, 90);
            path.AddArc(bounds.Right - diameter, bounds.Bottom - diameter, diameter, diameter, 0, 90);
            path.AddArc(bounds.X, bounds.Bottom - diameter, diameter, diameter, 90, 90);
            path.CloseFigure();
            return path;
        }
    }

    internal sealed class DoubleBufferedPanel : Panel
    {
        public DoubleBufferedPanel()
        {
            DoubleBuffered = true;
            ResizeRedraw = true;
        }
    }

    internal sealed class CardPanel : Panel
    {
        public Color BorderColor = Theme.Line;
        public int Radius = 8;

        public CardPanel()
        {
            BackColor = Theme.Surface;
            DoubleBuffered = true;
            ResizeRedraw = true;
            Padding = new Padding(20);
        }

        protected override void OnResize(EventArgs eventargs)
        {
            base.OnResize(eventargs);
            if (Width > 4 && Height > 4)
            {
                using (GraphicsPath path = Theme.RoundedPath(new Rectangle(0, 0, Width - 1, Height - 1), Radius))
                {
                    Region = new Region(path);
                }
            }
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            using (GraphicsPath path = Theme.RoundedPath(new Rectangle(0, 0, Width - 1, Height - 1), Radius))
            using (Pen pen = new Pen(BorderColor, 1F))
            {
                e.Graphics.DrawPath(pen, path);
            }
        }
    }

    internal sealed class NavButton : Button
    {
        private bool selected;

        public bool Selected
        {
            get { return selected; }
            set
            {
                selected = value;
                BackColor = selected ? Theme.SidebarSelected : Theme.Sidebar;
                ForeColor = selected ? Theme.AccentDark : Theme.Text;
                Font = Theme.Font(9.2F, selected ? FontStyle.Bold : FontStyle.Regular);
                Invalidate();
            }
        }

        public NavButton(string text)
        {
            Text = text;
            Height = 40;
            FlatStyle = FlatStyle.Flat;
            FlatAppearance.BorderSize = 0;
            FlatAppearance.MouseOverBackColor = Theme.SidebarHover;
            FlatAppearance.MouseDownBackColor = Theme.SidebarSelected;
            TextAlign = ContentAlignment.MiddleLeft;
            Padding = new Padding(16, 0, 0, 0);
            Font = Theme.Regular(9.2F);
            BackColor = Theme.Sidebar;
            ForeColor = Theme.Text;
            Cursor = Cursors.Hand;
            TabStop = false;
            Margin = new Padding(0);
            Resize += delegate
            {
                if (Width > 2 && Height > 2)
                {
                    using (GraphicsPath path = Theme.RoundedPath(new Rectangle(0, 0, Width - 1, Height - 1), 6))
                    {
                        Region = new Region(path);
                    }
                }
            };
        }
    }

    internal sealed class ToggleSwitch : CheckBox
    {
        public ToggleSwitch()
        {
            AutoSize = false;
            Height = 28;
            Width = 250;
            Font = Theme.Regular(9F);
            ForeColor = Theme.Text;
            BackColor = Theme.Surface;
            Cursor = Cursors.Hand;
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
        }

        protected override void OnPaint(PaintEventArgs pevent)
        {
            pevent.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            pevent.Graphics.Clear(BackColor);
            Rectangle track = new Rectangle(1, 4, 38, 20);
            using (GraphicsPath path = Theme.RoundedPath(track, 10))
            using (SolidBrush trackBrush = new SolidBrush(Checked ? Theme.Accent : Color.FromArgb(190, 200, 208)))
            {
                pevent.Graphics.FillPath(trackBrush, path);
            }
            int knobX = Checked ? 21 : 3;
            using (SolidBrush knob = new SolidBrush(Color.White))
            {
                pevent.Graphics.FillEllipse(knob, knobX, 6, 16, 16);
            }
            Rectangle textRect = new Rectangle(50, 0, Math.Max(0, Width - 50), Height);
            TextRenderer.DrawText(pevent.Graphics, Text, Font, textRect, Enabled ? ForeColor : Theme.Muted, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
        }

        protected override void OnCheckedChanged(EventArgs e)
        {
            base.OnCheckedChanged(e);
            Invalidate();
        }
    }
}
