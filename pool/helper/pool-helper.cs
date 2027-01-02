// The Windows side of Envy Pool. Built with the compiler that comes with Windows, like ssh-use-log.cs.
//
//   pool-helper run -- PROGRAM ARGS...   runs a job and everything it starts, on a desktop nobody sees
//       writes  O text   a line the job printed
//               X code   the job ended
//       reads   pause | resume | kill    when stdin closes the job is killed, so a crash leaves nothing behind
//   pool-helper load                     writes one line every 2 seconds: how busy this PC is, without the pool's own jobs
//   pool-helper sheet OUT CELL COLUMNS PICTURE...   puts pictures of CELL x CELL together in one, a picture can also be a column of them
//   pool-helper start LOG PROGRAM ARGS...  starts a program without a window, output to LOG, and leaves
//   pool-helper open URL TASK            shows the dashboard, and first starts the pool if it is not running
//
// The same source is also built as pool-start.exe, which has no console window. Shortcut and scheduled task use that one.

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

static class PoolHelper
{
    static readonly object Gate = new object();

    static int Main(string[] a)
    {
        try
        {
            string mode = a.Length > 0 ? a[0] : "";
            if (mode == "run" && a.Length > 2 && a[1] == "--") return Run(Rest(a, 2));
            if (mode == "load") return Load();
            if (mode == "sheet" && a.Length > 4) return Sheet(a[1], int.Parse(a[2]), int.Parse(a[3]), Rest(a, 4));
            if (mode == "start" && a.Length > 2) return Start(a[1], Rest(a, 2));
            if (mode == "open" && a.Length == 3) return Open(a[1], a[2]);
            Console.Error.WriteLine("usage: pool-helper run|load|sheet|start|open");
            return 2;
        }
        catch (Exception e)
        {
            Console.Error.WriteLine("pool-helper: " + e.Message);
            if (a.Length > 0 && a[0] == "run") { Say("O pool-helper: " + e.Message); Say("X 9001"); }
            return 1;
        }
    }

    static string[] Rest(string[] a, int from) { var r = new string[a.Length - from]; Array.Copy(a, from, r, 0, r.Length); return r; }

    static Stream stdout;
    static void Say(string line)
    {
        lock (Gate)
        {
            if (stdout == null) stdout = Console.OpenStandardOutput();
            byte[] b = Encoding.UTF8.GetBytes(line + "\n");
            try { stdout.Write(b, 0, b.Length); stdout.Flush(); }
            catch (IOException) { Environment.Exit(3); }  // nobody is listening any more
        }
    }

    // ---- run ----------------------------------------------------------------------------------------------

    static int Run(string[] command)
    {
        IntPtr job = CreateJobObject(IntPtr.Zero, JobName(Process.GetCurrentProcess().Id));
        if (job == IntPtr.Zero) throw new Win32Exception();
        var limit = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        limit.Basic.LimitFlags = 0x2000 | 0x20;           // kill everything when this helper ends; fixed priority
        limit.Basic.PriorityClass = 0x4000;               // below normal: whoever uses the PC goes first
        if (!SetInformationJobObject(job, 9, ref limit, Marshal.SizeOf(limit))) throw new Win32Exception();

        // Windows opened by a job go to a desktop of their own, so they never cover the screen or take the keyboard.
        const string desktop = "EnvyPool";
        IntPtr hidden = IntPtr.Zero;
        int refused = 0;
        // It can be refused for a moment, while the last job before this one is just leaving it.
        for (int i = 0; i < 50 && hidden == IntPtr.Zero; i++)
        {
            if (i > 0) Thread.Sleep(100);
            hidden = CreateDesktop(desktop, null, IntPtr.Zero, 0, 0x10000000, IntPtr.Zero);
            if (hidden == IntPtr.Zero) refused = Marshal.GetLastWin32Error();
        }
        // Never on the screen of whoever sits there.
        if (hidden == IntPtr.Zero) { Say("O not started: Windows gave no hidden desktop (" + refused + ")"); Say("X 9004"); return 0; }

        SafeFileHandle outRead;
        PROCESS_INFORMATION child = Launch(command, desktop, 0x4 /* suspended */, null, out outRead);
        if (!AssignProcessToJobObject(job, child.Process)) { TerminateProcess(child.Process, 1); throw new Win32Exception(); }
        ResumeThread(child.Thread);

        var reader = new Thread(() =>
        {
            using (var r = new StreamReader(new FileStream(outRead, FileAccess.Read), new UTF8Encoding(false)))
            {
                string line;
                while ((line = r.ReadLine()) != null) Say("O " + (line.Length > 2000 ? line.Substring(0, 2000) : line));
            }
        });
        reader.IsBackground = true;
        reader.Start();

        var orders = new Thread(() =>
        {
            var input = new StreamReader(Console.OpenStandardInput());
            string line;
            while ((line = input.ReadLine()) != null)
            {
                line = line.Trim();
                if (line == "pause") Each(job, NtSuspendProcess, 3);
                else if (line == "resume") Each(job, NtResumeProcess, 1);
                else if (line == "kill") break;
            }
            TerminateJobObject(job, 9002);
        });
        orders.IsBackground = true;
        orders.Start();

        // A hidden desktop does not mute. What makes sound anyway is stopped, and the pool does not try it on another PC.
        bool loud = false;
        var ear = new Thread(() =>
        {
            while (true)
            {
                Thread.Sleep(200);
                try
                {
                    var mine = new HashSet<int>(JobProcesses(job));
                    if (!Sound(id => mine.Contains(id))) continue;
                }
                catch { continue; }
                loud = true;
                TerminateJobObject(job, 9003);
                return;
            }
        });
        ear.IsBackground = true;
        ear.Start();

        WaitForSingleObject(child.Process, 0xFFFFFFFF);
        uint code;
        GetExitCodeProcess(child.Process, out code);
        TerminateJobObject(job, 1);  // whatever the job left running
        reader.Join(5000);
        if (loud) { Say("O stopped because it made sound"); code = 9003; }
        Say("X " + code);
        return 0;
    }

    delegate int PerProcess(IntPtr process);

    // More than one round for pausing: a program could just have started another one.
    static void Each(IntPtr job, PerProcess act, int rounds)
    {
        var done = new HashSet<int>();
        for (int round = 0; round < rounds; round++)
            foreach (int id in JobProcesses(job))
            {
                if (!done.Add(id)) continue;
                IntPtr p = OpenProcess(0x0800, false, id);
                if (p == IntPtr.Zero) continue;
                act(p);
                CloseHandle(p);
            }
    }

    static List<int> JobProcesses(IntPtr job)
    {
        const int max = 1024;
        int size = 8 + IntPtr.Size * max;
        IntPtr mem = Marshal.AllocHGlobal(size);
        var ids = new List<int>();
        try
        {
            if (!QueryInformationJobObject(job, 3, mem, size, IntPtr.Zero)) return ids;
            int n = Marshal.ReadInt32(mem, 4);
            for (int i = 0; i < n; i++) ids.Add((int)Marshal.ReadIntPtr(mem, 8 + i * IntPtr.Size));
        }
        finally { Marshal.FreeHGlobal(mem); }
        return ids;
    }

    static PROCESS_INFORMATION Launch(string[] command, string desktop, uint flags, SafeFileHandle log, out SafeFileHandle outRead)
    {
        var inherit = new SECURITY_ATTRIBUTES();
        inherit.Length = Marshal.SizeOf(inherit);
        inherit.Inherit = 1;
        SafeFileHandle outWrite, nul = CreateFile("NUL", 0x80000000, 3, ref inherit, 3, 0, IntPtr.Zero);
        outRead = null;
        if (log != null) outWrite = log;
        else
        {
            if (!CreatePipe(out outRead, out outWrite, ref inherit, 0)) throw new Win32Exception();
            SetHandleInformation(outRead, 1, 0);
        }
        var start = new STARTUPINFO();
        start.Size = Marshal.SizeOf(start);
        start.Desktop = desktop;
        start.Flags = 0x100;
        start.StdInput = nul.DangerousGetHandle();
        start.StdOutput = start.StdError = outWrite.DangerousGetHandle();
        PROCESS_INFORMATION child;
        bool ok = CreateProcess(null, new StringBuilder(Line(command)), IntPtr.Zero, IntPtr.Zero, true, flags | 0x08000000, IntPtr.Zero, null, ref start, out child);
        int error = Marshal.GetLastWin32Error();
        outWrite.Close();
        nul.Close();
        if (!ok) throw new Exception("cannot start " + command[0] + ": " + new Win32Exception(error).Message);
        return child;
    }

    // The quoting that Windows programs undo by themselves.
    static string Line(string[] words)
    {
        var s = new StringBuilder();
        foreach (string w in words)
        {
            if (s.Length > 0) s.Append(' ');
            if (w.Length > 0 && w.IndexOfAny(new[] { ' ', '\t', '"' }) < 0) { s.Append(w); continue; }
            s.Append('"');
            int slashes = 0;
            foreach (char c in w)
            {
                if (c == '\\') { slashes++; continue; }
                s.Append('\\', c == '"' ? slashes * 2 + 1 : slashes);
                slashes = 0;
                s.Append(c);
            }
            s.Append('\\', slashes * 2).Append('"');
        }
        return s.ToString();
    }

    // ---- start --------------------------------------------------------------------------------------------

    static int Start(string log, string[] command)
    {
        var inherit = new SECURITY_ATTRIBUTES();
        inherit.Length = Marshal.SizeOf(inherit);
        inherit.Inherit = 1;
        if (File.Exists(log)) File.Copy(log, log + ".old", true);
        var file = CreateFile(log, 0x40000000, 3, ref inherit, 2, 0x80, IntPtr.Zero);
        if (file.IsInvalid) throw new Win32Exception();
        SafeFileHandle none;
        Launch(command, null, 0, file, out none);
        return 0;
    }

    static int Open(string url, string task)
    {
        if (!Answers(url))
        {
            var run = Process.Start(new ProcessStartInfo("schtasks.exe", "/run /tn \"" + task + "\"") { UseShellExecute = false, CreateNoWindow = true });
            run.WaitForExit();
            var clock = Stopwatch.StartNew();
            while (!Answers(url))
            {
                if (clock.Elapsed.TotalSeconds > 40)
                {
                    MessageBox(IntPtr.Zero, "The pool service did not start. The reason should be in the logs folder next to this program:\n"
                        + AppDomain.CurrentDomain.BaseDirectory + "logs", "Envy Pool", 0x10);
                    return 1;
                }
                Thread.Sleep(300);
            }
        }
        Process.Start(url);
        return 0;
    }

    static bool Answers(string url)
    {
        try
        {
            var r = (System.Net.HttpWebRequest)System.Net.WebRequest.Create(url);
            r.Timeout = 2000;
            r.Proxy = null;
            using (r.GetResponse()) return true;
        }
        catch (System.Net.WebException) { return false; }
    }

    // ---- load ---------------------------------------------------------------------------------------------

    static int Load()
    {
        ulong idle0, all0;
        SystemTimes(out idle0, out all0);
        var own0 = new Dictionary<int, ulong>();
        PerformanceCounterCategory gpu = null;
        var gpu0 = new Dictionary<string, CounterSample>();
        var others0 = new Dictionary<int, ulong>();
        try { if (PerformanceCounterCategory.Exists("GPU Engine")) gpu = new PerformanceCounterCategory("GPU Engine"); } catch { }
        while (true)
        {
            Thread.Sleep(2000);
            Dictionary<int, string> names;
            HashSet<int> pool = PoolProcesses(out names);
            ulong idle1, all1;
            SystemTimes(out idle1, out all1);
            var own1 = new Dictionary<int, ulong>();
            ulong own = 0;
            // A job counts as a whole, also what ended meanwhile: compiling is many short programs.
            var inJobs = new HashSet<int>();
            var jobs = new Dictionary<int, ulong>();
            foreach (int id in pool)
            {
                ulong t = JobTime(id, inJobs);
                if (t > 0) jobs[-id] = t;
            }
            foreach (int id in pool) if (!inJobs.Contains(id)) jobs[id] = ProcessTime(id);
            foreach (var j in jobs)
            {
                int id = j.Key;
                ulong t = j.Value, before;
                own1[id] = t;
                own0.TryGetValue(id, out before);
                if (t > before) own += t - before;
            }
            double span = Math.Max(1, all1 - all0);
            double cpu = 100.0 * (span - (idle1 - idle0)) / span, mine = Math.Min(cpu, 100.0 * own / span);
            idle0 = idle1; all0 = all1; own0 = own1;

            string top;
            double topCpu = 100.0 * Busiest(names, pool, inJobs, ref others0, out top) / span;
            int cpuTemp, gpuTemp;
            Temperatures(out cpuTemp, out gpuTemp);

            double gpuAll = 0, gpuOwn = 0;
            if (gpu != null) try { Gpu(gpu, gpu0, pool, out gpuAll, out gpuOwn); } catch { }

            var mem = new MEMORYSTATUSEX();
            mem.Length = Marshal.SizeOf(mem);
            GlobalMemoryStatusEx(ref mem);
            var last = new LASTINPUTINFO();
            last.Size = Marshal.SizeOf(last);
            GetLastInputInfo(ref last);
            SYSTEM_POWER_STATUS power;
            GetSystemPowerStatus(out power);
            int state;
            bool sound = false;
            try { sound = Sound(id => !pool.Contains(id) && !inJobs.Contains(id)); } catch { }
            bool full = SHQueryUserNotificationState(out state) == 0 && state >= 2 && state <= 4;
            Say(string.Format(CultureInfo.InvariantCulture,
                "L cpu={0:0} user_cpu={1:0} gpu={2:0} user_gpu={3:0} ram_free={4} ram_total={5} idle={6} full={7} ac={8} battery={9} cores={10} own_ram={11} cpu_temp={12} gpu_temp={13} top_cpu={14:0} sound={16} top={15}",
                cpu, cpu - mine, gpuAll, Math.Max(0, gpuAll - gpuOwn), mem.AvailPhys >> 20, mem.TotalPhys >> 20,
                unchecked((uint)Environment.TickCount - last.Time) / 1000, full ? 1 : 0, power.Ac == 0 ? 0 : 1,
                power.Percent == 255 ? 100 : power.Percent, Environment.ProcessorCount, Memory(pool),
                cpuTemp, gpuTemp, Math.Min(100, topCpu), Uri.EscapeDataString(top), sound ? 1 : 0));
        }
    }

    // The program outside the pool that used the processor most, all its processes together: which one keeps a PC from helping.
    static ulong Busiest(Dictionary<int, string> names, HashSet<int> pool, HashSet<int> inJobs, ref Dictionary<int, ulong> before, out string top)
    {
        var now = new Dictionary<int, ulong>();
        var sums = new Dictionary<string, ulong>(StringComparer.OrdinalIgnoreCase);
        foreach (var p in names)
        {
            if (p.Key <= 4 || pool.Contains(p.Key) || inJobs.Contains(p.Key)) continue;
            ulong t = ProcessTime(p.Key), old, sum;
            now[p.Key] = t;
            // One that is new began in these 2 seconds, except the first time.
            if (!before.TryGetValue(p.Key, out old) && before.Count == 0) continue;
            if (t <= old) continue;
            sums.TryGetValue(p.Value, out sum);
            sums[p.Value] = sum + t - old;
        }
        before = now;
        top = "";
        ulong most = 0;
        foreach (var s in sums) if (s.Value > most) { most = s.Value; top = s.Key; }
        return most;
    }

    // In degrees Celsius, 0 if not known. MSI Afterburner reads them and shares them with other programs: Windows itself
    // does not tell the temperature of a processor without admin rights. The layout is in MAHMSharedMemory.h of its SDK.
    static void Temperatures(out int cpu, out int gpu)
    {
        cpu = gpu = 0;
        IntPtr map = OpenFileMapping(4, false, "MAHMSharedMemory");
        if (map == IntPtr.Zero) return;
        IntPtr p = MapViewOfFile(map, 4, 0, 0, UIntPtr.Zero);
        try
        {
            if (p == IntPtr.Zero || Marshal.ReadInt32(p, 0) != 0x4D41484D) return;
            int head = Marshal.ReadInt32(p, 8), count = Marshal.ReadInt32(p, 12), size = Marshal.ReadInt32(p, 16);
            // Left by one that stopped measuring.
            double age = (DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds - (uint)Marshal.ReadInt32(p, 20);
            if (Math.Abs(age) > 15 || size < 1304 || count < 0 || count > 1000) return;
            for (int i = 0; i < count; i++)
            {
                IntPtr e = IntPtr.Add(p, head + i * size);
                string name = Marshal.PtrToStringAnsi(e);
                bool isCpu = name == "CPU temperature", isGpu = name == "GPU temperature" || name == "GPU1 temperature";
                if (!isCpu && !isGpu) continue;
                float v = BitConverter.ToSingle(BitConverter.GetBytes(Marshal.ReadInt32(e, 1300)), 0);
                if (!(v > 0 && v < 150)) continue;
                if (isCpu) cpu = (int)Math.Round(v); else if (gpu == 0) gpu = (int)Math.Round(v);
            }
        }
        catch { }
        finally { if (p != IntPtr.Zero) UnmapViewOfFile(p); CloseHandle(map); }
    }

    // Windows' virus scanner and search index. They get busy because of the files that jobs make, and nobody waits for them.
    // Is one of these programs making sound now? Changes nothing: muting would stay with a program, also when its owner starts it later.
    static bool Sound(Predicate<int> who)
    {
        IDevices devices;
        int count;
        if (((IDeviceEnumerator)new DeviceEnumerator()).EnumAudioEndpoints(0, 1, out devices) != 0 || devices.GetCount(out count) != 0) return false;
        for (int i = 0; i < count; i++)
        {
            IDevice device;
            object manager;
            ISessions sessions;
            int n;
            Guid want = typeof(ISessionManager).GUID;
            if (devices.Item(i, out device) != 0 || device.Activate(ref want, 23, IntPtr.Zero, out manager) != 0) continue;
            if (((ISessionManager)manager).GetSessionEnumerator(out sessions) != 0 || sessions.GetCount(out n) != 0) continue;
            for (int j = 0; j < n; j++)
            {
                ISession session;
                int id;
                float peak;
                if (sessions.GetSession(j, out session) != 0) continue;
                // 0 are the sounds of Windows itself.
                session.GetProcessId(out id);
                if (id != 0 && who(id) && ((IMeter)session).GetPeakValue(out peak) == 0 && peak > 0.0005f) return true;
            }
        }
        return false;
    }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class DeviceEnumerator { }
    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDeviceEnumerator { [PreserveSig] int EnumAudioEndpoints(int flow, int state, out IDevices devices); }
    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDevices { [PreserveSig] int GetCount(out int n); [PreserveSig] int Item(int i, out IDevice device); }
    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDevice { [PreserveSig] int Activate(ref Guid id, int context, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o); }
    [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface ISessionManager { [PreserveSig] int a(); [PreserveSig] int b(); [PreserveSig] int GetSessionEnumerator(out ISessions sessions); }
    [ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface ISessions { [PreserveSig] int GetCount(out int n); [PreserveSig] int GetSession(int i, out ISession session); }
    // The first eleven are only there to keep the places.
    [ComImport, Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface ISession
    {
        [PreserveSig] int a(); [PreserveSig] int b(); [PreserveSig] int c(); [PreserveSig] int d(); [PreserveSig] int e(); [PreserveSig] int f();
        [PreserveSig] int g(); [PreserveSig] int h(); [PreserveSig] int i(); [PreserveSig] int j(); [PreserveSig] int k();
        [PreserveSig] int GetProcessId(out int id);
    }
    [ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMeter { [PreserveSig] int GetPeakValue(out float peak); }

    static readonly HashSet<string> Aside = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        { "MsMpEng.exe", "SearchIndexer.exe", "SearchProtocolHost.exe", "SearchFilterHost.exe" };

    static string JobName(int helper) { return "EnvyPool-" + helper; }

    // The processor time of the job that this helper runs, 0 if it runs none. Adds the processes in it to the list.
    // Never keeps the job open: Windows ends the job when the helper is gone, but only if nobody else has it open.
    static ulong JobTime(int helper, HashSet<int> members)
    {
        IntPtr job = OpenJobObject(4, false, JobName(helper));
        if (job == IntPtr.Zero) return 0;
        const int size = 48;
        IntPtr mem = Marshal.AllocHGlobal(size);
        try
        {
            foreach (int id in JobProcesses(job)) members.Add(id);
            return QueryInformationJobObject(job, 1, mem, size, IntPtr.Zero) ? (ulong)(Marshal.ReadInt64(mem, 0) + Marshal.ReadInt64(mem, 8)) : 0;
        }
        finally { Marshal.FreeHGlobal(mem); CloseHandle(job); }
    }

    // Everything that was started by a pool-helper: the jobs, not the pool service itself. And what does not count as use.
    // In MB.
    static long Memory(HashSet<int> ids)
    {
        long sum = 0;
        foreach (int id in ids) try { using (var p = Process.GetProcessById(id)) sum += p.PrivateMemorySize64; } catch { }
        return sum >> 20;
    }

    static HashSet<int> PoolProcesses(out Dictionary<int, string> names)
    {
        names = new Dictionary<int, string>();
        var parents = new Dictionary<int, int>();
        var found = new HashSet<int>();
        IntPtr snap = CreateToolhelp32Snapshot(2, 0);
        var e = new PROCESSENTRY32();
        e.Size = Marshal.SizeOf(e);
        for (bool more = Process32First(snap, ref e); more; more = Process32Next(snap, ref e))
        {
            parents[e.Id] = e.Parent;
            names[e.Id] = e.Name;
            if (string.Equals(e.Name, "pool-helper.exe", StringComparison.OrdinalIgnoreCase) || Aside.Contains(e.Name)) found.Add(e.Id);
        }
        CloseHandle(snap);
        for (bool grew = true; grew; )
        {
            grew = false;
            foreach (var p in parents) if (found.Contains(p.Value) && found.Add(p.Key)) grew = true;
        }
        return found;
    }

    static void Gpu(PerformanceCounterCategory category, Dictionary<string, CounterSample> before, HashSet<int> pool, out double all, out double own)
    {
        // A GPU has several engines. The busiest one says how busy it is, as in the Task Manager.
        var engines = new Dictionary<string, double[]>();
        var now = new Dictionary<string, CounterSample>();
        var data = category.ReadCategory()["Utilization Percentage"];
        if (data != null)
            foreach (InstanceData d in data.Values)
            {
                now[d.InstanceName] = d.Sample;
                CounterSample old;
                if (!before.TryGetValue(d.InstanceName, out old)) continue;
                float v = CounterSample.Calculate(old, d.Sample);
                if (v <= 0) continue;
                string[] part = d.InstanceName.Split(new[] { '_' }, 3);  // pid_123_luid_..._engtype_3D
                double[] sum;
                if (!engines.TryGetValue(part[2], out sum)) engines[part[2]] = sum = new double[2];
                sum[0] += v;
                if (pool.Contains(int.Parse(part[1]))) sum[1] += v;
            }
        before.Clear();
        foreach (var n in now) before[n.Key] = n.Value;
        all = own = 0;
        double user = 0;
        foreach (var s in engines.Values) { all = Math.Max(all, s[0]); user = Math.Max(user, s[0] - s[1]); }
        all = Math.Min(100, all);
        own = Math.Max(0, all - user);
    }

    static ulong ProcessTime(int id)
    {
        IntPtr p = OpenProcess(0x1000, false, id);
        if (p == IntPtr.Zero) return 0;
        long made, ended, kernel, user;
        bool ok = GetProcessTimes(p, out made, out ended, out kernel, out user);
        CloseHandle(p);
        return ok ? (ulong)(kernel + user) : 0;
    }

    static void SystemTimes(out ulong idle, out ulong all)
    {
        long i, k, u;
        GetSystemTimes(out i, out k, out u);
        idle = (ulong)i;
        all = (ulong)(k + u);  // kernel time includes idle time
    }

    // ---- sheet --------------------------------------------------------------------------------------------

    static int Sheet(string path, int cell, int columns, string[] pictures)
    {
        int count = 0;
        foreach (string file in pictures)
            using (var p = Image.FromFile(file))
            {
                if (p.Width != cell || p.Height % cell != 0) throw new Exception(file + " is " + p.Width + " x " + p.Height + ", not a column of " + cell);
                count += p.Height / cell;
            }
        int rows = (count + columns - 1) / columns, i = 0;
        using (var sheet = new Bitmap(cell * columns, cell * rows, PixelFormat.Format24bppRgb))
        using (var g = Graphics.FromImage(sheet))
        {
            foreach (string file in pictures)
                using (var p = Image.FromFile(file))
                    for (int y = 0; y < p.Height; y += cell, i++)
                        g.DrawImage(p, new Rectangle(i % columns * cell, i / columns * cell, cell, cell), 0, y, cell, cell, GraphicsUnit.Pixel);
            Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(path)));
            sheet.Save(path, ImageFormat.Png);
        }
        return 0;
    }

    // ---- Windows ------------------------------------------------------------------------------------------

    [StructLayout(LayoutKind.Sequential)] struct SECURITY_ATTRIBUTES { public int Length; public IntPtr Descriptor; public int Inherit; }
    [StructLayout(LayoutKind.Sequential)] struct PROCESS_INFORMATION { public IntPtr Process, Thread; public int ProcessId, ThreadId; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO
    {
        public int Size; public string Reserved, Desktop, Title;
        public int X, Y, XSize, YSize, XChars, YChars, Fill, Flags;
        public short Show, Reserved2; public IntPtr Reserved3, StdInput, StdOutput, StdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long ProcessTime, JobTime; public uint LimitFlags; public UIntPtr MinSet, MaxSet;
        public uint ActiveProcesses; public UIntPtr Affinity; public uint PriorityClass, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION Basic;
        public ulong Io1, Io2, Io3, Io4, Io5, Io6;
        public UIntPtr ProcessMemory, JobMemory, PeakProcess, PeakJob;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct MEMORYSTATUSEX { public int Length; public uint Load; public ulong TotalPhys, AvailPhys, TotalPage, AvailPage, TotalVirtual, AvailVirtual, AvailExtended; }
    [StructLayout(LayoutKind.Sequential)] struct LASTINPUTINFO { public int Size; public uint Time; }
    [StructLayout(LayoutKind.Sequential)] struct SYSTEM_POWER_STATUS { public byte Ac, Flag, Percent, Saver; public int Life, FullLife; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct PROCESSENTRY32
    {
        public int Size, Usage, Id; public IntPtr Heap; public int Module, Threads, Parent, Priority, Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
    }

    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObject(IntPtr security, string name);
    [DllImport("kernel32", CharSet = CharSet.Unicode)] static extern IntPtr OpenJobObject(uint access, bool inherit, string name);
    [DllImport("kernel32", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int what, ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info, int size);
    [DllImport("kernel32", SetLastError = true)] static extern bool QueryInformationJobObject(IntPtr job, int what, IntPtr info, int size, IntPtr used);
    [DllImport("kernel32", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32")] static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32")] static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32")] static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32")] static extern uint WaitForSingleObject(IntPtr handle, uint ms);
    [DllImport("kernel32")] static extern bool GetExitCodeProcess(IntPtr process, out uint code);
    [DllImport("kernel32")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32")] static extern IntPtr OpenProcess(int access, bool inherit, int id);
    [DllImport("kernel32")] static extern bool GetProcessTimes(IntPtr p, out long made, out long ended, out long kernel, out long user);
    [DllImport("kernel32", CharSet = CharSet.Unicode)] static extern IntPtr OpenFileMapping(uint access, bool inherit, string name);
    [DllImport("kernel32")] static extern IntPtr MapViewOfFile(IntPtr map, uint access, uint high, uint low, UIntPtr size);
    [DllImport("kernel32")] static extern bool UnmapViewOfFile(IntPtr p);
    [DllImport("kernel32")] static extern bool GetSystemTimes(out long idle, out long kernel, out long user);
    [DllImport("kernel32")] static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX m);
    [DllImport("kernel32")] static extern bool GetSystemPowerStatus(out SYSTEM_POWER_STATUS s);
    [DllImport("kernel32")] static extern IntPtr CreateToolhelp32Snapshot(uint flags, int id);
    [DllImport("kernel32", CharSet = CharSet.Unicode, EntryPoint = "Process32FirstW")] static extern bool Process32First(IntPtr snap, ref PROCESSENTRY32 e);
    [DllImport("kernel32", CharSet = CharSet.Unicode, EntryPoint = "Process32NextW")] static extern bool Process32Next(IntPtr snap, ref PROCESSENTRY32 e);
    [DllImport("kernel32", SetLastError = true)] static extern bool CreatePipe(out SafeFileHandle read, out SafeFileHandle write, ref SECURITY_ATTRIBUTES security, int size);
    [DllImport("kernel32")] static extern bool SetHandleInformation(SafeFileHandle handle, int mask, int flags);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string name, uint access, int share, ref SECURITY_ATTRIBUTES security, int how, int flags, IntPtr template);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcess(string app, StringBuilder line, IntPtr ps, IntPtr ts, bool inherit, uint flags, IntPtr env, string dir, ref STARTUPINFO start, out PROCESS_INFORMATION child);
    [DllImport("ntdll")] static extern int NtSuspendProcess(IntPtr process);
    [DllImport("ntdll")] static extern int NtResumeProcess(IntPtr process);
    [DllImport("user32", CharSet = CharSet.Unicode)] static extern int MessageBox(IntPtr window, string text, string title, int kind);
    [DllImport("user32")] static extern bool GetLastInputInfo(ref LASTINPUTINFO info);
    [DllImport("user32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateDesktop(string name, string device, IntPtr mode, int flags, uint access, IntPtr security);
    [DllImport("shell32")] static extern int SHQueryUserNotificationState(out int state);
}
