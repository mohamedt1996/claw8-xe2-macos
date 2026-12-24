// ClawMacSetup.exe: unpacks its embedded payload (windows/*.ps1, wujie-lnl/, a private Python) to
// %USERPROFILE%\ClawMac\app\<build> and runs windows\ClawMacGui.ps1 (the window) with Windows PowerShell, or
// windows\ClawMacSetup.ps1 (the text menu) with --console. Built by CI (.github/workflows/wujie-lnl.yml) with the
// .NET Framework 4 compiler as a Windows (not console) app; the manifest asks for administrator rights.
using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Windows.Forms;

static class ClawMacSetup
{
    static string Resource(string name)
    {
        using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream(name))
        using (StreamReader r = new StreamReader(s)) return r.ReadToEnd().Trim();
    }

    static int Main(string[] args)
    {
        int code = 1;
        try
        {
            string build = Resource("build.txt");
            string dir = Path.Combine(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "ClawMac"),
                                      Path.Combine("app", build));
            string ok = Path.Combine(dir, ".unpacked");
            if (!File.Exists(ok))
            {
                if (Directory.Exists(dir)) Directory.Delete(dir, true);
                using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("payload.zip"))
                using (ZipArchive z = new ZipArchive(s, ZipArchiveMode.Read))
                    z.ExtractToDirectory(dir);
                File.WriteAllText(ok, build);
            }
            if (args.Length > 1 && args[0] == "--unpack-only") { File.WriteAllText(args[1], dir); return 0; }   // CI
            string ps = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            bool console = args.Length > 0 && args[0] == "--console";
            string script = Path.Combine(dir, console ? @"windows\ClawMacSetup.ps1" : @"windows\ClawMacGui.ps1");
            ProcessStartInfo psi = new ProcessStartInfo(ps, "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\"");
            psi.UseShellExecute = false;
            psi.CreateNoWindow = !console;          // the window is WinForms; the text menu gets its own console
            psi.WorkingDirectory = dir;
            psi.EnvironmentVariables["CLAWMAC_PYTHON"] = Path.Combine(dir, @"python\python.exe");
            psi.EnvironmentVariables["CLAWMAC_BUILD"] = build;
            using (Process p = Process.Start(psi))
            {
                p.WaitForExit();
                code = p.ExitCode;
            }
        }
        catch (Exception e)
        {
            MessageBox.Show("ClawMacSetup could not start:\n\n" + e.Message, "ClawMacSetup", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
        return code;
    }
}
