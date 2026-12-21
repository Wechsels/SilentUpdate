using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace SilentUpdateTray
{
    // Render at window resolution, with the moon anchored to the right of the actions.
    internal sealed class NightSky : Canvas
    {
        public NightSky()
        {
            Theme.RegisterCustomPaint(this);
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            if (Width < 2 || Height < 2) return;
            Graphics g = e.Graphics;
            GraphicsState saved = g.Save();
            try
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.Clear(Theme.Background);
                using (var path = Theme.Round(ClientRectangle, Theme.P(15)))
                using (var sky = new LinearGradientBrush(ClientRectangle, Color.FromArgb(33, 59, 158), Color.FromArgb(59, 109, 229), 9f))
                {
                    g.FillPath(sky, path);
                    g.SetClip(path);
                }
                float scaleX = Math.Max(0.01f, (Width - Theme.P(362)) / 414f);
                float scaleY = Math.Max(0.01f, Height / 195f);
                g.TranslateTransform(Width, 0);
                g.ScaleTransform(Math.Min(scaleX, scaleY), scaleY);
                DrawScene(g);
            }
            finally { g.Restore(saved); }
        }

        private static void DrawScene(Graphics g)
        {
            var random = new Random(42);
            using (var halo = new GraphicsPath())
            {
                halo.AddEllipse(-402, -102, 545, 438);
                using (var light = new PathGradientBrush(halo))
                {
                    light.CenterColor = Color.FromArgb(185, 118, 183, 255);
                    light.SurroundColors = new[] { Color.FromArgb(0, 94, 155, 255) };
                    g.FillPath(light, halo);
                }
            }
            for (int i = 0; i < 82; i++)
            {
                float x = -random.Next(6, 440), y = random.Next(5, 138);
                float r = random.Next(6, 20) / 10f;
                using (var star = new SolidBrush(Color.FromArgb(random.Next(75, 216), Color.White)))
                    g.FillEllipse(star, x, y, r, r);
            }
            foreach (var a in new[] { new Point(-201, 44), new Point(-58, 69), new Point(-292, 87), new Point(-105, 22) })
            {
                g.FillPolygon(Brushes.White, new PointF[] { new PointF(a.X, a.Y - 4), new PointF(a.X + 1, a.Y - 1),
                    new PointF(a.X + 4, a.Y), new PointF(a.X + 1, a.Y + 1), new PointF(a.X, a.Y + 4),
                    new PointF(a.X - 1, a.Y + 1), new PointF(a.X - 4, a.Y), new PointF(a.X - 1, a.Y - 1) });
            }
            using (var moon = new GraphicsPath())
            {
                moon.AddBezier(-137, 33, -174, 44, -155, 101, -119, 82);
                moon.AddBezier(-119, 82, -112, 78, -108, 72, -106, 65);
                moon.AddBezier(-106, 65, -128, 73, -146, 55, -137, 33);
                g.FillPath(Brushes.AliceBlue, moon);
            }
            // Snow-lit ridgelines above a narrow lake.
            Ridge(g, 0x81ABFA, -452,195, -356,166, -306,158, -265,124, -242,132, -208,109, -168,131, -151,125, -117,139, -66,91, 0,140);
            Ridge(g, 0x517CE0, -414,195, -337,158, -320,164, -249,114, -235,104, -204,124, -189,134, -179,133, -146,154, -74,115, 0,132);
            Ridge(g, 0xB6D2FF, -269,128, -235,104, -207,122, -227,116, -217,126, -239,113, -249,121, -246,115);
            Ridge(g, 0x365EC8, -293,195, -156,157, -133,143, -115,141, -69,111, -47,90, -24,103, 0,93);
            Ridge(g, 0x8CB3FF, -94,127, -69,111, -47,90, -25,103, -46,98, -56,114, -57,106);
            Ridge(g, 0x284CB5, -552,195, -379,169, -315,136, -307,143, -290,144, -256,164, -196,170, 0,136);
            using (var lake = new LinearGradientBrush(new Rectangle(-400, 160, 401, 38), Color.FromArgb(110, 166, 253), Color.FromArgb(44, 86, 192), 90f))
                g.FillRectangle(lake, -300, 161, 300, 36);
            for (int i = 0; i < 36; i++)
            {
                float y = random.Next(162, 196);
                using (var p = new Pen(Color.FromArgb(random.Next(42, 138), Color.AliceBlue), .8f))
                {
                    int x = random.Next(-184, -122);
                    g.DrawLine(p, x, y, x + random.Next(4, 42), y);
                }
            }
            Ridge(g, 0x203F9B, -489,195, -378,170, -343,151, -303,158, -249,168, -188,177, -261,182, -150,195);
            Ridge(g, 0x152F80, -185,195, -90,180, -139,176, -100,166, -64,154, 0,132);
            for (int i = 0; i < 60; i++)
            {
                int x = random.Next(-92, 3);
                Pine(g, x, 138 - x / 3, random.Next(6, 26) + (92 + x) / 6, 0x152F80);
            }
            for (int i = 0; i < 34; i++)
            {
                int x = random.Next(-365, -268);
                Pine(g, x, 158 + (365 + x) / 8, random.Next(5, 20), 0x203F9B);
            }
            Ridge(g, 0x102664, -124,195, -74,182, -42,164, 0,159);
            Pine(g, -27, 175, 84, 0x102664);
            Pine(g, -55, 184, 61, 0x102664);
            Pine(g, -7, 182, 62, 0x102664);
            Pine(g, -78, 190, 36, 0x102664);
        }

        private static void Ridge(Graphics g, int rgb, params int[] xy)
        {
            Point[] points = new Point[xy.Length / 2 + 1];
            for (int i = 0; i < xy.Length; i += 2) points[i / 2] = new Point(xy[i], xy[i + 1]);
            points[points.Length - 1] = xy[1] == 195 && xy[xy.Length - 2] == 0 ? new Point(0, 195) : points[0];
            using (var brush = new SolidBrush(Color.FromArgb(rgb >> 16, rgb >> 8 & 255, rgb & 255))) g.FillPolygon(brush, points);
        }

        private static void Pine(Graphics g, float x, float y, float h, int rgb)
        {
            using (var brush = new SolidBrush(Color.FromArgb(rgb >> 16, rgb >> 8 & 255, rgb & 255)))
            {
                g.FillRectangle(brush, x - h * .018f, y - h * .8f, h * .036f, h * .85f);
                for (int i = 0; i < 6; i++)
                {
                    float top = y - h + h * .116f * i, bottom = top + h * .32f, w = h * (.062f + .019f * i);
                    g.FillPolygon(brush, new[] { new PointF(x, top), new PointF(x + w, bottom),
                        new PointF(x, bottom - h * .05f), new PointF(x - w, bottom) });
                }
            }
        }
    }
}
