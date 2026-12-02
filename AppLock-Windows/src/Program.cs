using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

namespace AppLockWindows
{
    internal static class Program
    {
        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr hWnd);

        private const int SwRestore = 9;

        [STAThread]
        private static void Main(string[] args)
        {
            try { SetProcessDPIAware(); } catch { }
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            bool createdNew;
            using (var mutex = new System.Threading.Mutex(true, "Local\\AppLockWindowsSingleInstance_v1", out createdNew))
            {
                if (!createdNew)
                {
                    HandleSecondaryLaunch(args);
                    return;
                }

                using (var host = new AppLockWindowsHost())
                {
                    host.Run(args);
                }
            }
        }

        private static void HandleSecondaryLaunch(string[] args)
        {
            string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string urlFile = Path.Combine(localAppData, "AppLockWindows", "active_url.txt");
            if (!File.Exists(urlFile)) return;
            try
            {
                string baseUrl = File.ReadAllText(urlFile, Encoding.UTF8).Trim();
                if (args != null && args.Length >= 2 && args[0] == "--open-file")
                {
                    string fileId = Uri.EscapeDataString(args[1]);
                    string unlockUrl = string.Format("{0}/unlock?kind=file&targetId={1}&name=Protected%20File", baseUrl, fileId);
                    LaunchAppWindow(unlockUrl);
                }
                else
                {
                    LaunchAppWindow(baseUrl + "/");
                }
            }
            catch
            {
            }
        }

        public static void LaunchAppWindow(string url)
        {
            string[] candidates = new string[]
            {
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), "Microsoft", "Edge", "Application", "msedge.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Microsoft", "Edge", "Application", "msedge.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Google", "Chrome", "Application", "chrome.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), "Google", "Chrome", "Application", "chrome.exe")
            };

            for (int i = 0; i < candidates.Length; i++)
            {
                if (File.Exists(candidates[i]))
                {
                    try
                    {
                        var psi = new ProcessStartInfo(candidates[i], string.Format("--app=\"{0}\" --window-size=1120,760", url));
                        psi.UseShellExecute = false;
                        Process.Start(psi);
                        return;
                    }
                    catch
                    {
                    }
                }
            }

            try
            {
                Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
            }
            catch
            {
            }
        }
    }

    internal sealed class AppLockWindowsHost : IWinDashboardDelegate, IDisposable
    {
        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr hWnd);

        private readonly object stateLock = new object();
        private readonly WinVaultManager vault = new WinVaultManager();
        private readonly WinAppGuard guard = new WinAppGuard();
        private readonly Dictionary<string, IntPtr> pendingHandles = new Dictionary<string, IntPtr>(StringComparer.OrdinalIgnoreCase);

        private WinHttpDashboard server;
        private Control uiDispatcher;
        private NotifyIcon trayIcon;
        private Form activeOverlay;
        private string activeOverlayTargetId;
        private List<DiscoveredWindowsApp> cachedDiscovered = new List<DiscoveredWindowsApp>();

        public void Run(string[] args)
        {
            vault.EnsureDirectories();
            uiDispatcher = new Control();
            IntPtr ensureHandle = uiDispatcher.Handle;

            server = new WinHttpDashboard(this);
            VaultManifest m = vault.LoadManifest();
            int preferredPort = (m != null && m.Settings != null && m.Settings.MobileMonitorPort > 0) ? m.Settings.MobileMonitorPort : 8755;
            bool allowLan = (m != null && m.Settings != null && m.Settings.EnableMobileMonitor);
            int port = server.Start(preferredPort, allowLan);

            string baseUrl = string.Format("http://127.0.0.1:{0}", port);
            try
            {
                File.WriteAllText(Path.Combine(vault.BaseDirectory, "active_url.txt"), baseUrl, Encoding.UTF8);
            }
            catch
            {
            }

            RefreshDiscoveredCache();
            if (m != null && m.Apps != null)
            {
                guard.UpdateApps(m.Apps);
            }
            guard.LockedAppTriggered += OnLockedAppTriggered;
            guard.UnlockedAppExited += OnUnlockedAppExited;
            guard.SessionLocked += OnWindowsSessionLocked;
            guard.Start();

            SetupTrayIcon(baseUrl);

            bool quiet = args != null && args.Length > 0 && args[0] == "--background";
            if (args != null && args.Length >= 2 && args[0] == "--open-file")
            {
                Program.LaunchAppWindow(string.Format("{0}/unlock?kind=file&targetId={1}&name=Protected%20File", baseUrl, Uri.EscapeDataString(args[1])));
            }
            else if (!quiet || !vault.IsInitialized)
            {
                Program.LaunchAppWindow(baseUrl + "/");
            }

            Application.Run();
        }

        private void SetupTrayIcon(string baseUrl)
        {
            var menu = new ContextMenuStrip();
            menu.Items.Add("Open AppLock Dashboard", null, delegate { Program.LaunchAppWindow(baseUrl + "/"); });
            menu.Items.Add("Lock All Apps & Files Now", null, delegate { LockAllNow(); });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("Quit AppLock", null, delegate
            {
                trayIcon.Visible = false;
                Application.ExitThread();
            });

            trayIcon = new NotifyIcon();
            trayIcon.Icon = CreateShieldIcon();
            trayIcon.Text = "AppLock for Windows (Active)";
            trayIcon.ContextMenuStrip = menu;
            trayIcon.Visible = true;
            trayIcon.DoubleClick += delegate { Program.LaunchAppWindow(baseUrl + "/"); };
        }

        private static Icon CreateShieldIcon()
        {
            using (var bmp = new Bitmap(32, 32))
            using (var g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                g.Clear(Color.Transparent);
                using (var bg = new SolidBrush(Color.FromArgb(37, 99, 235)))
                {
                    g.FillEllipse(bg, 2, 2, 28, 28);
                }
                using (var pen = new Pen(Color.White, 2.4f))
                {
                    g.DrawArc(pen, 10, 7, 12, 10, 180, 180);
                    g.DrawRectangle(pen, 8, 13, 16, 11);
                }
                return Icon.FromHandle(bmp.GetHicon());
            }
        }

        private void RefreshDiscoveredCache()
        {
            try { cachedDiscovered = WinAppGuard.DiscoverInstalledApps(); } catch { }
        }

        private void OnLockedAppTriggered(object sender, AppTriggeredEventArgs e)
        {
            lock (stateLock)
            {
                pendingHandles[e.App.Id] = e.WindowHandle;
            }
            try
            {
                uiDispatcher.BeginInvoke((MethodInvoker)delegate
                {
                    ShowInstantLockOverlay(e.App);
                });
            }
            catch
            {
            }
        }

        private void OnUnlockedAppExited(object sender, ProtectedAppEntry app)
        {
            lock (stateLock)
            {
                VaultManifest m = vault.LoadManifest();
                if (m == null || m.Settings == null || !m.Settings.AutoRelockOnAppQuit) return;
                for (int i = 0; i < m.Apps.Count; i++)
                {
                    if (m.Apps[i].Id == app.Id && !string.Equals(m.Apps[i].State, "locked", StringComparison.OrdinalIgnoreCase))
                    {
                        m.Apps[i].State = "locked";
                        vault.SaveManifest(m);
                        guard.UpdateApps(m.Apps);
                        try
                        {
                            byte[] key = vault.UnwrapMasterKeyForThisPC();
                            vault.AppendAudit("relock", app.DisplayName, "Auto-locked " + app.DisplayName + " after closing window", "", key);
                        }
                        catch { }
                        break;
                    }
                }
            }
        }

        private void OnWindowsSessionLocked(object sender, EventArgs e)
        {
            VaultManifest m = vault.LoadManifest();
            if (m != null && m.Settings != null && m.Settings.AutoRelockOnScreenLock)
            {
                LockAllNow();
            }
        }

        private void ShowInstantLockOverlay(ProtectedAppEntry app)
        {
            if (activeOverlay != null && !activeOverlay.IsDisposed)
            {
                if (string.Equals(activeOverlayTargetId, app.Id, StringComparison.OrdinalIgnoreCase))
                {
                    activeOverlay.Activate();
                    return;
                }
                try { activeOverlay.Close(); } catch { }
            }

            bool hasFaceProfile = false;
            try
            {
                VaultManifest m = vault.LoadManifest();
                byte[] k = vault.UnwrapMasterKeyForThisPC();
                EnrolledOwnerProfile prof = vault.LoadBiometrics(k);
                hasFaceProfile = (m == null || m.Settings == null || m.Settings.AllowFaceUnlock)
                    && prof != null && prof.Templates != null && prof.Templates.Count > 0;
            }
            catch { }

            activeOverlayTargetId = app.Id;
            var form = new Form();
            form.Text = "AppLock - Unlock Required";
            form.Size = new Size(440, hasFaceProfile ? 290 : 235);
            form.StartPosition = FormStartPosition.CenterScreen;
            form.FormBorderStyle = FormBorderStyle.FixedDialog;
            form.MaximizeBox = false;
            form.MinimizeBox = false;
            form.TopMost = true;
            form.BackColor = Color.FromArgb(15, 23, 42);
            form.ForeColor = Color.White;

            var lblTitle = new Label();
            lblTitle.Text = app.DisplayName + " is Locked";
            lblTitle.Font = new Font("Segoe UI", 14f, FontStyle.Bold);
            lblTitle.Location = new Point(22, 20);
            lblTitle.AutoSize = true;

            var lblSub = new Label();
            lblSub.Text = hasFaceProfile
                ? "Verify with Owner Face Recognition or AppLock Password / PIN"
                : "No camera face profile enrolled — enter AppLock Password / PIN";
            lblSub.Font = new Font("Segoe UI", 9.5f);
            lblSub.ForeColor = Color.FromArgb(148, 163, 184);
            lblSub.Location = new Point(22, 52);
            lblSub.AutoSize = true;

            var btnFace = new Button();
            btnFace.Text = "Unlock with Owner Face Camera";
            btnFace.BackColor = Color.FromArgb(37, 99, 235);
            btnFace.ForeColor = Color.White;
            btnFace.FlatStyle = FlatStyle.Flat;
            btnFace.FlatAppearance.BorderSize = 0;
            btnFace.Font = new Font("Segoe UI", 10f, FontStyle.Bold);
            btnFace.Location = new Point(22, 86);
            btnFace.Size = new Size(380, 38);
            btnFace.Visible = hasFaceProfile;

            int pwdY = hasFaceProfile ? 140 : 92;
            var pwdBox = new TextBox();
            pwdBox.UseSystemPasswordChar = true;
            pwdBox.Font = new Font("Segoe UI", 11f);
            pwdBox.Location = new Point(22, pwdY);
            pwdBox.Size = new Size(276, 30);

            var btnPwd = new Button();
            btnPwd.Text = "Unlock";
            btnPwd.BackColor = Color.FromArgb(30, 41, 59);
            btnPwd.ForeColor = Color.White;
            btnPwd.FlatStyle = FlatStyle.Flat;
            btnPwd.Location = new Point(306, pwdY - 1);
            btnPwd.Size = new Size(96, 32);

            var lblStatus = new Label();
            lblStatus.Text = "";
            lblStatus.ForeColor = Color.FromArgb(248, 113, 113);
            lblStatus.Location = new Point(22, pwdY + 42);
            lblStatus.Size = new Size(380, 36);

            btnFace.Click += delegate
            {
                string camUrl = string.Format(
                    "http://127.0.0.1:{0}/unlock?kind=app&targetId={1}&name={2}",
                    server.Port,
                    Uri.EscapeDataString(app.Id),
                    Uri.EscapeDataString(app.DisplayName)
                );
                Program.LaunchAppWindow(camUrl);
            };

            EventHandler tryPassword = delegate
            {
                var payload = new Dictionary<string, object>();
                payload["id"] = app.Id;
                payload["password"] = pwdBox.Text;
                Dictionary<string, object> res = UnlockAppWithFaceOrPassword(payload);
                if (Convert.ToBoolean(res["matched"]))
                {
                    form.Close();
                }
                else
                {
                    lblStatus.Text = Convert.ToString(res["message"]);
                    pwdBox.SelectAll();
                }
            };
            btnPwd.Click += tryPassword;
            pwdBox.KeyDown += delegate(object s, KeyEventArgs ke)
            {
                if (ke.KeyCode == Keys.Enter)
                {
                    ke.SuppressKeyPress = true;
                    tryPassword(s, EventArgs.Empty);
                }
            };

            form.Controls.Add(lblTitle);
            form.Controls.Add(lblSub);
            form.Controls.Add(btnFace);
            form.Controls.Add(pwdBox);
            form.Controls.Add(btnPwd);
            form.Controls.Add(lblStatus);

            form.FormClosed += delegate
            {
                if (activeOverlay == form)
                {
                    activeOverlay = null;
                    activeOverlayTargetId = null;
                }
            };

            activeOverlay = form;
            form.Show();
            form.Activate();
            pwdBox.Focus();
        }

        private void CloseOverlayIfMatching(string targetId)
        {
            try
            {
                uiDispatcher.BeginInvoke((MethodInvoker)delegate
                {
                    if (activeOverlay != null && !activeOverlay.IsDisposed &&
                        string.Equals(activeOverlayTargetId, targetId, StringComparison.OrdinalIgnoreCase))
                    {
                        activeOverlay.Close();
                    }
                });
            }
            catch { }
        }

        public bool VerifyToken(string bearerOrQuery)
        {
            VaultManifest m = vault.LoadManifest();
            if (m == null || m.Settings == null || string.IsNullOrEmpty(m.Settings.MobileAccessToken)) return false;
            return string.Equals(bearerOrQuery, m.Settings.MobileAccessToken, StringComparison.Ordinal);
        }

        public Dictionary<string, object> GetDashboardSnapshot()
        {
            lock (stateLock)
            {
                bool init = vault.IsInitialized;
                VaultManifest m = vault.LoadManifest();
                var snap = new Dictionary<string, object>();
                snap["initialized"] = init;
                snap["machineName"] = Environment.MachineName;
                snap["ownerName"] = (m != null && !string.IsNullOrEmpty(m.OwnerName)) ? m.OwnerName : Environment.UserName;
                snap["bindingId"] = (m != null && !string.IsNullOrEmpty(m.HardwareBindingId)) ? m.HardwareBindingId : WinCryptoVault.GetWindowsBindingId();
                snap["theftDirectory"] = vault.TheftDirectory;

                if (!init || m == null)
                {
                    snap["lockedAppsCount"] = 0;
                    snap["lockedFilesCount"] = 0;
                    snap["unlockedCount"] = 0;
                    snap["apps"] = new List<object>();
                    snap["availableApps"] = new List<object>();
                    snap["files"] = new List<object>();
                    snap["theftPhotos"] = new List<string>();
                    snap["events"] = new List<object>();
                    snap["enrolledFaceCount"] = 0;
                    snap["settings"] = new VaultSettings();
                    return snap;
                }

                RefreshDiscoveredCache();
                var appRows = new List<Dictionary<string, object>>();
                var availableRows = new List<Dictionary<string, object>>();
                var seenProc = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                int lockedApps = 0, unlockedCount = 0;

                for (int i = 0; i < m.Apps.Count; i++)
                {
                    ProtectedAppEntry a = m.Apps[i];
                    seenProc.Add(a.ProcessName ?? "");
                    bool locked = string.Equals(a.State, "locked", StringComparison.OrdinalIgnoreCase);
                    if (locked) lockedApps++; else unlockedCount++;
                    var row = new Dictionary<string, object>();
                    row["id"] = a.Id;
                    row["displayName"] = a.DisplayName;
                    row["executablePath"] = a.ExecutablePath;
                    row["processName"] = a.ProcessName;
                    row["state"] = a.State;
                    row["isProtected"] = true;
                    row["isCustom"] = false;
                    appRows.Add(row);
                }

                for (int i = 0; i < cachedDiscovered.Count; i++)
                {
                    DiscoveredWindowsApp d = cachedDiscovered[i];
                    if (seenProc.Contains(d.ProcessName ?? "")) continue;
                    seenProc.Add(d.ProcessName ?? "");
                    var row = new Dictionary<string, object>();
                    row["id"] = "";
                    row["displayName"] = d.DisplayName;
                    row["executablePath"] = d.ExecutablePath;
                    row["processName"] = d.ProcessName;
                    row["state"] = "unprotected";
                    row["isProtected"] = false;
                    row["isCustom"] = false;
                    availableRows.Add(row);
                }

                if (m.CustomApps != null)
                {
                    for (int i = 0; i < m.CustomApps.Count; i++)
                    {
                        DiscoveredWindowsApp c = m.CustomApps[i];
                        if (seenProc.Contains(c.ProcessName ?? "")) continue;
                        seenProc.Add(c.ProcessName ?? "");
                        var row = new Dictionary<string, object>();
                        row["id"] = "";
                        row["displayName"] = c.DisplayName;
                        row["executablePath"] = c.ExecutablePath;
                        row["processName"] = c.ProcessName;
                        row["state"] = "unprotected";
                        row["isProtected"] = false;
                        row["isCustom"] = true;
                        availableRows.Add(row);
                    }
                }

                int lockedFiles = 0;
                for (int i = 0; i < m.Files.Count; i++)
                {
                    if (string.Equals(m.Files[i].State, "locked", StringComparison.OrdinalIgnoreCase)) lockedFiles++;
                    else unlockedCount++;
                }

                var theftFiles = new List<string>();
                if (Directory.Exists(vault.TheftDirectory))
                {
                    string[] jpgs = Directory.GetFiles(vault.TheftDirectory, "*.jpg");
                    Array.Sort(jpgs);
                    Array.Reverse(jpgs);
                    for (int i = 0; i < jpgs.Length && i < 40; i++) theftFiles.Add(Path.GetFileName(jpgs[i]));
                }

                List<AuditEvent> events = new List<AuditEvent>();
                int enrolledFaceCount = 0;
                try
                {
                    byte[] key = vault.UnwrapMasterKeyForThisPC();
                    events = vault.LoadAuditEvents(key);
                    EnrolledOwnerProfile profile = vault.LoadBiometrics(key);
                    if (profile != null && profile.Templates != null)
                    {
                        enrolledFaceCount = profile.Templates.Count;
                    }
                }
                catch { }

                snap["lockedAppsCount"] = lockedApps;
                snap["lockedFilesCount"] = lockedFiles;
                snap["unlockedCount"] = unlockedCount;
                snap["apps"] = appRows;
                snap["availableApps"] = availableRows;
                snap["files"] = m.Files;
                snap["theftPhotos"] = theftFiles;
                snap["events"] = events;
                snap["enrolledFaceCount"] = enrolledFaceCount;
                snap["settings"] = m.Settings ?? new VaultSettings();
                return snap;
            }
        }

        public Dictionary<string, object> SetupVault(Dictionary<string, object> payload)
        {
            lock (stateLock)
            {
                string owner = payload.ContainsKey("ownerName") ? Convert.ToString(payload["ownerName"]) : Environment.UserName;
                string pwd = payload.ContainsKey("password") ? Convert.ToString(payload["password"]) : "";
                string rec = payload.ContainsKey("recoveryPassphrase") ? Convert.ToString(payload["recoveryPassphrase"]) : "";
                bool cameraAvailable = !payload.ContainsKey("cameraAvailable") || Convert.ToBoolean(payload["cameraAvailable"]);

                var templates = ParseSampleTemplates(payload);
                VaultManifest created;
                byte[] masterKey = vault.SetupVault(owner, pwd, rec, templates, cameraAvailable, out created);
                guard.UpdateApps(created.Apps);
                string auditDetail = (templates != null && templates.Count > 0)
                    ? "Initialized Windows AppLock vault & owner face profile"
                    : "Initialized Windows AppLock vault in Password / PIN mode (no camera detected)";
                vault.AppendAudit("setup", "AppLock", auditDetail, "", masterKey);

                return new Dictionary<string, object> { { "ok", true } };
            }
        }

        public Dictionary<string, object> CheckFaceSample(Dictionary<string, object> payload)
        {
            string b64 = payload.ContainsKey("faceImageBase64") ? Convert.ToString(payload["faceImageBase64"]) : "";
            byte[] img = DecodeBase64Safe(b64);
            List<FaceAnalysisResult> faces = WinBiometrics.AnalyzeAllFaces(img);
            if (faces.Count == 0)
            {
                return new Dictionary<string, object> { { "detected", false }, { "hint", "No clear face detected in frame" } };
            }
            return new Dictionary<string, object>
            {
                { "detected", true },
                { "quality", faces[0].QualityScore },
                { "hint", faces[0].StatusHint }
            };
        }

        public Dictionary<string, object> ReenrollOwnerFace(Dictionary<string, object> payload)
        {
            lock (stateLock)
            {
                byte[] key = vault.UnwrapMasterKeyForThisPC();
                List<EnrolledFaceTemplate> templates = ParseSampleTemplates(payload);
                if (templates.Count == 0)
                {
                    return new Dictionary<string, object> { { "ok", false }, { "error", "No valid face samples captured." } };
                }
                VaultManifest m = vault.LoadManifest();
                var profile = new EnrolledOwnerProfile();
                profile.OwnerName = m != null ? m.OwnerName : Environment.UserName;
                profile.Templates = templates;
                vault.SaveBiometrics(profile, key);
                vault.AppendAudit("setup", "FaceProfile", "Re-enrolled Windows owner face templates", "", key);
                return new Dictionary<string, object> { { "ok", true } };
            }
        }

        public Dictionary<string, object> ToggleAppLock(Dictionary<string, object> payload)
        {
            lock (stateLock)
            {
                VaultManifest m = vault.LoadManifest();
                if (m == null) return new Dictionary<string, object> { { "ok", false }, { "error", "Not initialized" } };

                var appDict = payload["app"] as Dictionary<string, object>;
                if (appDict == null) return new Dictionary<string, object> { { "ok", false }, { "error", "Missing app" } };

                string id = appDict.ContainsKey("id") ? Convert.ToString(appDict["id"]) : "";
                string proc = appDict.ContainsKey("processName") ? Convert.ToString(appDict["processName"]) : "";
                string path = appDict.ContainsKey("executablePath") ? Convert.ToString(appDict["executablePath"]) : "";
                string name = appDict.ContainsKey("displayName") ? Convert.ToString(appDict["displayName"]) : proc;
                bool shouldLock = payload.ContainsKey("lock") && Convert.ToBoolean(payload["lock"]);

                if (WinAppGuard.IsProtectedSystemApp(proc))
                {
                    return new Dictionary<string, object> { { "ok", false }, { "error", "Critical Windows system process cannot be locked." } };
                }

                int existingIdx = -1;
                for (int i = 0; i < m.Apps.Count; i++)
                {
                    if ((!string.IsNullOrEmpty(id) && m.Apps[i].Id == id) ||
                        (!string.IsNullOrEmpty(proc) && string.Equals(m.Apps[i].ProcessName, proc, StringComparison.OrdinalIgnoreCase)))
                    {
                        existingIdx = i;
                        break;
                    }
                }

                if (shouldLock)
                {
                    if (existingIdx >= 0)
                    {
                        m.Apps[existingIdx].State = "locked";
                    }
                    else
                    {
                        var entry = new ProtectedAppEntry();
                        entry.DisplayName = name;
                        entry.ExecutablePath = path;
                        entry.ProcessName = proc;
                        entry.State = "locked";
                        m.Apps.Add(entry);
                    }
                }
                else if (existingIdx >= 0)
                {
                    m.Apps.RemoveAt(existingIdx);
                }

                vault.SaveManifest(m);
                guard.UpdateApps(m.Apps);
                return new Dictionary<string, object> { { "ok", true } };
            }
        }

        public Dictionary<string, object> LockAppsBatch(Dictionary<string, object> payload)
        {
            var rawList = payload.ContainsKey("apps") ? (payload["apps"] as System.Collections.ArrayList) : null;
            if (rawList == null || rawList.Count == 0)
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", "Select at least one app to lock." } };
            }

            int added = 0;
            string lastError = null;
            for (int i = 0; i < rawList.Count; i++)
            {
                var item = rawList[i] as Dictionary<string, object>;
                if (item == null) continue;
                Dictionary<string, object> res = ToggleAppLock(new Dictionary<string, object> { { "app", item }, { "lock", true } });
                if (res.ContainsKey("ok") && Convert.ToBoolean(res["ok"]))
                {
                    added++;
                }
                else if (res.ContainsKey("error"))
                {
                    lastError = Convert.ToString(res["error"]);
                }
            }

            if (added == 0 && !string.IsNullOrEmpty(lastError))
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", lastError } };
            }
            return new Dictionary<string, object> { { "ok", true }, { "addedCount", added } };
        }

        public Dictionary<string, object> BrowseAndAddApp()
        {
            string[] pickedFiles = null;
            uiDispatcher.Invoke((MethodInvoker)delegate
            {
                using (var dlg = new OpenFileDialog())
                {
                    dlg.Title = "Select Apps from PC (.exe, Shortcuts, or Launchers)";
                    dlg.Filter = "Windows Apps & Shortcuts (*.exe;*.lnk;*.bat;*.cmd)|*.exe;*.lnk;*.bat;*.cmd|All Files (*.*)|*.*";
                    dlg.Multiselect = true;
                    dlg.DereferenceLinks = true;
                    if (dlg.ShowDialog() == DialogResult.OK && dlg.FileNames != null && dlg.FileNames.Length > 0)
                    {
                        pickedFiles = dlg.FileNames;
                    }
                }
            });
            if (pickedFiles == null || pickedFiles.Length == 0)
            {
                return new Dictionary<string, object> { { "ok", true }, { "cancelled", true } };
            }
            return AddAndLockAppsFromPaths(pickedFiles);
        }

        public Dictionary<string, object> AddAppByPath(Dictionary<string, object> payload)
        {
            string rawPath = payload.ContainsKey("path") ? Convert.ToString(payload["path"]) : "";
            string cleaned = string.IsNullOrEmpty(rawPath) ? "" : rawPath.Trim().Trim('"');
            if (string.IsNullOrEmpty(cleaned) || !File.Exists(cleaned))
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", "Application file not found: " + rawPath } };
            }
            return AddAndLockAppsFromPaths(new string[] { cleaned });
        }

        private Dictionary<string, object> AddAndLockAppsFromPaths(string[] rawPaths)
        {
            int added = 0;
            string lastError = null;
            string selfExe = Path.GetFullPath(Application.ExecutablePath);

            for (int i = 0; i < rawPaths.Length; i++)
            {
                string resolved = ResolveAppPath(rawPaths[i]);
                if (string.IsNullOrEmpty(resolved) || !File.Exists(resolved))
                {
                    lastError = "Selected file does not exist: " + rawPaths[i];
                    continue;
                }
                if (string.Equals(Path.GetFullPath(resolved), selfExe, StringComparison.OrdinalIgnoreCase))
                {
                    lastError = "AppLock cannot lock itself.";
                    continue;
                }

                string procName = Path.GetFileNameWithoutExtension(resolved);
                if (WinAppGuard.IsProtectedSystemApp(procName) ||
                    string.Equals(procName, "AppLockWindows", StringComparison.OrdinalIgnoreCase))
                {
                    lastError = "System executable cannot be locked: " + procName;
                    continue;
                }

                RememberCustomApp(procName, resolved, procName);
                var appObj = new Dictionary<string, object>
                {
                    { "id", "" },
                    { "displayName", procName },
                    { "executablePath", resolved },
                    { "processName", procName }
                };
                Dictionary<string, object> res = ToggleAppLock(new Dictionary<string, object> { { "app", appObj }, { "lock", true } });
                if (res.ContainsKey("ok") && Convert.ToBoolean(res["ok"]))
                {
                    added++;
                }
                else if (res.ContainsKey("error"))
                {
                    lastError = Convert.ToString(res["error"]);
                }
            }

            if (added == 0 && !string.IsNullOrEmpty(lastError))
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", lastError } };
            }
            return new Dictionary<string, object> { { "ok", true }, { "addedCount", added } };
        }

        private void RememberCustomApp(string displayName, string exePath, string processName)
        {
            lock (stateLock)
            {
                VaultManifest m = vault.LoadManifest();
                if (m == null) return;
                if (m.CustomApps == null) m.CustomApps = new List<DiscoveredWindowsApp>();
                for (int i = 0; i < m.CustomApps.Count; i++)
                {
                    if (string.Equals(m.CustomApps[i].ProcessName, processName, StringComparison.OrdinalIgnoreCase))
                    {
                        m.CustomApps[i].ExecutablePath = exePath;
                        vault.SaveManifest(m);
                        return;
                    }
                }
                var custom = new DiscoveredWindowsApp();
                custom.DisplayName = displayName;
                custom.ExecutablePath = exePath;
                custom.ProcessName = processName;
                custom.Source = "Custom";
                m.CustomApps.Add(custom);
                vault.SaveManifest(m);
            }
        }

        private static string ResolveAppPath(string rawPath)
        {
            if (string.IsNullOrEmpty(rawPath)) return "";
            string cleaned = rawPath.Trim().Trim('"');
            if (!File.Exists(cleaned)) return cleaned;
            if (string.Equals(Path.GetExtension(cleaned), ".lnk", StringComparison.OrdinalIgnoreCase))
            {
                try
                {
                    Type shellType = Type.GetTypeFromProgID("WScript.Shell");
                    if (shellType != null)
                    {
                        object shell = Activator.CreateInstance(shellType);
                        object shortcut = shellType.InvokeMember(
                            "CreateShortcut",
                            System.Reflection.BindingFlags.InvokeMethod,
                            null,
                            shell,
                            new object[] { cleaned }
                        );
                        if (shortcut != null)
                        {
                            object target = shortcut.GetType().InvokeMember(
                                "TargetPath",
                                System.Reflection.BindingFlags.GetProperty,
                                null,
                                shortcut,
                                null
                            );
                            string resolved = target != null ? Convert.ToString(target) : "";
                            if (!string.IsNullOrEmpty(resolved) && File.Exists(resolved))
                            {
                                return resolved;
                            }
                        }
                    }
                }
                catch { }
            }
            return cleaned;
        }

        public Dictionary<string, object> PickAndLockFileOrFolder(bool isDirectory, bool keepShortcut)
        {
            string[] pickedItems = null;
            uiDispatcher.Invoke((MethodInvoker)delegate
            {
                if (isDirectory)
                {
                    using (var fbd = new FolderBrowserDialog())
                    {
                        fbd.Description = "Select Any Folder from Your PC to Encrypt & Lock";
                        if (fbd.ShowDialog() == DialogResult.OK && !string.IsNullOrEmpty(fbd.SelectedPath))
                        {
                            pickedItems = new string[] { fbd.SelectedPath };
                        }
                    }
                }
                else
                {
                    using (var ofd = new OpenFileDialog())
                    {
                        ofd.Title = "Select Any Files from Your PC to Encrypt & Lock";
                        ofd.Filter = "All Files (*.*)|*.*";
                        ofd.Multiselect = true;
                        if (ofd.ShowDialog() == DialogResult.OK && ofd.FileNames != null && ofd.FileNames.Length > 0)
                        {
                            pickedItems = ofd.FileNames;
                        }
                    }
                }
            });
            if (pickedItems == null || pickedItems.Length == 0)
            {
                return new Dictionary<string, object> { { "ok", true }, { "cancelled", true } };
            }
            return LockFilesOrFoldersByPathsInternal(pickedItems, keepShortcut);
        }

        public Dictionary<string, object> LockFilesByPaths(Dictionary<string, object> payload)
        {
            bool keepShortcut = !payload.ContainsKey("keepShortcut") || Convert.ToBoolean(payload["keepShortcut"]);
            string raw = payload.ContainsKey("path") ? Convert.ToString(payload["path"]) : "";
            if (string.IsNullOrEmpty(raw))
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", "Enter a file or folder path to lock." } };
            }
            string[] parts = raw.Split(new char[] { '\r', '\n', ';' }, StringSplitOptions.RemoveEmptyEntries);
            var cleaned = new List<string>();
            for (int i = 0; i < parts.Length; i++)
            {
                string p = parts[i].Trim().Trim('"');
                if (!string.IsNullOrEmpty(p)) cleaned.Add(p);
            }
            return LockFilesOrFoldersByPathsInternal(cleaned.ToArray(), keepShortcut);
        }

        private Dictionary<string, object> LockFilesOrFoldersByPathsInternal(string[] paths, bool keepShortcut)
        {
            if (paths == null || paths.Length == 0)
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", "No valid file or folder selected." } };
            }

            int lockedCount = 0;
            string lastError = null;

            lock (stateLock)
            {
                byte[] key = vault.UnwrapMasterKeyForThisPC();
                VaultManifest m = vault.LoadManifest();
                string winDir = Path.GetFullPath(Environment.GetFolderPath(Environment.SpecialFolder.Windows)).TrimEnd('\\');
                string userRoot = Path.GetFullPath(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)).TrimEnd('\\');
                string vaultRoot = Path.GetFullPath(vault.BaseDirectory).TrimEnd('\\');

                for (int i = 0; i < paths.Length; i++)
                {
                    string candidate = paths[i].Trim().Trim('"');
                    if (!File.Exists(candidate) && !Directory.Exists(candidate))
                    {
                        lastError = "File or folder not found: " + candidate;
                        continue;
                    }
                    string full = Path.GetFullPath(candidate).TrimEnd('\\');
                    if (full.Length <= 2 ||
                        string.Equals(full, winDir, StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(full, userRoot, StringComparison.OrdinalIgnoreCase) ||
                        full.StartsWith(vaultRoot, StringComparison.OrdinalIgnoreCase))
                    {
                        lastError = "Protected system or AppLock folder cannot be encrypted: " + candidate;
                        continue;
                    }

                    bool duplicate = false;
                    for (int j = 0; j < m.Files.Count; j++)
                    {
                        if (string.Equals(m.Files[j].OriginalPath, full, StringComparison.OrdinalIgnoreCase))
                        {
                            duplicate = true;
                            break;
                        }
                    }
                    if (duplicate) continue;

                    try
                    {
                        ProtectedFileEntry entry = vault.ProtectFileOrFolder(candidate, keepShortcut, key);
                        m.Files.Add(entry);
                        vault.AppendAudit("lock", entry.DisplayName, "Encrypted and locked " + entry.DisplayName, "", key);
                        lockedCount++;
                    }
                    catch (Exception ex)
                    {
                        lastError = ex.Message;
                    }
                }
                vault.SaveManifest(m);
            }

            if (lockedCount == 0 && !string.IsNullOrEmpty(lastError))
            {
                return new Dictionary<string, object> { { "ok", false }, { "error", lastError } };
            }
            return new Dictionary<string, object> { { "ok", true }, { "lockedCount", lockedCount } };
        }

        public Dictionary<string, object> UnlockAppWithFaceOrPassword(Dictionary<string, object> payload)
        {
            lock (stateLock)
            {
                string id = payload.ContainsKey("id") ? Convert.ToString(payload["id"]) : "";
                VaultManifest m = vault.LoadManifest();
                if (m == null) return new Dictionary<string, object> { { "matched", false }, { "message", "Vault uninitialized" } };

                ProtectedAppEntry target = null;
                for (int i = 0; i < m.Apps.Count; i++)
                {
                    if (m.Apps[i].Id == id) { target = m.Apps[i]; break; }
                }
                if (target == null) return new Dictionary<string, object> { { "matched", false }, { "message", "App entry not found" } };

                byte[] key = vault.UnwrapMasterKeyForThisPC();
                string message;
                bool ok = VerifyOwnerCredentials(m, key, target.DisplayName, payload, out message);
                if (!ok)
                {
                    return new Dictionary<string, object> { { "matched", false }, { "message", message } };
                }

                target.State = "unlockedRunning";
                vault.SaveManifest(m);
                guard.SuppressTemporarily(target.Id, 4);
                guard.UpdateApps(m.Apps);
                vault.AppendAudit("unlock", target.DisplayName, "Unlocked " + target.DisplayName, "", key);
                CloseOverlayIfMatching(target.Id);

                IntPtr hwnd;
                if (pendingHandles.TryGetValue(target.Id, out hwnd) && hwnd != IntPtr.Zero)
                {
                    ShowWindow(hwnd, SwRestore);
                    SetForegroundWindow(hwnd);
                }

                return new Dictionary<string, object> { { "matched", true }, { "message", message } };
            }
        }

        public Dictionary<string, object> UnlockFile(string fileId, Dictionary<string, object> payload)
        {
            lock (stateLock)
            {
                VaultManifest m = vault.LoadManifest();
                ProtectedFileEntry target = null;
                for (int i = 0; i < m.Files.Count; i++)
                {
                    if (m.Files[i].Id == fileId) { target = m.Files[i]; break; }
                }
                if (target == null) return new Dictionary<string, object> { { "matched", false }, { "message", "File entry not found" } };

                byte[] key = vault.UnwrapMasterKeyForThisPC();
                string msg;
                if (!VerifyOwnerCredentials(m, key, target.DisplayName, payload, out msg))
                {
                    return new Dictionary<string, object> { { "matched", false }, { "message", msg } };
                }

                vault.UnlockFileOrFolder(target, key);
                vault.SaveManifest(m);
                vault.AppendAudit("unlock", target.DisplayName, "Decrypted & unlocked " + target.DisplayName, "", key);

                try
                {
                    Process.Start(new ProcessStartInfo(target.OriginalPath) { UseShellExecute = true });
                }
                catch { }

                return new Dictionary<string, object> { { "matched", true }, { "message", msg } };
            }
        }

        public Dictionary<string, object> RelockFile(string fileId)
        {
            lock (stateLock)
            {
                byte[] key = vault.UnwrapMasterKeyForThisPC();
                VaultManifest m = vault.LoadManifest();
                for (int i = 0; i < m.Files.Count; i++)
                {
                    if (m.Files[i].Id == fileId)
                    {
                        vault.RelockFileOrFolder(m.Files[i], key);
                        vault.SaveManifest(m);
                        vault.AppendAudit("lock", m.Files[i].DisplayName, "Re-encrypted " + m.Files[i].DisplayName, "", key);
                        break;
                    }
                }
                return new Dictionary<string, object> { { "ok", true } };
            }
        }

        public Dictionary<string, object> RestoreFilePermanently(string fileId)
        {
            lock (stateLock)
            {
                byte[] key = vault.UnwrapMasterKeyForThisPC();
                VaultManifest m = vault.LoadManifest();
                for (int i = 0; i < m.Files.Count; i++)
                {
                    if (m.Files[i].Id == fileId)
                    {
                        vault.RestorePermanently(m.Files[i], key);
                        vault.AppendAudit("unlock", m.Files[i].DisplayName, "Permanently restored " + m.Files[i].DisplayName, "", key);
                        m.Files.RemoveAt(i);
                        vault.SaveManifest(m);
                        break;
                    }
                }
                return new Dictionary<string, object> { { "ok", true } };
            }
        }

        public Dictionary<string, object> LockAllNow()
        {
            lock (stateLock)
            {
                VaultManifest m = vault.LoadManifest();
                if (m == null) return new Dictionary<string, object> { { "ok", false } };
                byte[] key = null;
                try { key = vault.UnwrapMasterKeyForThisPC(); } catch { }

                for (int i = 0; i < m.Apps.Count; i++)
                {
                    m.Apps[i].State = "locked";
                }
                if (key != null)
                {
                    for (int i = 0; i < m.Files.Count; i++)
                    {
                        if (!string.Equals(m.Files[i].State, "locked", StringComparison.OrdinalIgnoreCase))
                        {
                            try { vault.RelockFileOrFolder(m.Files[i], key); } catch { }
                        }
                    }
                    vault.AppendAudit("lock", "AppLock", "Locked all apps and encrypted vault items", "", key);
                }

                vault.SaveManifest(m);
                guard.UpdateApps(m.Apps);
                return new Dictionary<string, object> { { "ok", true } };
            }
        }

        public Dictionary<string, object> UpdateSettings(Dictionary<string, object> payload)
        {
            lock (stateLock)
            {
                VaultManifest m = vault.LoadManifest();
                if (m == null) return new Dictionary<string, object> { { "ok", false } };
                if (payload.ContainsKey("allowFaceUnlock")) m.Settings.AllowFaceUnlock = Convert.ToBoolean(payload["allowFaceUnlock"]);
                if (payload.ContainsKey("allowPasswordUnlock")) m.Settings.AllowPasswordUnlock = Convert.ToBoolean(payload["allowPasswordUnlock"]);
                if (payload.ContainsKey("autoRelockOnAppQuit")) m.Settings.AutoRelockOnAppQuit = Convert.ToBoolean(payload["autoRelockOnAppQuit"]);
                if (payload.ContainsKey("autoRelockOnScreenLock")) m.Settings.AutoRelockOnScreenLock = Convert.ToBoolean(payload["autoRelockOnScreenLock"]);
                if (payload.ContainsKey("captureTheftPhotos")) m.Settings.CaptureTheftPhotos = Convert.ToBoolean(payload["captureTheftPhotos"]);
                vault.SaveManifest(m);
                return new Dictionary<string, object> { { "ok", true } };
            }
        }

        public Dictionary<string, object> ChangePassword(Dictionary<string, object> payload)
        {
            lock (stateLock)
            {
                string pwd = payload.ContainsKey("password") ? Convert.ToString(payload["password"]) : "";
                if (pwd.Length < 4) return new Dictionary<string, object> { { "ok", false }, { "error", "Minimum 4 characters" } };
                VaultManifest m = vault.LoadManifest();
                byte[] salt = WinCryptoVault.RandomBytes(16);
                m.PasswordSaltBase64 = Convert.ToBase64String(salt);
                m.PasswordHashBase64 = WinCryptoVault.ComputePasswordHashBase64(pwd, salt);
                vault.SaveManifest(m);
                return new Dictionary<string, object> { { "ok", true } };
            }
        }

        public Dictionary<string, object> ClearTheftPhotos()
        {
            lock (stateLock)
            {
                if (Directory.Exists(vault.TheftDirectory))
                {
                    string[] jpgs = Directory.GetFiles(vault.TheftDirectory, "*.jpg");
                    for (int i = 0; i < jpgs.Length; i++)
                    {
                        try { File.Delete(jpgs[i]); } catch { }
                    }
                }
                return new Dictionary<string, object> { { "ok", true } };
            }
        }

        public Dictionary<string, object> ClearAuditEvents()
        {
            lock (stateLock)
            {
                try
                {
                    byte[] key = vault.UnwrapMasterKeyForThisPC();
                    vault.SaveAuditEvents(new List<AuditEvent>(), key);
                }
                catch { }
                return new Dictionary<string, object> { { "ok", true } };
            }
        }

        public byte[] ReadTheftPhoto(string filename, out string contentType)
        {
            contentType = "image/jpeg";
            if (string.IsNullOrEmpty(filename) || filename.Contains("/") || filename.Contains("\\") || filename.Contains(".."))
            {
                return null;
            }
            string p = Path.Combine(vault.TheftDirectory, filename);
            return File.Exists(p) ? File.ReadAllBytes(p) : null;
        }

        private bool VerifyOwnerCredentials(
            VaultManifest m,
            byte[] key,
            string targetName,
            Dictionary<string, object> payload,
            out string message)
        {
            EnrolledOwnerProfile profile = vault.LoadBiometrics(key);
            bool hasFaceTemplates = profile != null && profile.Templates != null && profile.Templates.Count > 0;
            bool allowPwd = (m.Settings == null || m.Settings.AllowPasswordUnlock) || !hasFaceTemplates;

            if (payload.ContainsKey("password") && allowPwd)
            {
                string candidate = Convert.ToString(payload["password"]);
                if (WinCryptoVault.VerifyPassword(candidate, m.PasswordSaltBase64, m.PasswordHashBase64))
                {
                    message = "Unlocked with AppLock Password";
                    return true;
                }
                vault.AppendAudit("intruder", targetName, "Incorrect password on " + targetName, "", key);
                message = "Incorrect AppLock Password.";
                return false;
            }

            if (payload.ContainsKey("faceImageBase64") && (m.Settings == null || m.Settings.AllowFaceUnlock))
            {
                if (!hasFaceTemplates)
                {
                    message = "No owner face profile enrolled on this PC (set up without camera). Unlock with AppLock Password or enroll a face when a camera is connected.";
                    return false;
                }
                byte[] img = DecodeBase64Safe(Convert.ToString(payload["faceImageBase64"]));
                double thresh = (m.Settings != null && m.Settings.MatchThreshold > 0.5) ? m.Settings.MatchThreshold : 0.78;
                BestFaceEvaluation eval = WinBiometrics.EvaluateImageBytes(img, profile, thresh);
                if (eval.Match != null && eval.Match.Matched)
                {
                    message = string.Format("Owner verified ({0}%)", (int)(eval.Match.SimilarityScore * 100));
                    return true;
                }

                string photoPath = "";
                if (m.Settings == null || m.Settings.CaptureTheftPhotos)
                {
                    photoPath = vault.SaveTheftPhoto(img, targetName, "facemismatch");
                }
                int pct = eval.Match != null ? (int)(eval.Match.SimilarityScore * 100) : 0;
                vault.AppendAudit("intruder", targetName, string.Format("Rejected unrecognized face on {0} ({1}%)", targetName, pct), photoPath, key);
                message = string.Format("Unrecognized face rejected ({0}%). Only owner face can unlock.", pct);
                return false;
            }

            message = "Face Recognition or AppLock Password required.";
            return false;
        }

        private static List<EnrolledFaceTemplate> ParseSampleTemplates(Dictionary<string, object> payload)
        {
            var templates = new List<EnrolledFaceTemplate>();
            if (!payload.ContainsKey("samples")) return templates;
            var rawList = payload["samples"] as System.Collections.ArrayList;
            if (rawList == null) return templates;

            for (int i = 0; i < rawList.Count; i++)
            {
                var item = rawList[i] as Dictionary<string, object>;
                if (item == null) continue;
                string pose = item.ContainsKey("poseLabel") ? Convert.ToString(item["poseLabel"]) : ("Pose " + (i + 1));
                byte[] img = DecodeBase64Safe(item.ContainsKey("faceImageBase64") ? Convert.ToString(item["faceImageBase64"]) : "");
                List<FaceAnalysisResult> faces = WinBiometrics.AnalyzeAllFaces(img);
                if (faces.Count == 0) continue;

                var tpl = new EnrolledFaceTemplate();
                tpl.PoseLabel = pose;
                tpl.TextureDescriptor = faces[0].TextureDescriptor;
                tpl.AppearanceDescriptor = faces[0].AppearanceDescriptor;
                tpl.GeometricDescriptor = faces[0].GeometricDescriptor;
                templates.Add(tpl);
            }
            return templates;
        }

        private static byte[] DecodeBase64Safe(string b64)
        {
            if (string.IsNullOrEmpty(b64)) return new byte[0];
            try { return Convert.FromBase64String(b64); } catch { return new byte[0]; }
        }

        public void Dispose()
        {
            guard.Dispose();
            if (server != null) server.Stop();
            if (trayIcon != null) trayIcon.Dispose();
        }
    }
}
