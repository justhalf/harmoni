using System;
using System.Diagnostics;
using System.IO;
using Microsoft.Win32;

internal static class RemovalLauncher
{
    const string Key = @"HKEY_LOCAL_MACHINE\SOFTWARE\GPBB Harmoni";

    public static bool Pending { get { return Registry.GetValue(Key, "RemovalPending", null) != null; } }

    public static bool Installed
    {
        get
        {
            Guid id;
            return Guid.TryParseExact(Registry.GetValue(Key, "InstallationId", null) as string, "N", out id);
        }
    }

    public static void Open(string launcherDirectory)
    {
        Guid id;
        if (!Guid.TryParseExact(Registry.GetValue(Key, "InstallationId", null) as string, "N", out id))
            throw new InvalidOperationException("There is no registered Harmoni installation to remove.");
        string program = Registry.GetValue(Key, "InstallLocation", null) as string;
        if (launcherDirectory != null && (String.IsNullOrEmpty(program) ||
            !String.Equals(Path.GetFullPath(launcherDirectory).TrimEnd('\\'),
                Path.Combine(program, @"deploy\windows\launcher"), StringComparison.OrdinalIgnoreCase)))
            throw new InvalidOperationException("Use Installed apps to open the current copy of GPBB Harmoni.");

        string worker = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
            "GPBB Harmoni Recovery", id.ToString("N"), @"deploy\windows\installer\Uninstall-Harmoni.ps1");
        if (!File.Exists(worker))
            throw new FileNotFoundException("The removal files are missing. Repair Harmoni with the verified installer.");
        string shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        var start = new ProcessStartInfo(shell)
        {
            Arguments = "-NoProfile -STA -ExecutionPolicy RemoteSigned -File \"" + worker + "\"",
            CreateNoWindow = true, UseShellExecute = false, WorkingDirectory = Environment.SystemDirectory
        };
        start.EnvironmentVariables.Remove("PSModulePath");
        using (Process child = Process.Start(start)) { }
    }
}
