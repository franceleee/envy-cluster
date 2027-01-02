// "cargo", in front of the real one, for the AIs that work on these PCs (Franz, 2027-01-02).
// What only gives an answer (test, check, clippy) goes to the Envy Pool, so the PC somebody sits at stays free.
// What makes a file that is needed here (build) runs here, but lets everything else go first.
// For people, the Autobuilder and the pool itself it does nothing at all: the real cargo gets exactly the same words.
// CARGO_HERE=1 switches it off. Whatever goes wrong in here: the real cargo does it.
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

static class Cargo {
    const int NotDone = 75;
    static readonly string Here = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
    static readonly string[] Answers = { "test", "t", "check", "c", "clippy" }, Compiles = { "build", "b", "test", "t", "check", "c", "clippy", "doc" };
    static readonly string[] Skip = { "target", ".git", "node_modules", ".godot" };

    static int Main(string[] args) {
        string words = Words(), real = Real();
        if (real == null) { Console.Error.WriteLine("cargo is not on this PC"); return 127; }
        bool gentle = false;
        try {
            if (Ai() && Var("CARGO_HERE") == "" && Var("CARGO") == "" && Var("POOL_HOME") == "") {
                string what = args.FirstOrDefault(a => !a.StartsWith("-")) ?? "";
                gentle = Compiles.Contains(what);
                if (Answers.Contains(what)) {
                    string why;
                    var order = Order(args, words, what, out why);
                    if (order != null) {
                        int code = Pool(order);
                        if (code != NotDone) return code;
                        why = "the Envy Pool could not do it";
                    }
                    Console.Error.WriteLine("[cargo runs on this PC: " + why + "]");
                }
            }
        } catch (Exception e) { Console.Error.WriteLine("[cargo runs on this PC: " + e.Message + "]"); }
        return Run(real, words, gentle, null);
    }

    static string Var(string name) { return Environment.GetEnvironmentVariable(name) ?? ""; }
    static bool Ai() { return new[] { "CLAUDECODE", "GEMINI_CLI", "CODEX_SANDBOX", "CODEX_THREAD_ID", "CURSOR_AGENT", "ANTIGRAVITY_AGENT", "AI_AGENT" }.Any(n => Var(n) != ""); }

    // Everything behind the name of the program, exactly as it was typed.
    static string Words() {
        string line = Environment.CommandLine;
        int i = 0; bool quoted = false;
        for (; i < line.Length && (quoted || !char.IsWhiteSpace(line[i])); i++) if (line[i] == '"') quoted = !quoted;
        return line.Substring(i).TrimStart();
    }

    static string Real() {
        var places = Var("PATH").Split(';').ToList();
        if (Var("CARGO_HOME") != "") places.Add(Path.Combine(Var("CARGO_HOME"), "bin"));
        foreach (string p in places) {
            try {
                string d = Path.GetFullPath(p.Trim().Trim('"')).TrimEnd('\\'), f = Path.Combine(d, "cargo.exe");
                if (p.Trim() != "" && !d.Equals(Here, StringComparison.OrdinalIgnoreCase) && File.Exists(f)) return f;
            } catch (Exception) { }
        }
        return null;
    }

    // What the pool needs to know, or null and why it has to stay here.
    static Dictionary<string, string> Order(string[] args, string words, string what, out string why) {
        var mine = args.TakeWhile(a => a != "--").ToArray();
        string bad = mine.FirstOrDefault(a => a == "--no-run" || a == "--fix" || a == "--help" || a == "-h" || a == "--target-dir" || a.StartsWith("--message-format") || a.StartsWith("+") || a.StartsWith("--config"));
        why = "of " + bad;
        if (bad != null) return null;
        why = "a folder of this PC is named in it";
        if (args.Any(a => Regex.IsMatch(a, @"(^|[=""'])([A-Za-z]:[\\/]|\\\\|/[a-z]/)"))) return null;
        string cwd = Directory.GetCurrentDirectory().TrimEnd('\\'), root = null;
        int m = Array.IndexOf(mine, "--manifest-path");
        string from = m >= 0 && m + 1 < mine.Length ? Path.GetDirectoryName(Path.GetFullPath(mine[m + 1])) : cwd;
        string repo = null;
        for (var d = new DirectoryInfo(from); d != null; d = d.Parent) {
            if (File.Exists(Path.Combine(d.FullName, "Cargo.toml"))) root = d.FullName;
            if (Directory.Exists(Path.Combine(d.FullName, ".git")) || File.Exists(Path.Combine(d.FullName, ".git"))) { repo = d.FullName; break; }
        }
        why = "there is no Cargo.toml here";
        if (root == null) return null;
        // A Tauri program: its pages lie beside src-tauri.
        string up = Path.GetDirectoryName(root);
        if (up != null && (File.Exists(Path.Combine(up, "package.json")) || Path.GetFileName(root) == "src-tauri")) root = up;
        if (!Inside(cwd, root)) { root = cwd; if (!Inside(from, root)) { why = "the program is in another folder"; return null; } }
        var env = new List<string>();
        foreach (string n in Settings(root)) {
            string v = Var(n);
            why = n + " is set";
            if (Regex.IsMatch(n, "KEY|TOKEN|SECRET|PASSW", RegexOptions.IgnoreCase) || Regex.IsMatch(v, @"(^|[;=\s""'])([A-Za-z]:[\\/]|/)")) return null;
            env.Add(n + "=" + v);
        }
        why = null;
        return new Dictionary<string, string> {
            { "POOL_CARGO_ROOT", root }, { "POOL_CARGO_NAME", "cargo-" + what }, { "POOL_CARGO_LIKE", Like(root, repo) },
            { "POOL_CARGO", Convert.ToBase64String(Encoding.UTF8.GetBytes(string.Join("\n", new[] { cwd.Substring(root.Length).TrimStart('\\'), words }.Concat(env)))) } };
    }
    static bool Inside(string path, string dir) { return (path + "\\").StartsWith(dir + "\\", StringComparison.OrdinalIgnoreCase); }

    // Every clone of a repository uses the same compiled files, so a new clone does not start from nothing.
    static string Like(string root, string repo) {
        if (repo == null) return root;
        string git = Path.Combine(repo, ".git");
        if (File.Exists(git)) git = Path.Combine(Path.GetFullPath(Path.Combine(repo, File.ReadAllText(git).Replace("gitdir:", "").Trim())), "..", "..");
        string file = Path.Combine(git, "config");
        var url = File.Exists(file) ? Regex.Match(File.ReadAllText(file), @"url\s*=\s*(\S+)") : Match.Empty;
        return url.Success ? Regex.Replace(Regex.Replace(url.Groups[1].Value, @"^\w+://([^/@]*@)?", ""), @"\.git$", "").ToLowerInvariant() + root.Substring(repo.Length) : root;
    }

    // Settings that somebody gave for this one time, and that Rust or this program reads.
    static IEnumerable<string> Settings(string root) {
        var usual = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "PATH", "TEMP", "TMP", "HOME", "USERPROFILE", "USERNAME", "APPDATA", "LOCALAPPDATA", "COMPUTERNAME", "SYSTEMROOT", "CARGO_HOME", "CARGO_TARGET_DIR", "OS", "PWD", "TERM", "SHELL", "LANG", "EDITOR", "PROGRAMFILES", "PROGRAMDATA" };
        foreach (var t in new[] { EnvironmentVariableTarget.User, EnvironmentVariableTarget.Machine })
            foreach (DictionaryEntry e in Environment.GetEnvironmentVariables(t))
                if (Var((string)e.Key) == (string)e.Value) usual.Add((string)e.Key);
        var given = new List<string>();
        foreach (DictionaryEntry e in Environment.GetEnvironmentVariables()) if (!usual.Contains((string)e.Key) && (string)e.Value != "") given.Add((string)e.Key);
        var rust = given.Where(n => (n.StartsWith("RUST") && !n.StartsWith("RUSTUP")) || n.StartsWith("CARGO_")).ToList();
        var rest = new HashSet<string>(given.Except(rust));
        if (rest.Count > 0) foreach (string f in Sources(root)) foreach (Match x in Regex.Matches(File.ReadAllText(f), "\"([A-Za-z_][A-Za-z0-9_]{2,60})\"")) if (rest.Remove(x.Groups[1].Value)) rust.Add(x.Groups[1].Value);
        return rust;
    }
    static IEnumerable<string> Sources(string dir) {
        foreach (string f in Directory.GetFiles(dir, "*.rs")) yield return f;
        foreach (string d in Directory.GetDirectories(dir)) if (!Skip.Contains(Path.GetFileName(d))) foreach (string f in Sources(d)) yield return f;
    }

    static int Pool(Dictionary<string, string> order) {
        string pool = Path.Combine(Path.GetDirectoryName(Here), "pool.ps1");
        if (!File.Exists(pool) || File.Exists(Path.Combine(Path.GetDirectoryName(Here), "data", "stopped"))) return NotDone;
        string shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        return Run(shell, "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + pool + "\" cargo", false, order);
    }

    static int Run(string program, string words, bool gentle, Dictionary<string, string> more) {
        var how = new ProcessStartInfo(program, words) { UseShellExecute = false };
        if (more != null) { foreach (var x in more) how.EnvironmentVariables[x.Key] = x.Value; how.EnvironmentVariables.Remove("PSModulePath"); }
        Console.CancelKeyPress += (s, e) => { e.Cancel = true; };  // the program itself decides what Ctrl+C means
        // What it starts gets the same priority.
        if (gentle) Process.GetCurrentProcess().PriorityClass = ProcessPriorityClass.BelowNormal;
        Bind();
        using (var p = Process.Start(how)) { p.WaitForExit(); Limit(0x800); return p.ExitCode; }  // what it left running on purpose may stay
    }

    // When this program is stopped, what it started stops too, as if it had not been in between.
    static void Bind() {
        job = CreateJobObject(IntPtr.Zero, null);
        if (Limit(0x2000 | 0x800)) AssignProcessToJobObject(job, Process.GetCurrentProcess().Handle);  // ends with the last handle, and who asks may leave
    }
    static IntPtr job;
    static bool Limit(int flags) {
        int size = IntPtr.Size == 8 ? 144 : 112;
        IntPtr info = Marshal.AllocHGlobal(size);
        for (int i = 0; i < size; i++) Marshal.WriteByte(info, i, 0);
        Marshal.WriteInt32(info, 16, flags);
        return SetInformationJobObject(job, 9, info, (uint)size);
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObject(IntPtr a, string name);
    [DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr job, int kind, IntPtr info, uint size);
    [DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
}
