using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;

internal static class ControlPanelLauncher
{
    private const string Title = "GPBB Harmoni Control Panel";
    private const int ShowWithoutChangingSize = 5;
    private const int RestoreMinimizedWindow = 9;
    private const int StartupErrorWaitMilliseconds = 1500;

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindow(string windowClass, string title);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr window);

    [DllImport("user32.dll")]
    private static extern bool ShowWindowAsync(IntPtr window, int command);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr window);

    [DllImport("user32.dll")]
    private static extern bool AllowSetForegroundWindow(int processId);

    [STAThread]
    private static int Main(string[] args)
    {
        try
        {
            IntPtr existingWindow = FindWindow(null, Title);
            if (existingWindow != IntPtr.Zero)
            {
                // Use the foreground permission from the shortcut click before handing off to the controller.
                ShowWindowAsync(existingWindow, IsIconic(existingWindow) ? RestoreMinimizedWindow : ShowWithoutChangingSize);
                SetForegroundWindow(existingWindow);
            }

            string directory = AppDomain.CurrentDomain.BaseDirectory;
            string script = Path.Combine(directory, "ControlPanel.ps1");
            string shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            bool startHosting = args.Length == 1 && args[0].Equals("-StartHosting", StringComparison.OrdinalIgnoreCase);
            var start = new ProcessStartInfo(shell)
            {
                Arguments = "-NoProfile -STA -ExecutionPolicy RemoteSigned -File \"" + script + "\"" +
                            (startHosting ? " -StartHosting" : ""),
                CreateNoWindow = true,
                UseShellExecute = false,
                WorkingDirectory = directory
            };
            start.EnvironmentVariables.Remove("PSModulePath");

            using (Process panel = Process.Start(start))
            {
                AllowSetForegroundWindow(panel.Id);
                // Leave the panel running without keeping the launcher open during repairs.
                if (!panel.WaitForExit(StartupErrorWaitMilliseconds) || panel.ExitCode == 0)
                    return 0;

                MessageBox.Show("The Harmoni Control Panel did not open.", Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
                return panel.ExitCode;
            }
        }
        catch (Exception error)
        {
            MessageBox.Show(error.Message, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }
}
