using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace Harmoni
{
    // Keep the native button's keyboard, focus and accessibility behaviour.
    // Icons are strokes rather than characters in the accessible button name.
    public sealed class ActionButton : Button
    {
        private bool hover, mouseDown, keyDown;
        private object mouseAction, keyAction;
        private string symbol = "";
        private double scale = 1;
        private Color surface;

        // Controls share a parent, but the main pair sits on a
        // separate card. Paint the visible area outside the rounded border.
        public Color SurfaceColor
        {
            get { return surface; }
            set { if (surface != value) { surface = value; Invalidate(); } }
        }
        public string Symbol
        {
            get { return symbol; }
            set { if (symbol != value) { symbol = value ?? ""; Invalidate(); } }
        }
        public double ScaleFactor
        {
            get { return scale; }
            set { if (scale != value) { scale = value; Invalidate(); } }
        }

        public ActionButton()
        {
            FlatStyle = FlatStyle.Flat;
            UseMnemonic = false;
            DoubleBuffered = true;
            SetStyle(ControlStyles.ResizeRedraw, true);
        }

        // A status poll can change the command between press and release.
        // Check its identity before allowing WinForms to raise Click.
        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left) { mouseDown = true; mouseAction = Tag; }
            base.OnMouseDown(e);
        }
        protected override void OnMouseUp(MouseEventArgs e)
        {
            try { base.OnMouseUp(e); }
            finally { if (e.Button == MouseButtons.Left) { mouseDown = false; Invalidate(); } }
        }
        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (!keyDown && (e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter)) {
                keyDown = true;
                keyAction = Tag;
            }
            base.OnKeyDown(e);
        }
        protected override void OnKeyUp(KeyEventArgs e)
        {
            try { base.OnKeyUp(e); }
            finally { if (e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter) { keyDown = false; Invalidate(); } }
        }
        protected override void OnLostFocus(EventArgs e)
        {
            mouseDown = keyDown = false;
            base.OnLostFocus(e);
        }
        protected override void OnClick(EventArgs e)
        {
            if (!Enabled || (mouseDown && !Equals(mouseAction, Tag)) || (keyDown && !Equals(keyAction, Tag))) return;
            base.OnClick(e);
        }
        protected override void OnMouseEnter(EventArgs e) { hover = true; base.OnMouseEnter(e); Invalidate(); }
        protected override void OnMouseLeave(EventArgs e) { hover = false; base.OnMouseLeave(e); Invalidate(); }

        private void DrawSymbol(Graphics g, float x, float y, Color ink)
        {
            GraphicsState state = g.Save();
            g.TranslateTransform(x, y);
            g.ScaleTransform((float)scale, (float)scale);
            using (Pen p = new Pen(ink, 1.8f)) {
                p.StartCap = p.EndCap = LineCap.Round;
                p.LineJoin = LineJoin.Round;
                switch (symbol) {
                    case "power":
                        g.DrawArc(p, -10, -10, 20, 20, -57, 294);
                        g.DrawLine(p, 0, -12, 0, -1);
                        break;
                    case "lock":
                        g.DrawArc(p, -4, -10, 8, 10, 180, 180);
                        g.DrawLine(p, -4, -5, -4, -2);
                        g.DrawLine(p, 4, -5, 4, -2);
                        g.DrawRectangle(p, -7, -2, 14, 11);
                        g.DrawLine(p, 0, 2, 0, 5);
                        break;
                    case "admin":
                        g.DrawLine(p, -9, 0, 9, 0);
                        g.DrawLine(p, 2, -7, 9, 0);
                        g.DrawLine(p, 2, 7, 9, 0);
                        break;
                    case "details-open":
                    case "details-closed":
                        if (symbol == "details-open") g.RotateTransform(90);
                        g.DrawLine(p, -3, -6, 3, 0);
                        g.DrawLine(p, -3, 6, 3, 0);
                        break;
                }
            }
            g.Restore(state);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            float s = (float)scale;
            if (Width <= 4 * s || Height <= 4 * s) return;
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Color fill = BackColor, ink = ForeColor, border = FlatAppearance.BorderColor;
            Color canvas = surface.IsEmpty ? (Parent == null ? fill : Parent.BackColor) : surface;
            if (!Enabled) {
                bool dark = canvas.GetBrightness() < 0.5;
                fill = SystemInformation.HighContrast ? SystemColors.Control :
                    (dark ? Color.FromArgb(54,60,68) : Color.FromArgb(230,232,235));
                ink = SystemInformation.HighContrast ? SystemColors.GrayText :
                    (dark ? Color.FromArgb(201,209,219) : Color.FromArgb(70,83,99));
                border = SystemInformation.HighContrast ? ink : fill;
            }
            g.Clear(canvas);
            float d = Math.Min(16 * s, Math.Min(Width, Height) - 2 * s);
            float right = Width - s - d, bottom = Height - s - d;
            using (GraphicsPath path = new GraphicsPath())
            using (SolidBrush brush = new SolidBrush(fill))
            using (Pen pen = new Pen(border, 1.3f * s)) {
                path.AddArc(s, s, d, d, 180, 90);
                path.AddArc(right, s, d, d, 270, 90);
                path.AddArc(right, bottom, d, d, 0, 90);
                path.AddArc(s, bottom, d, d, 90, 90);
                path.CloseFigure();
                g.FillPath(brush, path);
                if (Enabled && (hover || keyDown)) {
                    if (SystemInformation.HighContrast) pen.Width = 2 * s;
                    else {
                        brush.Color = Color.FromArgb((mouseDown || keyDown) ? 34 : 17, ink);
                        g.FillPath(brush, path);
                    }
                }
                g.DrawPath(pen, path);
            }
            const TextFormatFlags flags = TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix |
                TextFormatFlags.HorizontalCenter | TextFormatFlags.NoPadding;
            int gap = (int)Math.Round((symbol == "" ? 0 : 32) * scale);
            int available = Math.Max(1, Width - gap - (int)Math.Round(16 * scale));
            Size size = TextRenderer.MeasureText(g, Text, Font, new Size(available, Int32.MaxValue), flags);
            int width = Math.Min(available, size.Width);
            int left = (Width - width - gap) / 2;
            if (gap > 0) {
                bool before = symbol == "power" || symbol == "lock";
                DrawSymbol(g, before ? left + 11*s : left + width + gap - 11*s, Height / 2f, ink);
                if (before) left += gap;
            }
            TextRenderer.DrawText(g, Text, Font, new Rectangle(left, (Height - size.Height) / 2, width, size.Height), ink, flags);
            if (Focused && ShowFocusCues) {
                int inset = (int)Math.Round(5 * scale);
                ControlPaint.DrawFocusRectangle(g, Rectangle.Inflate(ClientRectangle, -inset, -inset), ink, fill);
            }
        }
    }

    public sealed class StageLabel : Label
    {
        private string flag;
        private double scale = 1;
        private int number;
        private bool connectLeft, connectRight;
        public string Flag
        {
            get { return flag; }
            set { if (flag != value) { flag = value; Invalidate(); } }
        }
        public double ScaleFactor
        {
            get { return scale; }
            set { if (scale != value) { scale = value; Invalidate(); } }
        }
        public int Number
        {
            get { return number; }
            set { if (number != value) { number = value; Invalidate(); } }
        }
        public bool ConnectLeft
        {
            get { return connectLeft; }
            set { if (connectLeft != value) { connectLeft = value; Invalidate(); } }
        }
        public bool ConnectRight
        {
            get { return connectRight; }
            set { if (connectRight != value) { connectRight = value; Invalidate(); } }
        }

        public StageLabel()
        {
            DoubleBuffered = true;
            SetStyle(ControlStyles.ResizeRedraw, true);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            bool high = SystemInformation.HighContrast, dark = BackColor.GetBrightness() < 0.5;
            bool current = flag == "Now", done = flag == "Done";
            bool special = flag == "Skipped" || flag == "Unrun" || flag == "Interrupted";
            float s = (float)scale, x = Width / 2f, y = 16 * s, radius = 15 * s;
            Color line = high ? ForeColor : (dark ? Color.FromArgb(70,87,106) : Color.FromArgb(192,201,208));
            Color edge = high ? ForeColor : (dark ? Color.FromArgb(148,169,191) : Color.FromArgb(118,141,161));
            Color accent = high ? SystemColors.Highlight : Color.FromArgb(242,201,100);
            Color check = high ? ForeColor : (dark ? Color.FromArgb(149,233,200) : Color.FromArgb(0,102,79));
            const TextFormatFlags center = TextFormatFlags.HorizontalCenter | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;
            string marker = special ? flag : number.ToString();
            float gap = radius + 5*s;
            if (special) {
                // Compact timelines still announce the full stage and status.
                if (TextRenderer.MeasureText(g, marker, Font, Size.Empty, center).Width > Width - 4*s)
                    marker = flag == "Interrupted" ? "!" : (flag == "Skipped" ? "Skip" : "\u2014");
                gap = TextRenderer.MeasureText(g, marker, Font, Size.Empty, center).Width / 2f + 5*s;
            }
            using (Pen pen = new Pen(line, 2*s)) {
                if (connectLeft && x > gap) g.DrawLine(pen, 0, y, x-gap, y);
                if (connectRight && x > gap) g.DrawLine(pen, x+gap, y, Width, y);
            }
            if (!special) {
                if (current || done) {
                    Color fill = current ? accent : (high ? BackColor :
                        (dark ? Color.FromArgb(25,64,57) : Color.FromArgb(230,244,236)));
                    using (SolidBrush brush = new SolidBrush(fill)) g.FillEllipse(brush, x-radius, y-radius, 2*radius, 2*radius);
                }
                if ((!done && !current) || high) {
                    using (Pen pen = new Pen(edge, 1.3f*s)) g.DrawEllipse(pen, x-radius, y-radius, 2*radius, 2*radius);
                }
            }
            if (done) {
                using (Pen pen = new Pen(check, 1.9f*s)) {
                    pen.LineJoin = LineJoin.Round;
                    g.DrawLines(pen, new[] { new PointF(x-6*s,y), new PointF(x-2*s,y+4*s), new PointF(x+6*s,y-5*s) });
                }
            } else {
                Color ink = current ? (high ? SystemColors.HighlightText : Color.FromArgb(29,49,72)) : ForeColor;
                TextRenderer.DrawText(g, marker, Font, new Rectangle(0,0,Width,(int)(32*s)),
                    ink, center | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
            }
            int top = (int)Math.Round(39*scale), inset = (int)Math.Round(4*scale);
            if (Height > top && Width > 2*inset) {
                TextRenderer.DrawText(g, Text, Font, new Rectangle(inset,top,Width-2*inset,Height-top),
                    ForeColor, center | TextFormatFlags.WordBreak);
            }
        }
    }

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
        private double requestedScale;
        private Size designClient;
        private bool applying;
        private bool initialized;
        private Rectangle lastWorkArea;
        private Rectangle collapsedBounds, expandedBounds;
        public int DetailsHeight { get; private set; }
        public bool DetailsOpen { get { return DetailsHeight > 0; } }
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

        // Only the operator's Details command can change the window height.
        // Keep the space allocated on that click until the next click, even
        // when a poll changes the number of checks or the current KU step.
        public void SetDetailsHeight(int units)
        {
            if (!Responsive || DetailsOpen == (units > 0)) return;
            Rectangle work = lastWorkArea.IsEmpty ? Screen.FromControl(this).WorkingArea : lastWorkArea;
            if (units > 0) {
                collapsedBounds = Bounds;
                int space = Math.Max(0, work.Height - Height);
                // At least one result plus a possible last-known-status line.
                // A maximized panel can use its existing space without moving.
                DetailsHeight = WindowState == FormWindowState.Normal
                    ? Math.Min(units, Math.Max(52, (int)Math.Floor(space / LayoutScale)))
                    : units;
                if (WindowState == FormWindowState.Normal) {
                    int height = Math.Min(work.Height, Height + Pixels(DetailsHeight));
                    int top = Math.Max(work.Top, Math.Min(Top, work.Bottom - height));
                    SetBounds(Left, top, Width, height);
                }
                expandedBounds = Bounds;
            } else {
                DetailsHeight = 0;
                if (WindowState == FormWindowState.Normal) {
                    // Undo exactly the pixels we added. Keep manual moves and
                    // resizes made while the checks were open.
                    int growth = expandedBounds.Height - collapsedBounds.Height;
                    int height = Math.Max(MinimumSize.Height, Height - growth);
                    int top = Top == expandedBounds.Top ? collapsedBounds.Top : Top;
                    top = Math.Max(work.Top, Math.Min(top, work.Bottom - height));
                    SetBounds(Left, top, Width, height);
                }
            }
            ApplyPanelScale(false);
        }

        // Fit either the two-column or stacked panel below the native menu.
        // Snap down to a small set of scales so dragging a window doesn't
        // leave a cached set of fonts for every pixel of its height.
        private double PanelScale()
        {
            int width = ClientSize.Width;
            int height = ClientSize.Height - (MainMenuStrip == null ? 0 : MainMenuStrip.Height);
            double wide = Math.Min(width / 720.0, height / (460.0 + DetailsHeight));
            double stacked = Math.Min(width / 350.0, height / (545.0 + DetailsHeight));
            double fit = Math.Floor(Math.Max(wide, stacked) * 32) / 32;
            return Math.Min(requestedScale, Math.Max(0.5, fit));
        }

        private void ApplyPanelScale(bool force)
        {
            if (WindowState == FormWindowState.Minimized) return;
            double scale = PanelScale();
            if (!force && scale == LayoutScale) return;
            LayoutScale = scale;
            if (LayoutScaleChanged == null) return;
            LayoutScaleChanged(this, EventArgs.Empty);
            // Changing menu fonts can take another few pixels of client space.
            double limit = PanelScale();
            if (limit < LayoutScale) {
                LayoutScale = limit;
                LayoutScaleChanged(this, EventArgs.Empty);
            }
        }

        protected override void OnResize(EventArgs e)
        {
            base.OnResize(e);
            if (Responsive && initialized && !applying) ApplyPanelScale(false);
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
                Size desired;
                // Windows may have capped a previous ClientSize request. WinForms
                // can still report the requested client size after that resize.
                Size frame = SizeFromClientSize(Size.Empty);
                int roomX = Math.Max(1, work.Width - frame.Width);
                int roomY = Math.Max(1, work.Height - frame.Height);
                if (Responsive) {
                    requestedScale = requested;
                    Size previous = first ? designClient : ClientSize;
                    double ratio = requested / (first ? designScale : LayoutScale);
                    desired = new Size((int)Math.Round(previous.Width * ratio), (int)Math.Round(previous.Height * ratio));
                    MinimumSize = new Size(Math.Min(work.Width, 350), Math.Min(work.Height, 490));
                } else {
                    // Preserve the preferred zoom when it fits. Very small screens
                    // can scroll the original 100% layout, including the footer.
                    double fit = Math.Min(roomX / (double)designClient.Width, roomY / (double)designClient.Height);
                    LayoutScale = Math.Min(requested, Math.Max(1, designScale * fit));
                    desired = new Size(Rescale(designClient.Width), Rescale(designClient.Height));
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
            if (Responsive) ApplyPanelScale(true);
            else if (LayoutScaleChanged != null) LayoutScaleChanged(this, EventArgs.Empty);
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
