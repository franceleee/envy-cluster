// Notes what an ssh/scp/sftp connection is for, one line per use.
// ssh starts it through a "Match ... exec" line in the ssh config, before it connects.
//
// The command itself is never written down, because it can hold passwords or keys. It is only
// looked at in memory to pick a label (build, test, sync, ...).
// Whatever goes wrong here is ignored on purpose: tracking must never get in the way of ssh.
//
// uses\DATE.tsv:    time (UTC) | process id | tool | started by | script | project | kind | Claude session
//
// Then it starts a second copy of itself that waits for the connection to end and measures it:
// results\DATE.tsv: time and process id from above | end time (UTC) | exit code | bytes sent | bytes received
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

static class SshUseLog
{
    [StructLayout(LayoutKind.Sequential)]
    struct BasicInfo { public IntPtr Exit, Peb, Affinity, Priority, Id, Parent; }
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr p, int what, ref BasicInfo info, int size, out int used);
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr p, int what, IntPtr buffer, int size, out int used);
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(int access, bool inherit, int id);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern bool GetProcessTimes(IntPtr p, out long made, out long ended, out long kernel, out long user);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool QueryFullProcessImageName(IntPtr p, int flags, StringBuilder name, ref int size);

    [StructLayout(LayoutKind.Sequential)]
    struct Io { public ulong ReadOps, WriteOps, OtherOps, Read, Written, Other; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct StartInfo
    {
        public int Size; public string R1, Desktop, Title; public int X, Y, W, H, CharsX, CharsY, Fill, Flags;
        public short Show, R2; public IntPtr R3, In, Out, Err;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Started { public IntPtr Process, Thread; public int Id, ThreadId; }
    [DllImport("kernel32.dll")] static extern bool GetProcessIoCounters(IntPtr p, out Io io);
    [DllImport("kernel32.dll")] static extern bool GetExitCodeProcess(IntPtr p, out int code);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcess(string app, StringBuilder line, IntPtr a, IntPtr b, bool inherit, int flags, IntPtr env, string dir, ref StartInfo si, out Started p);

    class Proc { public int Id; public string Name = ""; public string Line = ""; public long Made; public int Parent; }

    static Proc Look(int id)
    {
        IntPtr h = OpenProcess(0x1000, false, id); // limited query, needs no admin rights
        if (h == IntPtr.Zero) return null;
        try
        {
            var r = new Proc { Id = id };
            var b = new BasicInfo(); int used; long x, y, z;
            if (NtQueryInformationProcess(h, 0, ref b, Marshal.SizeOf(b), out used) == 0) r.Parent = b.Parent.ToInt32();
            GetProcessTimes(h, out r.Made, out x, out y, out z);
            var name = new StringBuilder(1024); int n = name.Capacity;
            if (QueryFullProcessImageName(h, 0, name, ref n)) r.Name = Path.GetFileNameWithoutExtension(name.ToString()).ToLowerInvariant();
            IntPtr buf = Marshal.AllocHGlobal(70000);
            try
            {
                if (NtQueryInformationProcess(h, 60, buf, 70000, out used) == 0)
                    r.Line = Marshal.PtrToStringUni(Marshal.ReadIntPtr(buf, IntPtr.Size), (ushort)Marshal.ReadInt16(buf) / 2) ?? "";
            }
            finally { Marshal.FreeHGlobal(buf); }
            return r;
        }
        finally { CloseHandle(h); }
    }

    // Parents, nearest first. A parent younger than its child is a reused id, so the walk stops there.
    static List<Proc> Parents()
    {
        var list = new List<Proc>();
        var p = Look(System.Diagnostics.Process.GetCurrentProcess().Id);
        while (p != null && p.Parent > 4 && list.Count < 25)
        {
            var up = Look(p.Parent);
            if (up == null || up.Made > p.Made) break;
            list.Add(up); p = up;
        }
        return list;
    }

    // Opens up the base64 commands that PowerShell takes with -EncodedCommand.
    static string Decode(string line)
    {
        return Regex.Replace(line, @"-e(?:nc|ncodedcommand)?\s+([A-Za-z0-9+/=]{16,})", m =>
        {
            try { return Encoding.Unicode.GetString(Convert.FromBase64String(m.Groups[1].Value)); } catch { return ""; }
        }, RegexOptions.IgnoreCase);
    }

    static bool Has(string text, string pattern) { return Regex.IsMatch(text, pattern, RegexOptions.IgnoreCase); }

    static string Kind(string tool, string command, string script)
    {
        if (Has(script, @"^catch_art\.ps1$")) return "art catcher";
        if (Has(script, @"^collect\.py$") || Has(command, "ssh-usage")) return "usage tracker";
        if (Has(script, @"^track\.py$")) return "species tracker";
        if (tool != "ssh") return "file copy";
        if (Has(command, @"\bcargo(\.exe)?""?\s+(test|nextest)|verify_demo|\bpytest\b|\b(npm|pnpm) (run )?test")) return "test";
        if (Has(command, @"\bcargo(\.exe)?""?\s+(build|check|clippy|run)|\b(npm|pnpm) run build")) return "build";
        if (Has(command, @"shots\.(gd|ps1)|--render|\bblender\b.*\s-b\b")) return "render";
        if (Has(command, @"\bgodot")) return "godot";
        if (Has(command, @"\btar(\.exe)?\b|\brobocopy\b|sftp-server|\bscp\b")) return "sync";
        if (Has(command, @"worker-env\.json|New-Item -ItemType Directory") && command.Length < 900) return "sync";
        if (Has(command, @"Win32_Battery|Win32_OperatingSystem|\bhostname\b")) return "status check";
        return "other";
    }

    static string StartedBy(List<Proc> up)
    {
        foreach (var p in up)
        {
            if (Has(p.Name, "antigravity|gemini") || Has(p.Line, @"\\antigravity")) return "Antigravity";
            if (Has(p.Name, "^t3")) return "T3 Code";
            if (Has(p.Name, "^claude")) return "Claude";
            if (Has(p.Name, "^codex")) return "Codex";
            if (Has(p.Name, "^code$")) return "VS Code";
            if (Has(p.Name, "windowsterminal|openconsole")) return "Terminal";
            if (Has(p.Name, "^sshd")) return "SSH from the other PC";
            if (p.Name == "svchost") return "Scheduled task";
        }
        return "Windows";
    }

    // The words ssh was given after its options and the host name. Empty means someone just logged in.
    static bool HasCommand(string line)
    {
        var words = new List<string>();
        foreach (Match m in Regex.Matches(line, @"(?:""(?:\\.|[^""])*""|\S)+")) words.Add(m.Value);
        int i = 1;
        while (i < words.Count && words[i].StartsWith("-"))
            i += Regex.IsMatch(words[i], "^-[0-9A-Za-z]*[BbcDEeFIiJLlmOoPpRSWw]$") ? 2 : 1;
        return i + 1 < words.Count;
    }

    static string Clean(string s) { return Regex.Replace(s, @"[\t\r\n]", " "); }

    static void Run()
    {
        var up = Parents();
        int at = up.FindIndex(p => p.Name == "ssh");
        if (at < 0) return;
        var ssh = up[at];
        if (Regex.IsMatch(ssh.Line, @"^(""[^""]*""|\S+)\s+(-\S+\s+)*-G\b")) return; // only prints settings
        string tool = "ssh";
        var whole = ssh; // the process whose exit code counts
        if (at + 1 < up.Count && (up[at + 1].Name == "scp" || up[at + 1].Name == "sftp")) { whole = up[++at]; tool = whole.Name; }
        else if (Regex.IsMatch(ssh.Line, @"\s-s\s.*\ssftp""?\s*$")) { tool = "scp"; whole = CopyBehind(ssh) ?? ssh; }
        var callers = up.GetRange(at + 1, up.Count - at - 1);

        string command = Decode(tool == "ssh" ? ssh.Line : ssh.Line + " " + whole.Line);
        string script = "";
        foreach (var p in callers)
        {
            var m = Regex.Match(p.Line, @"(?:-File\s+|python\w*(?:\.exe)?""?\s+(?:-\w\s+)*)""?(?:[^""\r\n]*?[\\/])?([\w.-]+\.(?:ps1|py))\b", RegexOptions.IgnoreCase);
            if (m.Success) { script = m.Groups[1].Value; break; }
        }

        // The Envy Pool tunnel and the start of the pool on the worker. It stays open for hours, so it is no measure of work.
        string kind = Has(ssh.Line, @"-L\s+127\.0\.0\.1:4770\d:|/tn\b.*Envy Pool") ? "pool link" : tool == "ssh" && !HasCommand(ssh.Line) ? "interactive" : Kind(tool, command, script);

        // Project: the command first, then the callers, then the folder it was run from.
        var places = new List<string> { command };
        foreach (var p in callers) places.Add(p.Line);
        places.Add(Environment.CurrentDirectory);
        string project = "";
        foreach (var s in places)
        {
            var m = Regex.Match(s, @"\bdev[\\/]+(?:ai_clones|programs|worker[\\/]+repos)[\\/]+([\w.-]+)", RegexOptions.IgnoreCase);
            if (m.Success && !Has(m.Groups[1].Value, @"\.(exe|ps1|py)$")) { project = m.Groups[1].Value; break; }
        }

        // Claude names its session to the commands it runs. It lets the collector look up the tokens.
        string session = Environment.GetEnvironmentVariable("CLAUDE_CODE_SESSION_ID") ?? "";
        if (!Regex.IsMatch(session, "^[0-9a-fA-F-]{8,64}$")) session = "";

        string now = Now();
        Append("uses", new[] { now, ssh.Id.ToString(), tool, StartedBy(callers), Clean(script), Clean(project), kind, session });
        if (kind != "art catcher" && kind != "usage tracker")
            Launch(string.Join(" ", new[] { "--watch", now, ssh.Id.ToString(), ssh.Made.ToString(), whole.Id.ToString(), whole.Made.ToString() }));
    }

    // In Git Bash the link from ssh back to scp is lost. So take the scp or sftp that started just before,
    // but only if there is exactly one: with several copies at once it could be the wrong one.
    static Proc CopyBehind(Proc ssh)
    {
        Proc found = null;
        foreach (var name in new[] { "scp", "sftp" })
            foreach (var p in System.Diagnostics.Process.GetProcessesByName(name))
            {
                var c = Look(p.Id);
                if (c == null || c.Made > ssh.Made || ssh.Made - c.Made > 100000000) continue; // 10 seconds
                if (found != null) return null;
                found = c;
            }
        return found;
    }

    static string Now() { return DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ss.fffZ"); }

    static void Append(string folder, string[] parts)
    {
        string dir = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, folder);
        Directory.CreateDirectory(dir);
        byte[] bytes = Encoding.UTF8.GetBytes(string.Join("\t", parts) + "\n");
        string file = Path.Combine(dir, DateTime.UtcNow.ToString("yyyy-MM-dd") + ".tsv");
        for (int i = 0; i < 20; i++)
        {
            try { using (var f = new FileStream(file, FileMode.Append, FileAccess.Write, FileShare.Read)) f.Write(bytes, 0, bytes.Length); return; }
            catch (IOException) { Thread.Sleep(15); }
        }
    }

    // Starts the second copy with no window and, importantly, without passing on ssh's open pipes:
    // whoever reads ssh's output would otherwise wait for this process too.
    static void Launch(string arguments)
    {
        string me = System.Reflection.Assembly.GetExecutingAssembly().Location;
        foreach (int flags in new[] { 0x08000000 | 0x01000000, 0x08000000 }) // no window, first try to leave the caller's job
        {
            var si = new StartInfo(); si.Size = Marshal.SizeOf(si);
            Started p;
            if (!CreateProcess(me, new StringBuilder("\"" + me + "\" " + arguments), IntPtr.Zero, IntPtr.Zero, false, flags, IntPtr.Zero, Path.GetDirectoryName(me), ref si, out p)) continue;
            CloseHandle(p.Thread); CloseHandle(p.Process);
            return;
        }
    }

    static IntPtr Hold(string id, string made)
    {
        IntPtr h = OpenProcess(0x1000 | 0x100000, false, int.Parse(id)); // limited query, and wait
        long m, x, y, z;
        if (h != IntPtr.Zero && GetProcessTimes(h, out m, out x, out y, out z) && m.ToString() == made) return h;
        throw new InvalidOperationException(); // already gone
    }

    // Programs that belong to Git Bash have its library next to them.
    static bool FromGitBash(IntPtr process)
    {
        var name = new StringBuilder(1024); int n = name.Capacity;
        if (!QueryFullProcessImageName(process, 0, name, ref n)) return false;
        string dir = Path.GetDirectoryName(name.ToString());
        return File.Exists(Path.Combine(dir, "msys-2.0.dll")) || File.Exists(Path.Combine(dir, "cygwin1.dll"));
    }

    // They end with "code * 256", or with the number of the signal that stopped them.
    // Turned into what the shell itself would say: the code, or 128 + the signal.
    static int Translate(int code)
    {
        if (code < 0 || code > 0xFFFF) return code;
        return (code & 0x7F) != 0 ? 128 + (code & 0x7F) : code >> 8;
    }

    static void Watch(string[] a)
    {
        IntPtr ssh = Hold(a[2], a[3]), whole = a[4] == a[2] ? ssh : Hold(a[4], a[5]);
        bool gitBash = FromGitBash(whole); // only known while it still runs
        WaitForSingleObject(ssh, 0xFFFFFFFF);
        string ended = Now();
        Io io; int code;
        GetProcessIoCounters(ssh, out io); // still readable after the end, as long as it is held open
        WaitForSingleObject(whole, 10000);
        GetExitCodeProcess(whole, out code);
        if (gitBash) code = Translate(code);
        // ssh reads what it sends and writes what it received
        Append("results", new[] { a[1], a[2], ended, code.ToString(), io.Read.ToString(), io.Written.ToString() });
    }

    static int Main(string[] a)
    {
        try { if (a.Length == 6 && a[0] == "--watch") Watch(a); else Run(); } catch { }
        return 0;
    }
}
