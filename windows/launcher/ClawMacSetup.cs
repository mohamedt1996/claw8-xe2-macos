// ClawMacSetup.exe: unpacks its embedded payload (windows/*.ps1, wujie-lnl/, a private Python) to
// %USERPROFILE%\ClawMac\app\<build> and runs windows\ClawMacSetup.ps1 with Windows PowerShell. Built by CI
// (.github/workflows/wujie-lnl.yml) with the .NET Framework 4 compiler; the manifest asks for administrator rights.
using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;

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
                Console.WriteLine("Unpacking to " + dir);
                if (Directory.Exists(dir)) Directory.Delete(dir, true);
                using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("payload.zip"))
                using (ZipArchive z = new ZipArchive(s, ZipArchiveMode.Read))
                    z.ExtractToDirectory(dir);
                File.WriteAllText(ok, build);
            }
            if (args.Length > 0 && args[0] == "--unpack-only") { Console.WriteLine(dir); return 0; }   // CI
            string ps = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            string script = Path.Combine(dir, @"windows\ClawMacSetup.ps1");
            ProcessStartInfo psi = new ProcessStartInfo(ps, "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\"");
            psi.UseShellExecute = false;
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
            Console.ForegroundColor = ConsoleColor.Red;
            Console.WriteLine("ClawMacSetup: " + e.Message);
            Console.ResetColor();
            Console.WriteLine("\nPress Enter to close.");
            Console.ReadLine();
        }
        return code;
    }
}
