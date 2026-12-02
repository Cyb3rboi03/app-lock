using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32;

namespace AppLockWindows
{
    public sealed class AppTriggeredEventArgs : EventArgs
    {
        public ProtectedAppEntry App { get; set; }
        public IntPtr WindowHandle { get; set; }
    }

    public sealed class WinAppGuard : IDisposable
    {
        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        private static extern bool IsIconic(IntPtr hWnd);

        private const int SwMinimize = 6;

        private static readonly HashSet<string> CriticalSystemProcesses = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "applockwindows",
            "explorer",
            "taskmgr",
            "searchhost",
            "shellexperiencehost",
            "startmenuexperiencehost",
            "lockapp",
            "dwm",
            "csrss",
            "winlogon",
            "svchost",
            "lsass",
            "services",
            "smss",
            "cmd",
            "powershell",
            "pwsh",
            "conhost",
            "windowsterminal"
        };

        private readonly object syncLock = new object();
        private List<ProtectedAppEntry> guardedApps = new List<ProtectedAppEntry>();
        private readonly Dictionary<string, DateTime> suppressedUntil = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, int> missingWindowChecks = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        private readonly HashSet<int> unlockedRunningPids = new HashSet<int>();
        private Thread workerThread;
        private volatile bool isRunning;
        private readonly int selfPid;

        public event EventHandler<AppTriggeredEventArgs> LockedAppTriggered;
        public event EventHandler<ProtectedAppEntry> UnlockedAppExited;
        public event EventHandler SessionLocked;

        public WinAppGuard()
        {
            selfPid = Process.GetCurrentProcess().Id;
        }

        public void Start()
        {
            lock (syncLock)
            {
                if (isRunning) return;
                isRunning = true;
                SystemEvents.SessionSwitch += OnSessionSwitch;
                workerThread = new Thread(MonitorLoop);
                workerThread.IsBackground = true;
                workerThread.Name = "AppLockWindowsGuard";
                workerThread.Start();
            }
        }

        public void Stop()
        {
            lock (syncLock)
            {
                if (!isRunning) return;
                isRunning = false;
                try { SystemEvents.SessionSwitch -= OnSessionSwitch; } catch { }
            }
        }

        public void UpdateApps(List<ProtectedAppEntry> apps)
        {
            lock (syncLock)
            {
                guardedApps = apps != null ? new List<ProtectedAppEntry>(apps) : new List<ProtectedAppEntry>();
            }
        }

        public void SuppressTemporarily(string appId, int seconds)
        {
            if (string.IsNullOrEmpty(appId)) return;
            lock (syncLock)
            {
                suppressedUntil[appId] = DateTime.UtcNow.AddSeconds(seconds);
                missingWindowChecks.Remove(appId);
            }
        }

        public void MarkPidUnlocked(int pid)
        {
            if (pid <= 0 || pid == selfPid) return;
            lock (syncLock)
            {
                unlockedRunningPids.Add(pid);
            }
        }

        private void OnSessionSwitch(object sender, SessionSwitchEventArgs e)
        {
            if (e.Reason == SessionSwitchReason.SessionLock || e.Reason == SessionSwitchReason.SessionLogoff)
            {
                var handler = SessionLocked;
                if (handler != null) handler(this, EventArgs.Empty);
            }
        }

        private void MonitorLoop()
        {
            int tick = 0;
            while (isRunning)
            {
                bool hasLockedApps = false;
                try
                {
                    List<ProtectedAppEntry> snapshot;
                    lock (syncLock)
                    {
                        snapshot = new List<ProtectedAppEntry>(guardedApps);
                    }

                    var lockedList = new List<ProtectedAppEntry>();
                    var unlockedList = new List<ProtectedAppEntry>();
                    for (int i = 0; i < snapshot.Count; i++)
                    {
                        if (string.Equals(snapshot[i].State, "locked", StringComparison.OrdinalIgnoreCase))
                        {
                            lockedList.Add(snapshot[i]);
                        }
                        else
                        {
                            unlockedList.Add(snapshot[i]);
                        }
                    }

                    hasLockedApps = lockedList.Count > 0;
                    if (hasLockedApps)
                    {
                        InspectForegroundWindow(lockedList);
                    }

                    // Check unlocked app exit every 4th tick (~1.4s) to keep CPU usage ultra low
                    if (tick % 4 == 0 && unlockedList.Count > 0)
                    {
                        CheckUnlockedAppsStillRunning(unlockedList);
                    }
                }
                catch
                {
                }

                tick++;
                Thread.Sleep(hasLockedApps ? 320 : 1000);
            }
        }

        private void InspectForegroundWindow(List<ProtectedAppEntry> lockedList)
        {
            IntPtr hwnd = GetForegroundWindow();
            if (hwnd == IntPtr.Zero || !IsWindowVisible(hwnd) || IsIconic(hwnd))
            {
                return;
            }

            uint pidRaw;
            GetWindowThreadProcessId(hwnd, out pidRaw);
            int pid = (int)pidRaw;
            if (pid <= 0 || pid == selfPid)
            {
                return;
            }

            string procName = "";
            string exePath = "";
            try
            {
                using (Process p = Process.GetProcessById(pid))
                {
                    procName = p.ProcessName ?? "";
                    try
                    {
                        if (p.MainModule != null)
                        {
                            exePath = p.MainModule.FileName ?? "";
                        }
                    }
                    catch
                    {
                    }
                }
            }
            catch
            {
                return;
            }

            if (CriticalSystemProcesses.Contains(procName))
            {
                return;
            }

            for (int i = 0; i < lockedList.Count; i++)
            {
                ProtectedAppEntry entry = lockedList[i];
                bool matchesPath = !string.IsNullOrEmpty(exePath) && !string.IsNullOrEmpty(entry.ExecutablePath) &&
                                   string.Equals(exePath, entry.ExecutablePath, StringComparison.OrdinalIgnoreCase);
                bool matchesName = !string.IsNullOrEmpty(procName) && !string.IsNullOrEmpty(entry.ProcessName) &&
                                   string.Equals(procName, entry.ProcessName, StringComparison.OrdinalIgnoreCase);

                if (matchesPath || matchesName)
                {
                    DateTime until;
                    lock (syncLock)
                    {
                        if (suppressedUntil.TryGetValue(entry.Id, out until) && until > DateTime.UtcNow)
                        {
                            return;
                        }
                        suppressedUntil[entry.Id] = DateTime.UtcNow.AddSeconds(2);
                    }

                    // Instant Mobile-Style App Guard: minimize the locked app window immediately
                    ShowWindow(hwnd, SwMinimize);

                    var ev = new AppTriggeredEventArgs();
                    ev.App = entry;
                    ev.WindowHandle = hwnd;
                    var handler = LockedAppTriggered;
                    if (handler != null) handler(this, ev);
                    return;
                }
            }
        }

        private void CheckUnlockedAppsStillRunning(List<ProtectedAppEntry> unlockedList)
        {
            var aliveWindowNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var runningProcessNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                Process[] procs = Process.GetProcesses();
                for (int i = 0; i < procs.Length; i++)
                {
                    try
                    {
                        if (!string.IsNullOrEmpty(procs[i].ProcessName))
                        {
                            runningProcessNames.Add(procs[i].ProcessName);
                            if (procs[i].MainWindowHandle != IntPtr.Zero)
                            {
                                aliveWindowNames.Add(procs[i].ProcessName);
                            }
                        }
                    }
                    catch
                    {
                    }
                    finally
                    {
                        procs[i].Dispose();
                    }
                }
            }
            catch
            {
                return;
            }

            DateTime nowUtc = DateTime.UtcNow;
            for (int i = 0; i < unlockedList.Count; i++)
            {
                ProtectedAppEntry app = unlockedList[i];
                if (string.IsNullOrEmpty(app.ProcessName)) continue;

                DateTime graceUntil;
                lock (syncLock)
                {
                    if (suppressedUntil.TryGetValue(app.Id, out graceUntil) && graceUntil > nowUtc)
                    {
                        missingWindowChecks[app.Id] = 0;
                        continue;
                    }
                }

                if (aliveWindowNames.Contains(app.ProcessName))
                {
                    lock (syncLock)
                    {
                        missingWindowChecks[app.Id] = 0;
                    }
                    continue;
                }

                bool processStillInMemory = runningProcessNames.Contains(app.ProcessName);
                bool shouldTriggerExit = !processStillInMemory;
                if (processStillInMemory)
                {
                    lock (syncLock)
                    {
                        int count;
                        missingWindowChecks.TryGetValue(app.Id, out count);
                        count++;
                        missingWindowChecks[app.Id] = count;
                        if (count >= 3)
                        {
                            missingWindowChecks.Remove(app.Id);
                            shouldTriggerExit = true;
                        }
                    }
                }
                else
                {
                    lock (syncLock)
                    {
                        missingWindowChecks.Remove(app.Id);
                    }
                }

                if (shouldTriggerExit)
                {
                    var handler = UnlockedAppExited;
                    if (handler != null) handler(this, app);
                }
            }
        }

        public static bool IsProtectedSystemApp(string processName)
        {
            return CriticalSystemProcesses.Contains(processName ?? "");
        }

        public static List<DiscoveredWindowsApp> DiscoverInstalledApps()
        {
            var byProcess = new Dictionary<string, DiscoveredWindowsApp>(StringComparer.OrdinalIgnoreCase);
            string[] roots = new string[]
            {
                Environment.GetFolderPath(Environment.SpecialFolder.CommonPrograms),
                Environment.GetFolderPath(Environment.SpecialFolder.Programs),
                Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory)
            };

            object shellObj = null;
            Type shellType = Type.GetTypeFromProgID("WScript.Shell");
            if (shellType != null)
            {
                try { shellObj = Activator.CreateInstance(shellType); } catch { }
            }

            if (shellObj != null && shellType != null)
            {
                for (int r = 0; r < roots.Length; r++)
                {
                    string root = roots[r];
                    if (string.IsNullOrEmpty(root) || !Directory.Exists(root)) continue;
                    string[] links;
                    try
                    {
                        links = Directory.GetFiles(root, "*.lnk", SearchOption.AllDirectories);
                    }
                    catch
                    {
                        continue;
                    }

                    for (int i = 0; i < links.Length; i++)
                    {
                        try
                        {
                            object shortcut = shellType.InvokeMember(
                                "CreateShortcut",
                                BindingFlags.InvokeMethod,
                                null,
                                shellObj,
                                new object[] { links[i] }
                            );
                            if (shortcut == null) continue;
                            string target = shortcut.GetType().InvokeMember("TargetPath", BindingFlags.GetProperty, null, shortcut, null) as string;
                            if (string.IsNullOrEmpty(target) || !target.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) continue;
                            if (!File.Exists(target)) continue;

                            string procName = Path.GetFileNameWithoutExtension(target);
                            if (CriticalSystemProcesses.Contains(procName)) continue;
                            if (procName.IndexOf("unins", StringComparison.OrdinalIgnoreCase) >= 0) continue;

                            string name = Path.GetFileNameWithoutExtension(links[i]);
                            if (!byProcess.ContainsKey(procName))
                            {
                                var item = new DiscoveredWindowsApp();
                                item.DisplayName = name;
                                item.ExecutablePath = target;
                                item.ProcessName = procName;
                                item.Source = "Start Menu";
                                byProcess.Add(procName, item);
                            }
                        }
                        catch
                        {
                        }
                    }
                }
            }

            // Also include currently open desktop apps
            try
            {
                Process[] running = Process.GetProcesses();
                for (int i = 0; i < running.Length; i++)
                {
                    Process p = running[i];
                    try
                    {
                        if (p.MainWindowHandle == IntPtr.Zero) continue;
                        string procName = p.ProcessName;
                        if (CriticalSystemProcesses.Contains(procName)) continue;
                        if (!byProcess.ContainsKey(procName))
                        {
                            string path = "";
                            try { if (p.MainModule != null) path = p.MainModule.FileName ?? ""; } catch { }
                            var item = new DiscoveredWindowsApp();
                            item.DisplayName = procName;
                            item.ExecutablePath = path;
                            item.ProcessName = procName;
                            item.Source = "Running";
                            byProcess.Add(procName, item);
                        }
                    }
                    catch
                    {
                    }
                    finally
                    {
                        p.Dispose();
                    }
                }
            }
            catch
            {
            }

            var list = new List<DiscoveredWindowsApp>(byProcess.Values);
            list.Sort(delegate(DiscoveredWindowsApp a, DiscoveredWindowsApp b)
            {
                return string.Compare(a.DisplayName, b.DisplayName, StringComparison.OrdinalIgnoreCase);
            });
            return list;
        }

        public void Dispose()
        {
            Stop();
        }
    }
}
