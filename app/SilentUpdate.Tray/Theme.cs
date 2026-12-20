using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    internal static class Theme
    {
        public static readonly Color Ink = Color.FromArgb(24, 36, 61);
        public static readonly Color Muted = Color.FromArgb(85, 103, 130);
        public static readonly Color Rail = Color.FromArgb(244, 247, 252);
        public static readonly Color Line = Color.FromArgb(225, 231, 241);
        public static readonly Color Blue = Color.FromArgb(37, 83, 212);
        public static readonly Color Selected = Color.FromArgb(225, 234, 255);
        public static readonly Color Green = Color.FromArgb(7, 125, 96);
        public static readonly Color Red = Color.FromArgb(182, 53, 62);
        public static readonly Color Amber = Color.FromArgb(158, 91, 12);
        public static float Scale = 1;
        public static int P(double n) { return (int)Math.Round(n * Scale); }
        private static readonly Dictionary<int, Font> fonts = new Dictionary<int, Font>();

        public static Font Face(int px, bool bold = false)
        {
            int size = P(px);
            int key = bold ? -size : size;
            Font font;
            if (!fonts.TryGetValue(key, out font))
            {
                font = new Font("Microsoft YaHei UI", size, bold ? FontStyle.Bold : FontStyle.Regular, GraphicsUnit.Pixel);
                fonts.Add(key, font);
            }
            return font;
        }

        public static Label Label(string text, int size, Color color, bool bold = false)
        {
            return new Label { Text = text, AutoEllipsis = true, AutoSize = false, ForeColor = color,
                Font = Face(size, bold), BackColor = Color.Transparent, TextAlign = ContentAlignment.MiddleLeft,
                UseMnemonic = false, Margin = Padding.Empty };
        }

        public static GraphicsPath Round(RectangleF rect, float r)
        {
            var path = new GraphicsPath();
            float d = Math.Min(r * 2, Math.Min(rect.Height, rect.Width));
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
            GraphicsState saved = g.Save();
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TranslateTransform(x, y);
            g.ScaleTransform(size / 24, size / 24);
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
            g.Restore(saved);
        }
    }

    internal class Canvas : Panel
    {
        public Canvas() { DoubleBuffered = true; ResizeRedraw = true; }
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
            BackColor = Color.Transparent;
            Cursor = Cursors.Hand;
            Font = Theme.Face(14);
            DoubleBuffered = true;
            Click += delegate { action(); };
        }

        protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); hover = true; Invalidate(); }
        protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); hover = false; Invalidate(); }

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
                case "primary": fill = hot ? Color.FromArgb(25, 62, 173) : Theme.Blue; ink = Color.White; break;
                case "white": fill = hot ? Theme.Selected : Color.White; ink = Theme.Blue; break;
                case "glass": fill = Color.FromArgb(hot ? 54 : 22, Color.White); ink = Color.White; border = Color.FromArgb(116, Color.White); break;
                case "link": ink = Theme.Blue; if (hot) fill = Theme.Rail; break;
                case "tab": ink = Selected || hot ? Theme.Blue : Theme.Muted; break;
                default:
                    fill = hot ? Theme.Rail : Color.White; border = Color.FromArgb(207, 216, 230);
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
}
