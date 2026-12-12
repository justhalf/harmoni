using System;
using System.Collections.Generic;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace Harmoni
{
    // PowerShell hosts WinForms on .NET Framework, where DeviceDpi and GDI+
    // can both stay at 96 on a 200% display. Keep geometry in logical units.
    public class DisplayForm : Form
    {
        [DllImport("user32.dll")] private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
        [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr window);
        [DllImport("user32.dll")] private static extern uint GetDpiForSystem();
        [DllImport("user32.dll")] private static extern bool SetProcessDPIAware();
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);

        public static IntPtr EnableDisplayScaling()
        {
            try {
                IntPtr previous = SetThreadDpiAwarenessContext(new IntPtr(-4)); // Per-monitor v2
                if (previous == IntPtr.Zero) previous = SetThreadDpiAwarenessContext(new IntPtr(-2));
                return previous;
            } catch (EntryPointNotFoundException) { SetProcessDPIAware(); return IntPtr.Zero; }
        }

        public static void RestoreDisplayScaling(IntPtr previous)
        {
            if (previous != IntPtr.Zero) SetThreadDpiAwarenessContext(previous);
        }

        public static double SystemScale()
        {
            try { return Math.Max(1, GetDpiForSystem() / 96.0); }
            catch (EntryPointNotFoundException) {
                using (Graphics screen = Graphics.FromHwnd(IntPtr.Zero)) return screen.DpiX / 96.0;
            }
        }

        private sealed class LayoutItem
        {
            public Control Control;
            public Rectangle Bounds;
            public string Family;
            public FontStyle Style;
            public double Points;
        }

        private readonly List<LayoutItem> layout = new List<LayoutItem>();
        private readonly Dictionary<string, Font> fonts = new Dictionary<string, Font>();
        private readonly double designScale;
        private Size designClient;
        private bool applying;
        private bool initialized;
        private Rectangle lastWorkArea;
        public double LayoutScale { get; private set; }
        public bool Responsive { get; set; }
        public event EventHandler LayoutScaleChanged;

        public DisplayForm() : this(SystemScale()) { }
        public DisplayForm(double initialScale)
        {
            LayoutScale = designScale = initialScale;
            AutoScaleMode = AutoScaleMode.None;
            AutoScroll = true;
        }

        public int Pixels(double units) { return (int)Math.Round(units * LayoutScale); }

        public Font Typeface(string family, double points) { return Typeface(family, points, FontStyle.Regular, false); }
        public Font InputFont(double points) { return Typeface("Segoe UI", points, FontStyle.Regular, true); }
        private Font Typeface(string family, double points, FontStyle style, bool native)
        {
            // WinForms TextRenderer measures point sizes against the system DPI.
            // Native edit controls use GDI+ font handles, which can still use 96 DPI.
            float size = native ? Pixels(points * 96.0 / 72) : (float)(points * LayoutScale / SystemScale());
            string key = family + "|" + size + "|" + style + "|" + native;
            Font value;
            if (!fonts.TryGetValue(key, out value)) {
                value = new Font(family, size, style, native ? GraphicsUnit.Pixel : GraphicsUnit.Point);
                fonts.Add(key, value);
            }
            return value;
        }

        private void Remember(Control control)
        {
            Font font = control.Font;
            layout.Add(new LayoutItem {
                Control = control, Bounds = control.Bounds, Family = font.Name, Style = font.Style,
                Points = font.Unit == GraphicsUnit.Pixel ? font.Size * 72.0 / (96.0 * designScale) : font.SizeInPoints * SystemScale() / designScale
            });
            foreach (Control child in control.Controls) Remember(child);
        }

        private int Rescale(int pixels) { return Pixels(pixels / designScale); }

        private int WindowDpi()
        {
            try { return (int)GetDpiForWindow(Handle); }
            catch (EntryPointNotFoundException) { return (int)Math.Round(SystemScale() * 96); }
        }

        protected override void OnLoad(EventArgs e)
        {
            FitDisplay(WindowDpi(), Screen.FromHandle(Handle).WorkingArea, Location);
            base.OnLoad(e);
        }

        // Recalculate from the original coordinates on every move. Never multiply
        // the last rounded layout, which would drift across fractional scales.
        public void FitDisplay(int dpi, Rectangle work, Point origin)
        {
            if (applying || work.Width <= 0 || work.Height <= 0) return;
            applying = true;
            bool first = !initialized;
            if (first) {
                designClient = ClientSize;
                if (!Responsive) Remember(this);
                initialized = true;
            }
            SuspendLayout();
            try {
                lastWorkArea = work;
                double requested = Math.Max(1, dpi / 96.0);
                double oldScale = LayoutScale;
                Size oldSize = ClientSize;
                // Windows may have capped a previous ClientSize request. WinForms
                // can still report the requested client size after that resize.
                Size frame = SizeFromClientSize(Size.Empty);
                int roomX = Math.Max(1, work.Width - frame.Width);
                int roomY = Math.Max(1, work.Height - frame.Height);
                if (Responsive) {
                    // The dashboard reflows vertically and scrolls its own viewport.
                    LayoutScale = Math.Min(requested, Math.Max(1, roomX / 350.0));
                    MinimumSize = new Size(Math.Min(work.Width, Pixels(350)), Math.Min(work.Height, Pixels(350)));
                } else {
                    // Preserve the preferred zoom when it fits. Very small screens
                    // can scroll the original 100% layout, including the footer.
                    double fit = Math.Min(roomX / (double)designClient.Width, roomY / (double)designClient.Height);
                    LayoutScale = Math.Min(requested, Math.Max(1, designScale * fit));
                    // AutoScrollPosition ignores resets before the form is shown.
                    SetDisplayRectLocation(0, 0);
                    AutoScrollMinSize = Size.Empty;
                    foreach (LayoutItem item in layout) {
                        bool native = item.Control is TextBoxBase || item.Control is ComboBox;
                        item.Control.Font = Typeface(item.Family, item.Points, item.Style, native);
                        if (item.Control == this) continue;
                        Rectangle r = item.Bounds;
                        item.Control.SetBounds(Rescale(r.X), Rescale(r.Y), Rescale(r.Width), Rescale(r.Height));
                    }
                }
                Size desired = Responsive && !first
                    ? new Size(Pixels(oldSize.Width / oldScale), Pixels(oldSize.Height / oldScale))
                    : new Size(Rescale(designClient.Width), Rescale(designClient.Height));
                if (WindowState == FormWindowState.Normal) {
                    Size = new Size(Math.Min(work.Width, desired.Width + frame.Width),
                                    Math.Min(work.Height, desired.Height + frame.Height));
                    if (!Responsive) AutoScrollMinSize = desired;
                    if (first && (StartPosition == FormStartPosition.CenterScreen || StartPosition == FormStartPosition.CenterParent)) {
                        Rectangle target = Owner == null ? work : Owner.Bounds;
                        origin = new Point(target.Left + (target.Width - Width) / 2, target.Top + (target.Height - Height) / 2);
                    }
                    Location = new Point(Math.Max(work.Left, Math.Min(origin.X, work.Right - Width)),
                                         Math.Max(work.Top, Math.Min(origin.Y, work.Bottom - Height)));
                }
            } finally {
                ResumeLayout(true);
                applying = false;
            }
            if (LayoutScaleChanged != null) LayoutScaleChanged(this, EventArgs.Empty);
            Invalidate(true);
        }

        protected override void WndProc(ref Message message)
        {
            const int DpiChanged = 0x02E0, DisplayChange = 0x007E, SettingChange = 0x001A, ExitSizeMove = 0x0232;
            if (initialized && !applying && message.Msg == DpiChanged && message.LParam != IntPtr.Zero) {
                Point point = new Point(Marshal.ReadInt32(message.LParam), Marshal.ReadInt32(message.LParam, 4));
                Rectangle rect = Rectangle.FromLTRB(point.X, point.Y, Marshal.ReadInt32(message.LParam, 8), Marshal.ReadInt32(message.LParam, 12));
                FitDisplay((int)(message.WParam.ToInt64() & 0xffff), Screen.FromRectangle(rect).WorkingArea, point);
                message.Result = IntPtr.Zero;
                return;
            }
            base.WndProc(ref message);
            if (initialized && !applying && IsHandleCreated &&
                (message.Msg == DisplayChange || (message.Msg == SettingChange && message.WParam.ToInt64() == 47) ||
                 (message.Msg == ExitSizeMove && Screen.FromHandle(Handle).WorkingArea != lastWorkArea))) {
                FitDisplay(WindowDpi(), Screen.FromHandle(Handle).WorkingArea, Location);
            }
        }

        protected override void Dispose(bool disposing)
        {
            base.Dispose(disposing);
            if (disposing) {
                foreach (Font font in fonts.Values) font.Dispose();
                fonts.Clear();
            }
        }
    }
}
