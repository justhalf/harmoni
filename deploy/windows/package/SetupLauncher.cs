using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Runtime.ExceptionServices;
using System.Threading.Tasks;
using System.Windows.Forms;

[assembly: AssemblyTitle("GPBB Harmoni Setup")]
[assembly: AssemblyProduct("GPBB Harmoni")]

internal static class SetupLauncher
{
    private const string Title = "GPBB Harmoni Setup";

    [STAThread]
    private static int Main(string[] args)
    {
        bool verifying = args.Length == 1 && args[0].Equals("-VerifyPackage", StringComparison.OrdinalIgnoreCase);
        string staging = Path.Combine(Path.GetTempPath(), "harmoni-" + Path.GetRandomFileName());
        try
        {
            string action = verifying ? "Install" : InstallAction(args);
            string package = Path.Combine(staging, "pkg");
            Action extract = () => ExtractPackage(staging, package);
            if (verifying)
            {
                extract();
            }
            else
            {
                Application.EnableVisualStyles();
                ShowPreparation(extract);
            }
            return RunSetup(package, action, verifying);
        }
        catch (Exception error)
        {
            if (verifying)
                Console.Error.WriteLine(error);
            else
                MessageBox.Show(error.Message, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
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

    private static int RunSetup(string package, string action, bool verifying)
    {
        string powershell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        string installer = Path.Combine(package, @"deploy\windows\installer\Install-Harmoni.ps1");
        if (!File.Exists(installer))
            throw new InvalidDataException("The setup script is missing. Download the installer again.");

        var start = new ProcessStartInfo(powershell)
        {
            Arguments = "-NoProfile -STA -ExecutionPolicy Bypass -File \"" + installer +
                        "\" -Bundled -InstallAction " + action + (verifying ? " -VerifyPackage" : ""),
            CreateNoWindow = true,
            UseShellExecute = false,
            RedirectStandardError = verifying,
            WorkingDirectory = package
        };
        // Let Windows PowerShell find its own built-in modules.
        start.EnvironmentVariables.Remove("PSModulePath");
        using (Process setup = Process.Start(start))
        {
            if (verifying)
                Console.Error.Write(setup.StandardError.ReadToEnd());
            setup.WaitForExit();
            return setup.ExitCode;
        }
    }

    private static void ShowPreparation(Action extract)
    {
        using (var progress = new Form())
        {
            progress.Text = Title;
            progress.ClientSize = new Size(350, 78);
            progress.AutoScaleMode = AutoScaleMode.Font;
            progress.StartPosition = FormStartPosition.CenterScreen;
            progress.FormBorderStyle = FormBorderStyle.FixedDialog;
            progress.ControlBox = false;
            progress.Controls.Add(new Label
            {
                Text = "Preparing setup...",
                AutoSize = true,
                Location = new Point(16, 13)
            });
            progress.Controls.Add(new ProgressBar
            {
                Style = ProgressBarStyle.Marquee,
                Bounds = new Rectangle(16, 39, 318, 18)
            });

            Exception failure = null;
            progress.Shown += async (sender, args) =>
            {
                try { await Task.Run(extract); }
                catch (Exception error) { failure = error; }
                finally { progress.Close(); }
            };
            progress.ShowDialog();
            if (failure != null)
                ExceptionDispatchInfo.Capture(failure).Throw();
        }
    }
}
