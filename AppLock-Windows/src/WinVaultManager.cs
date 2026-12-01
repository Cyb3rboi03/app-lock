using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace AppLockWindows
{
    public sealed class WinVaultManager
    {
        public string BaseDirectory { get; private set; }
        public string VaultDirectory { get; private set; }
        public string TheftDirectory { get; private set; }
        public string ManifestPath { get; private set; }
        public string BiometricsPath { get; private set; }
        public string AuditLogPath { get; private set; }

        private readonly object ioLock = new object();

        public WinVaultManager()
        {
            string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            BaseDirectory = Path.Combine(localAppData, "AppLockWindows");
            VaultDirectory = Path.Combine(BaseDirectory, "Vault");
            string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
            TheftDirectory = !string.IsNullOrEmpty(desktop) && Directory.Exists(desktop)
                ? Path.Combine(desktop, "theft")
                : Path.Combine(BaseDirectory, "theft");
            ManifestPath = Path.Combine(BaseDirectory, "manifest.json");
            BiometricsPath = Path.Combine(BaseDirectory, "biometrics.enc");
            AuditLogPath = Path.Combine(BaseDirectory, "audit.enc");
        }

        public bool IsInitialized
        {
            get { return File.Exists(ManifestPath) && File.Exists(BiometricsPath); }
        }

        public void EnsureDirectories()
        {
            Directory.CreateDirectory(BaseDirectory);
            Directory.CreateDirectory(VaultDirectory);
            Directory.CreateDirectory(TheftDirectory);
        }

        public byte[] SetupVault(
            string ownerName,
            string appLockPassword,
            string recoveryPassphrase,
            List<EnrolledFaceTemplate> templates,
            out VaultManifest createdManifest)
        {
            return SetupVault(ownerName, appLockPassword, recoveryPassphrase, templates, true, out createdManifest);
        }

        public byte[] SetupVault(
            string ownerName,
            string appLockPassword,
            string recoveryPassphrase,
            List<EnrolledFaceTemplate> templates,
            bool cameraAvailable,
            out VaultManifest createdManifest)
        {
            if (string.IsNullOrEmpty(appLockPassword) || appLockPassword.Length < 4)
            {
                throw new ArgumentException("App Lock password must be at least 4 characters.");
            }
            if (string.IsNullOrEmpty(recoveryPassphrase) || recoveryPassphrase.Length < 8)
            {
                throw new ArgumentException("Recovery passphrase must be at least 8 characters.");
            }
            if (templates == null)
            {
                templates = new List<EnrolledFaceTemplate>();
            }
            if (cameraAvailable && templates.Count == 0)
            {
                throw new ArgumentException("Camera detected on this PC: at least one enrolled owner face angle is required.");
            }

            EnsureDirectories();
            byte[] masterKey = WinCryptoVault.RandomBytes(32);
            byte[] deviceWrapped = WinCryptoVault.WrapKeyWithWindowsDPAPI(masterKey);
            byte[] recSalt;
            byte[] recWrapped = WinCryptoVault.WrapKeyWithPassphrase(masterKey, recoveryPassphrase, out recSalt);
            byte[] pwdSalt = WinCryptoVault.RandomBytes(16);
            string pwdHash = WinCryptoVault.ComputePasswordHashBase64(appLockPassword, pwdSalt);

            var manifest = new VaultManifest();
            manifest.OwnerName = string.IsNullOrEmpty(ownerName) ? Environment.UserName : ownerName.Trim();
            manifest.HardwareBindingId = WinCryptoVault.GetWindowsBindingId();
            manifest.DeviceWrappedKeyBase64 = Convert.ToBase64String(deviceWrapped);
            manifest.RecoverySaltBase64 = Convert.ToBase64String(recSalt);
            manifest.RecoveryWrappedKeyBase64 = Convert.ToBase64String(recWrapped);
            manifest.PasswordSaltBase64 = Convert.ToBase64String(pwdSalt);
            manifest.PasswordHashBase64 = pwdHash;
            manifest.Settings.AllowFaceUnlock = true;
            manifest.Settings.AllowPasswordUnlock = true;
            manifest.Settings.MobileAccessToken = WinCryptoVault.GenerateHexToken(24);

            var profile = new EnrolledOwnerProfile();
            profile.OwnerName = manifest.OwnerName;
            profile.Templates = templates;

            SaveManifest(manifest);
            SaveBiometrics(profile, masterKey);
            SaveAuditEvents(new List<AuditEvent>(), masterKey);

            createdManifest = manifest;
            return masterKey;
        }

        public byte[] UnwrapMasterKeyForThisPC()
        {
            VaultManifest m = LoadManifest();
            if (m == null || string.IsNullOrEmpty(m.DeviceWrappedKeyBase64))
            {
                throw new InvalidOperationException("Vault is not initialized.");
            }
            byte[] wrapped = Convert.FromBase64String(m.DeviceWrappedKeyBase64);
            return WinCryptoVault.UnwrapKeyWithWindowsDPAPI(wrapped);
        }

        public byte[] UnwrapMasterKeyWithRecovery(string passphrase)
        {
            VaultManifest m = LoadManifest();
            byte[] salt = Convert.FromBase64String(m.RecoverySaltBase64);
            byte[] wrapped = Convert.FromBase64String(m.RecoveryWrappedKeyBase64);
            return WinCryptoVault.UnwrapKeyWithPassphrase(wrapped, passphrase, salt);
        }

        public VaultManifest LoadManifest()
        {
            lock (ioLock)
            {
                if (!File.Exists(ManifestPath))
                {
                    return null;
                }
                string raw = File.ReadAllText(ManifestPath, Encoding.UTF8);
                return WinCryptoVault.DeserializeJson<VaultManifest>(raw);
            }
        }

        public void SaveManifest(VaultManifest manifest)
        {
            lock (ioLock)
            {
                EnsureDirectories();
                string json = WinCryptoVault.SerializeJson(manifest);
                string tmp = ManifestPath + ".tmp";
                File.WriteAllText(tmp, json, Encoding.UTF8);
                if (File.Exists(ManifestPath))
                {
                    File.Delete(ManifestPath);
                }
                File.Move(tmp, ManifestPath);
            }
        }

        public EnrolledOwnerProfile LoadBiometrics(byte[] masterKey)
        {
            lock (ioLock)
            {
                if (!File.Exists(BiometricsPath)) return null;
                byte[] enc = File.ReadAllBytes(BiometricsPath);
                byte[] dec = WinCryptoVault.DecryptBytes(enc, masterKey);
                string json = Encoding.UTF8.GetString(dec);
                return WinCryptoVault.DeserializeJson<EnrolledOwnerProfile>(json);
            }
        }

        public void SaveBiometrics(EnrolledOwnerProfile profile, byte[] masterKey)
        {
            lock (ioLock)
            {
                EnsureDirectories();
                string json = WinCryptoVault.SerializeJson(profile);
                byte[] enc = WinCryptoVault.EncryptBytes(Encoding.UTF8.GetBytes(json), masterKey);
                File.WriteAllBytes(BiometricsPath, enc);
            }
        }

        public List<AuditEvent> LoadAuditEvents(byte[] masterKey)
        {
            lock (ioLock)
            {
                if (!File.Exists(AuditLogPath)) return new List<AuditEvent>();
                try
                {
                    byte[] enc = File.ReadAllBytes(AuditLogPath);
                    byte[] dec = WinCryptoVault.DecryptBytes(enc, masterKey);
                    var items = WinCryptoVault.DeserializeJson<List<AuditEvent>>(Encoding.UTF8.GetString(dec));
                    return items ?? new List<AuditEvent>();
                }
                catch
                {
                    return new List<AuditEvent>();
                }
            }
        }

        public void SaveAuditEvents(List<AuditEvent> events, byte[] masterKey)
        {
            lock (ioLock)
            {
                EnsureDirectories();
                if (events.Count > 250)
                {
                    events = events.GetRange(0, 250);
                }
                string json = WinCryptoVault.SerializeJson(events);
                byte[] enc = WinCryptoVault.EncryptBytes(Encoding.UTF8.GetBytes(json), masterKey);
                File.WriteAllBytes(AuditLogPath, enc);
            }
        }

        public void AppendAudit(string kind, string appName, string detail, string photoPath, byte[] masterKey)
        {
            if (masterKey == null) return;
            lock (ioLock)
            {
                List<AuditEvent> list = LoadAuditEvents(masterKey);
                var ev = new AuditEvent();
                ev.Kind = kind;
                ev.AppName = appName ?? "";
                ev.Detail = detail ?? "";
                ev.PhotoPath = photoPath ?? "";
                ev.Timestamp = DateTime.UtcNow.ToString("o");
                list.Insert(0, ev);
                SaveAuditEvents(list, masterKey);
            }
        }

        public string SaveTheftPhoto(byte[] jpegBytes, string targetName, string reasonTag)
        {
            if (jpegBytes == null || jpegBytes.Length < 64) return "";
            try
            {
                EnsureDirectories();
                string safeName = SanitizeFileName(targetName);
                string stamp = DateTime.Now.ToString("yyyyMMdd-HHmmss");
                string fileName = string.Format("theft-{0}-{1}-{2}.jpg", safeName, reasonTag, stamp);
                string full = Path.Combine(TheftDirectory, fileName);
                File.WriteAllBytes(full, jpegBytes);
                return full;
            }
            catch
            {
                return "";
            }
        }

        public ProtectedFileEntry ProtectFileOrFolder(string sourcePath, bool keepShortcut, byte[] masterKey)
        {
            string fullPath = Path.GetFullPath(sourcePath);
            bool isDir = Directory.Exists(fullPath);
            bool isFile = File.Exists(fullPath);
            if (!isDir && !isFile)
            {
                throw new FileNotFoundException("Selected file or folder does not exist.", fullPath);
            }

            EnsureDirectories();
            byte[] payload = isDir ? WinCryptoVault.PackDirectory(fullPath) : File.ReadAllBytes(fullPath);
            byte[] encrypted = WinCryptoVault.EncryptBytes(payload, masterKey);

            string id = Guid.NewGuid().ToString();
            string vaultName = id + ".alwvault";
            string vaultPath = Path.Combine(VaultDirectory, vaultName);
            File.WriteAllBytes(vaultPath, encrypted);

            if (isDir)
            {
                Directory.Delete(fullPath, true);
            }
            else
            {
                File.Delete(fullPath);
            }

            if (keepShortcut)
            {
                WriteShortcutLauncher(fullPath, id);
            }

            var entry = new ProtectedFileEntry();
            entry.Id = id;
            entry.DisplayName = Path.GetFileName(fullPath);
            entry.OriginalPath = fullPath;
            entry.VaultFileName = vaultName;
            entry.IsDirectory = isDir;
            entry.KeepShortcut = keepShortcut;
            entry.State = "locked";
            return entry;
        }

        public void UnlockFileOrFolder(ProtectedFileEntry entry, byte[] masterKey)
        {
            if (entry == null) return;
            string vaultPath = Path.Combine(VaultDirectory, entry.VaultFileName);
            if (!File.Exists(vaultPath))
            {
                throw new FileNotFoundException("Encrypted vault payload missing.", vaultPath);
            }

            byte[] encrypted = File.ReadAllBytes(vaultPath);
            byte[] plain = WinCryptoVault.DecryptBytes(encrypted, masterKey);

            string shortcutPath = ShortcutPathFor(entry.OriginalPath);
            if (File.Exists(shortcutPath))
            {
                try { File.Delete(shortcutPath); } catch { }
            }

            if (entry.IsDirectory)
            {
                if (Directory.Exists(entry.OriginalPath))
                {
                    Directory.Delete(entry.OriginalPath, true);
                }
                WinCryptoVault.UnpackDirectory(plain, entry.OriginalPath);
            }
            else
            {
                string parent = Path.GetDirectoryName(entry.OriginalPath);
                if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                File.WriteAllBytes(entry.OriginalPath, plain);
            }
            entry.State = "unlocked";
        }

        public void RelockFileOrFolder(ProtectedFileEntry entry, byte[] masterKey)
        {
            if (entry == null) return;
            string vaultPath = Path.Combine(VaultDirectory, entry.VaultFileName);
            bool existsOnDisk = entry.IsDirectory ? Directory.Exists(entry.OriginalPath) : File.Exists(entry.OriginalPath);

            if (existsOnDisk)
            {
                byte[] updated = entry.IsDirectory
                    ? WinCryptoVault.PackDirectory(entry.OriginalPath)
                    : File.ReadAllBytes(entry.OriginalPath);
                byte[] encrypted = WinCryptoVault.EncryptBytes(updated, masterKey);
                File.WriteAllBytes(vaultPath, encrypted);

                if (entry.IsDirectory)
                {
                    Directory.Delete(entry.OriginalPath, true);
                }
                else
                {
                    File.Delete(entry.OriginalPath);
                }
            }

            if (entry.KeepShortcut)
            {
                WriteShortcutLauncher(entry.OriginalPath, entry.Id);
            }
            entry.State = "locked";
        }

        public void RestorePermanently(ProtectedFileEntry entry, byte[] masterKey)
        {
            if (entry == null) return;
            if (string.Equals(entry.State, "locked", StringComparison.OrdinalIgnoreCase))
            {
                UnlockFileOrFolder(entry, masterKey);
            }
            string vaultPath = Path.Combine(VaultDirectory, entry.VaultFileName);
            if (File.Exists(vaultPath))
            {
                try { File.Delete(vaultPath); } catch { }
            }
            string shortcutPath = ShortcutPathFor(entry.OriginalPath);
            if (File.Exists(shortcutPath))
            {
                try { File.Delete(shortcutPath); } catch { }
            }
        }

        private static string ShortcutPathFor(string originalPath)
        {
            return originalPath + ".applock.cmd";
        }

        private static void WriteShortcutLauncher(string originalPath, string id)
        {
            string exePath = System.Diagnostics.Process.GetCurrentProcess().MainModule.FileName;
            string cmdPath = ShortcutPathFor(originalPath);
            string parent = Path.GetDirectoryName(cmdPath);
            if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
            string script = string.Format(
                "@echo off\r\nstart \"\" \"{0}\" --open-file \"{1}\"\r\n",
                exePath,
                id
            );
            File.WriteAllText(cmdPath, script, Encoding.ASCII);
        }

        private static string SanitizeFileName(string input)
        {
            if (string.IsNullOrEmpty(input)) return "item";
            var sb = new StringBuilder(input.Length);
            for (int i = 0; i < input.Length; i++)
            {
                char c = input[i];
                if (char.IsLetterOrDigit(c) || c == '-' || c == '_')
                {
                    sb.Append(c);
                }
            }
            string res = sb.ToString();
            return string.IsNullOrEmpty(res) ? "item" : res;
        }
    }
}
