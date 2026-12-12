using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.IO.Compression;
using System.IO.Pipes;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("GPBB Harmoni Setup")]
[assembly: AssemblyProduct("GPBB Harmoni")]

internal static class SetupLauncher
{
    private const string Title = "GPBB Harmoni Setup";

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int SetCurrentProcessExplicitAppUserModelID(string appId);

    [STAThread]
    private static int Main(string[] args)
    {
        bool verifying = args.Length == 1 && args[0].Equals("-VerifyPackage", StringComparison.OrdinalIgnoreCase);
        string staging = Path.Combine(Path.GetTempPath(), "harmoni-" + Path.GetRandomFileName());
        try
        {
            string package = Path.Combine(staging, "pkg");
            if (verifying)
            {
                ExtractPackage(staging, package);
                using (Process check = StartSetup(package, "Install", null, null))
                {
                    Console.Error.Write(check.StandardError.ReadToEnd());
                    check.WaitForExit();
                    return check.ExitCode;
                }
            }

            Harmoni.DisplayForm.EnableDisplayScaling();
            SetCurrentProcessExplicitAppUserModelID("GPBB.Harmoni.Setup");
            Application.EnableVisualStyles();
            using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("HarmoniIcon"))
            using (var icon = new Icon(stream, 64, 64))
            using (Stream artwork = Assembly.GetExecutingAssembly().GetManifestResourceStream("HarmoniMark"))
            using (Image mark = Image.FromStream(artwork))
            using (var wizard = new SetupWizard(InstallAction(args), staging, icon, mark))
            {
                Application.Run(wizard);
                return wizard.ExitCode;
            }
        }
        catch (Exception error)
        {
            if (verifying) Console.Error.WriteLine(error);
            else MessageBox.Show(error.Message, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
        finally
        {
            try { Directory.Delete(staging, true); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }

    private static string InstallAction(string[] args)
    {
        if (args.Length == 0)
            return "Install";
        if (args.Length == 2 && args[0].Equals("-InstallAction", StringComparison.OrdinalIgnoreCase))
        {
            foreach (string action in new[] { "Install", "Repair", "Uninstall" })
            {
                if (args[1].Equals(action, StringComparison.OrdinalIgnoreCase))
                    return action;
            }
        }
        throw new ArgumentException("Open setup directly or use -InstallAction Repair or -InstallAction Uninstall.");
    }

    private static void ExtractPackage(string staging, string package)
    {
        Directory.CreateDirectory(staging);
        string archive = Path.Combine(staging, "package.zip");
        using (Stream payload = Assembly.GetExecutingAssembly().GetManifestResourceStream("HarmoniPackage"))
        {
            if (payload == null)
                throw new InvalidDataException("The setup package is missing. Download the installer again.");
            using (FileStream output = File.Create(archive))
                payload.CopyTo(output);
        }
        ZipFile.ExtractToDirectory(archive, package);
    }

    private static Process StartSetup(string package, string action, string channel, string destination, bool localhostPorts = false)
    {
        string powershell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        string installer = Path.Combine(package, @"deploy\windows\installer\Install-Harmoni.ps1");
        if (!File.Exists(installer))
            throw new InvalidDataException("The setup script is missing. Download the installer again.");

        bool verifying = channel == null;
        var start = new ProcessStartInfo(powershell)
        {
            Arguments = "-NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File \"" + installer +
                        "\" -Bundled -InstallAction " + action + (verifying ? " -VerifyPackage" :
                        " -WizardPipe " + channel + " -Destination \"" + destination + "\"" +
                        (action == "Install" ? " -TunnelPorts " + (localhostPorts ? "Localhost" : "Standard") : "")),
            CreateNoWindow = true,
            UseShellExecute = false,
            RedirectStandardError = verifying,
            WorkingDirectory = package
        };
        // Let Windows PowerShell find its own built-in modules.
        start.EnvironmentVariables.Remove("PSModulePath");
        return Process.Start(start);
    }


    private sealed class SetupWizard : Harmoni.DisplayForm
    {
        private enum Page { Welcome, Options, Review, Working, Failed, Complete }
        private readonly string action;
        private readonly string staging;
        private readonly string initialFolder;
        private string program;
        private readonly TextBox folder = new TextBox();
        private readonly Button browse = new Button();
        private readonly Label folderHint = new Label();
        private readonly Label heading = new Label();
        private readonly Label body = new Label();
        private readonly Label step = new Label();
        private readonly Label status = new Label();
        private readonly CheckBox openPanel = new CheckBox();
        private readonly CheckBox localhostPorts = new CheckBox();
        private readonly LinkLabel guide = new LinkLabel();
        private readonly ProgressBar progress = new ProgressBar();
        private readonly Button back = new Button();
        private readonly Button next = new Button();
        private readonly Button cancel = new Button();
        private Page page;
        private string package;
        private bool done;
        private string failure;
        private bool retryFolder;
        public int ExitCode { get; private set; }

        private static bool UseLocalhostPorts(string config, bool installing)
        {
            // On upgrades, an existing config without the aliases is a saved opt-out.
            if (!File.Exists(config)) return installing;
            try { return File.ReadAllText(config).Contains("listen [::1]:80;"); }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }

        public SetupWizard(string action, string staging, Icon icon, Image artwork)
        {
            this.action = action;
            this.staging = staging;
            string defaultFolder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "GPBB Harmoni");
            initialFolder = Registry.GetValue(@"HKEY_LOCAL_MACHINE\SOFTWARE\GPBB Harmoni", "InstallLocation", null) as string ?? defaultFolder;
            program = initialFolder;
            SuspendLayout();
            Text = Title;
            Icon = icon;
            ShowInTaskbar = true;
            ShowIcon = true;
            StartPosition = FormStartPosition.CenterScreen;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            Font = Typeface("Segoe UI", 10);
            BackColor = Color.White;
            ForeColor = Color.FromArgb(35, 48, 68);
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(Pixels(624), Pixels(422));

            var banner = new Panel { BackColor = Color.FromArgb(32, 57, 83), ForeColor = Color.White };
            Add(this, banner, 0, 0, 624, 78);
            var mark = new PictureBox();
            mark.Paint += (s, e) =>
            {
                e.Graphics.InterpolationMode = InterpolationMode.HighQualityBicubic;
                e.Graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
                e.Graphics.DrawImage(artwork, mark.ClientRectangle);
            };
            Add(banner, mark, 24, 15, 48, 48);
            var name = new Label { Text = "GPBB Harmoni", Font = Typeface("Segoe UI Semibold", 16), TextAlign = ContentAlignment.MiddleLeft };
            Add(banner, name, 84, 14, 290, 50);
            step.ForeColor = Color.FromArgb(242, 224, 172);
            step.TextAlign = ContentAlignment.MiddleRight;
            Add(banner, step, 395, 17, 199, 44);

            heading.Font = Typeface("Segoe UI Semibold", 17);
            Add(this, heading, 28, 101, 568, 42);
            body.UseMnemonic = false;
            body.Font = Typeface("Segoe UI", 11);
            Add(this, body, 30, 155, 564, 123);
            folder.Text = program;
            folder.Font = InputFont(10);
            folder.AutoSize = false;
            folder.AccessibleName = "Installation folder";
            folder.ReadOnly = action != "Install";
            Add(this, folder, 32, 204, action == "Install" ? 445 : 560, 30);
            browse.Text = "&Browse...";
            browse.Click += ChooseFolder;
            Add(this, browse, 486, 199, 106, 34);
            folderHint.Text = action == "Install"
                ? @"Use a dedicated, protected folder on a local drive, such as D:\GPBB Harmoni."
                : "Repair uses the current folder. To move Harmoni, run Install.";
            Add(this, folderHint, 30, 240, 564, 36);
            localhostPorts.Text = "Support Cloudflare routes to localhost ports 80, 8080 and 8090";
            var config = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
                @"GPBB Harmoni\nginx\nginx.conf");
            localhostPorts.Checked = UseLocalhostPorts(config, action == "Install");
            Add(this, localhostPorts, 32, 278, 560, 31);
            openPanel.Text = "Open the Harmoni Control Panel when I finish";
            openPanel.Checked = true;
            Add(this, openPanel, 32, 310, 550, 32);
            guide.Text = "Open the Windows setup guide";
            guide.LinkClicked += (s, e) => OpenInstalled(@"help\windows-setup.html");
            Add(this, guide, 30, 249, 500, 29);
            status.UseMnemonic = false;
            status.AccessibleRole = AccessibleRole.StatusBar;
            Add(this, status, 30, 236, 564, 54);
            progress.Style = ProgressBarStyle.Marquee;
            progress.AccessibleName = "Setup progress";
            Add(this, progress, 32, 295, 560, 16);

            var footer = new Panel { BackColor = Color.FromArgb(244, 245, 247) };
            Add(this, footer, 0, 350, 624, 72);
            back.Text = "&Back";
            cancel.Text = "Cancel";
            next.BackColor = Color.FromArgb(41, 75, 115);
            next.ForeColor = Color.White;
            next.FlatStyle = FlatStyle.Flat;
            next.FlatAppearance.BorderSize = 0;
            Add(footer, back, 240, 17, 102, 37);
            Add(footer, next, 351, 17, 132, 37);
            Add(footer, cancel, 492, 17, 102, 37);
            back.Click += (s, e) => ShowPage((page == Page.Review || page == Page.Failed) && action != "Uninstall" ? Page.Options : Page.Welcome);
            next.Click += Advance;
            cancel.Click += (s, e) => Close();
            FormClosing += (s, e) => { if (page == Page.Working && e.CloseReason == CloseReason.UserClosing) e.Cancel = true; };
            ShowPage(Page.Welcome);
            LayoutScaleChanged += (sender, e) => ApplyPageLayout();
            ResumeLayout(true);
        }

        private void Add(Control parent, Control child, int x, int y, int width, int height)
        {
            child.SetBounds(Pixels(x), Pixels(y), Pixels(width), Pixels(height));
            parent.Controls.Add(child);
        }

        private void OpenInstalled(string relativePath)
        {
            try { Process.Start(Path.Combine(program, relativePath)); }
            catch (Exception error) { MessageBox.Show(this, error.Message, Title, MessageBoxButtons.OK, MessageBoxIcon.Warning); }
        }

        private void ChooseFolder(object sender, EventArgs args)
        {
            using (var picker = new FolderBrowserDialog())
            {
                picker.Description = "Choose the installation folder for GPBB Harmoni.";
                string typed = folder.Text.Trim();
                picker.SelectedPath = Directory.Exists(typed) ? typed : Path.GetDirectoryName(program);
                picker.ShowNewFolderButton = true;
                if (picker.ShowDialog(this) != DialogResult.OK) return;
                folder.Text = picker.SelectedPath;
            }
        }

        private bool ConfirmFolder()
        {
            try
            {
                string path = folder.Text.Trim().Replace('/', '\\').TrimEnd('\\');
                if (path.Length < 4 || path[1] != ':' || path[2] != '\\' ||
                    path.IndexOfAny(new[] { '"', '$', '%', '*', '?', ';' }) >= 0 ||
                    !String.Equals(path, Path.GetFullPath(path), StringComparison.OrdinalIgnoreCase) ||
                    new DriveInfo(path.Substring(0, 3)).DriveType != DriveType.Fixed)
                    throw new ArgumentException();
                program = folder.Text = path;
                return true;
            }
            catch (Exception)
            {
                MessageBox.Show(this, @"Choose a dedicated folder on a local drive, such as D:\GPBB Harmoni.",
                    Title, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                folder.Focus();
                return false;
            }
        }

        private void ApplyPageLayout()
        {
            body.Height = Pixels(page == Page.Options ? 47 : page == Page.Working ? 80 : page == Page.Complete ? 92 : 185);
            next.Left = Pixels(page == Page.Complete ? 462 : 351);
        }

        private void ShowPage(Page target)
        {
            page = target;
            bool removing = action == "Uninstall";
            bool working = page == Page.Working;
            bool finished = page == Page.Complete;
            back.Visible = page == Page.Options || page == Page.Review || (page == Page.Failed && action == "Install");
            cancel.Visible = !finished;
            cancel.Enabled = !working;
            cancel.Text = page == Page.Failed ? "Close" : "Cancel";
            next.Enabled = !working;
            next.Text = "&Next";
            guide.Visible = finished && !removing;
            folder.Visible = folderHint.Visible = page == Page.Options;
            browse.Visible = page == Page.Options && action == "Install";
            localhostPorts.Visible = page == Page.Options && action == "Install";
            openPanel.Visible = !removing && (page == Page.Options || finished);
            progress.Visible = working;
            status.Visible = working;
            ApplyPageLayout();
            switch (page)
            {
                case Page.Welcome:
                    step.Text = "Windows setup";
                    heading.Text = action + " GPBB Harmoni";
                    body.Text = removing
                        ? "Setup will remove the Harmoni programs and dedicated services from this PC.\r\n\r\nRecordings and preferences will be kept."
                        : "Set up the live translation tools for this Windows account.\r\n\r\nIf Harmoni is running, stop it and close the Control Panel before continuing. Setup keeps your recordings and preferences.";
                    break;
                case Page.Options:
                    step.Text = "Setup options";
                    heading.Text = "Set up this AV account";
                    body.Text = "Windows account    " + Environment.UserName + "\r\nInstallation folder";
                    break;
                case Page.Review:
                    step.Text = "Review";
                    heading.Text = "Ready to " + action.ToLowerInvariant();
                    body.Text = removing
                        ? "Remove the Harmoni programs from " + program + ", both services and both shortcuts?\r\n\r\nYour recordings and preferences will stay on this PC."
                        : action + " GPBB Harmoni in\r\n" + program + "\r\n\r\n" +
                          (String.Equals(program, initialFolder, StringComparison.OrdinalIgnoreCase)
                            ? "Setup will verify the files and configure services and shortcuts."
                            : "Services and shortcuts will use this folder. Any previous copy will stay on disk.") +
                          (localhostPorts.Checked ? "\r\nCloudflare localhost ports 80, 8080 and 8090 enabled."
                            : action == "Install" ? "\r\nDedicated tunnel ports only." : "") +
                          "\r\nWindows may ask for administrator approval.";
                    next.Text = action;
                    break;
                case Page.Working:
                    step.Text = "In progress";
                    heading.Text = (removing ? "Removing" : action == "Repair" ? "Repairing" : "Installing") + " GPBB Harmoni";
                    body.Text = "Please keep this window open while setup runs.";
                    status.Text = "Preparing setup...";
                    next.Text = action;
                    break;
                case Page.Failed:
                    step.Text = "Setup interrupted";
                    heading.Text = retryFolder ? "Choose a different folder" : "Setup could not finish";
                    body.Text = retryFolder
                        ? failure + "\r\n\r\n" + program + "\r\n\r\nSelect Retry to change the installation folder."
                        : failure;
                    next.Text = "&Retry";
                    break;
                case Page.Complete:
                    step.Text = "Complete";
                    heading.Text = removing ? "GPBB Harmoni was removed" : "GPBB Harmoni is ready";
                    body.Text = removing ? "Your recordings and preferences were kept."
                        : "Open the Control Panel to finish setting up your booth. You can also open it later from the Start menu.";
                    next.Text = "&Finish";
                    break;
            }
            AcceptButton = working ? null : next;
            CancelButton = working || finished ? null : cancel;
            if (!working) ActiveControl = removing && page == Page.Review ? cancel : next;
        }

        // Only Review and a non-folder Retry may launch the setup worker.
        private bool ReadyToRun()
        {
            switch (page)
            {
                case Page.Welcome: ShowPage(action == "Uninstall" ? Page.Review : Page.Options); return false;
                case Page.Options:
                    if (ConfirmFolder()) ShowPage(Page.Review);
                    return false;
                case Page.Complete:
                    if (action != "Uninstall" && openPanel.Checked) OpenInstalled(@"deploy\windows\launcher\Open-Harmoni.exe");
                    Close();
                    return false;
                case Page.Working: return false;
                case Page.Failed:
                    if (!retryFolder) return true;
                    ShowPage(Page.Options);
                    ActiveControl = folder;
                    folder.SelectAll();
                    return false;
                case Page.Review: return true;
                default: return false;
            }
        }

        private async void Advance(object sender, EventArgs e)
        {
            if (!ReadyToRun()) return;
            ShowPage(Page.Working);
            done = false;
            failure = null;
            retryFolder = false;
            ExitCode = 1;
            try
            {
                if (package == null)
                {
                    status.Text = "Unpacking the installation files...";
                    // A retry after an interrupted extraction needs an empty directory.
                    string target = Path.Combine(staging, Path.GetRandomFileName());
                    await Task.Run(() => ExtractPackage(staging, target));
                    package = target;
                }
                status.Text = "Starting setup...";
                string channel = Guid.NewGuid().ToString("N");
                using (var user = CreateChannel(channel + "-user"))
                using (var admin = CreateChannel(channel + "-admin"))
                {
                    var messages = Task.WhenAll(ReadProgress(user, true), ReadProgress(admin, false));
                    using (var worker = StartSetup(package, action, channel, program, localhostPorts.Checked))
                    {
                        await Task.Run(() => worker.WaitForExit());
                        // UAC cancellation leaves the admin channel unconnected.
                        await Task.WhenAny(messages, Task.Delay(1000));
                        if (worker.ExitCode != 0 || !done)
                            throw new InvalidOperationException(failure ?? "Setup did not complete (exit code " + worker.ExitCode + "). Check administrator approval and try again.");
                    }
                }
                ExitCode = 0;
                ShowPage(Page.Complete);
            }
            catch (Exception error)
            {
                failure = error.Message;
                ShowPage(Page.Failed);
            }
        }

        // Neither worker reads commands from the wizard. Only status and error
        // messages travel back, including when a maintainer authorizes setup.
        private static NamedPipeServerStream CreateChannel(string suffix)
        {
            var acl = new PipeSecurity();
            acl.AddAccessRule(new PipeAccessRule(new SecurityIdentifier("S-1-5-2"), PipeAccessRights.FullControl, AccessControlType.Deny));
            acl.AddAccessRule(new PipeAccessRule(WindowsIdentity.GetCurrent().User, PipeAccessRights.FullControl, AccessControlType.Allow));
            acl.AddAccessRule(new PipeAccessRule(new SecurityIdentifier("S-1-5-32-544"), PipeAccessRights.FullControl, AccessControlType.Allow));
            return new NamedPipeServerStream("GpbbHarmoniSetup-" + suffix, PipeDirection.In, 1,
                PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 4096, 4096, acl);
        }

        private void HandleProgress(string line, bool fromUser)
        {
            const string folderError = "FOLDER_ERROR ";
            if (line.StartsWith(folderError, StringComparison.Ordinal))
            {
                retryFolder = action == "Install";
                failure = line.Substring(folderError.Length);
            }
            else if (line.StartsWith("STEP ", StringComparison.Ordinal)) status.Text = line.Substring(5);
            else if (line.StartsWith("ERROR ", StringComparison.Ordinal) && !retryFolder) failure = line.Substring(6);
            else if (fromUser && line == "DONE") done = true;
        }

        private async Task ReadProgress(NamedPipeServerStream pipe, bool fromUser)
        {
            try
            {
                await pipe.WaitForConnectionAsync();
                using (var reader = new StreamReader(pipe, Encoding.UTF8))
                {
                    string line;
                    while ((line = await reader.ReadLineAsync()) != null)
                    {
                        HandleProgress(line, fromUser);
                    }
                }
            }
            catch (IOException) { }
            catch (ObjectDisposedException) { }
        }
    }
}
