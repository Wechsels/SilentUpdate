using System.Drawing;
using System.Drawing.Drawing2D;

namespace SilentUpdateTray
{
    public static class Brand
    {
        public static void Draw(Graphics graphics, float x, float y, float size)
        {
            GraphicsState saved = graphics.Save();
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            graphics.TranslateTransform(x, y);
            graphics.ScaleTransform(size / 64, size / 64);
            using (var background = new SolidBrush(Color.FromArgb(37, 83, 212)))
            using (var cyan = new SolidBrush(Color.FromArgb(119, 231, 253)))
            using (var white = new Pen(Color.White, 5) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round })
            {
                graphics.FillEllipse(background, 0, 0, 64, 64);
                graphics.DrawArc(white, 11, 11, 42, 42, -14, 290);
                graphics.DrawLine(white, 32, 22, 32, 41);
                graphics.DrawLines(white, new Point[] { new Point(23, 33), new Point(32, 42), new Point(41, 33) });
                graphics.FillEllipse(cyan, 41, 12, 10, 10);
            }
            graphics.Restore(saved);
        }
    }
}
