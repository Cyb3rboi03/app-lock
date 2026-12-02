using System;
using System.Collections.Generic;

namespace AppLockWindows
{
    public enum VaultItemState
    {
        Locked = 0,
        UnlockedRunning = 1
    }

    [Serializable]
    public sealed class VaultSettings
    {
        public bool AllowFaceUnlock { get; set; }
        public bool AllowPasswordUnlock { get; set; }
        public bool AutoRelockOnAppQuit { get; set; }
        public bool AutoRelockOnScreenLock { get; set; }
        public bool CaptureTheftPhotos { get; set; }
        public bool EnableMobileMonitor { get; set; }
        public int MobileMonitorPort { get; set; }
        public string MobileAccessToken { get; set; }
        public double MatchThreshold { get; set; }

        public VaultSettings()
        {
            AllowFaceUnlock = true;
            AllowPasswordUnlock = true;
            AutoRelockOnAppQuit = true;
            AutoRelockOnScreenLock = true;
            CaptureTheftPhotos = true;
            EnableMobileMonitor = false;
            MobileMonitorPort = 8755;
            MobileAccessToken = "";
            MatchThreshold = 0.78;
        }
    }

    [Serializable]
    public sealed class ProtectedAppEntry
    {
        public string Id { get; set; }
        public string DisplayName { get; set; }
        public string ExecutablePath { get; set; }
        public string ProcessName { get; set; }
        public string State { get; set; }
        public string AddedAt { get; set; }

        public ProtectedAppEntry()
        {
            Id = Guid.NewGuid().ToString();
            DisplayName = "";
            ExecutablePath = "";
            ProcessName = "";
            State = "locked";
            AddedAt = DateTime.UtcNow.ToString("o");
        }
    }

    [Serializable]
    public sealed class ProtectedFileEntry
    {
        public string Id { get; set; }
        public string DisplayName { get; set; }
        public string OriginalPath { get; set; }
        public string VaultFileName { get; set; }
        public bool IsDirectory { get; set; }
        public bool KeepShortcut { get; set; }
        public string State { get; set; }
        public string AddedAt { get; set; }

        public ProtectedFileEntry()
        {
            Id = Guid.NewGuid().ToString();
            DisplayName = "";
            OriginalPath = "";
            VaultFileName = "";
            IsDirectory = false;
            KeepShortcut = true;
            State = "locked";
            AddedAt = DateTime.UtcNow.ToString("o");
        }
    }

    [Serializable]
    public sealed class DiscoveredWindowsApp
    {
        public string DisplayName { get; set; }
        public string ExecutablePath { get; set; }
        public string ProcessName { get; set; }
        public string Source { get; set; }

        public DiscoveredWindowsApp()
        {
            DisplayName = "";
            ExecutablePath = "";
            ProcessName = "";
            Source = "";
        }
    }

    [Serializable]
    public sealed class EnrolledFaceTemplate
    {
        public string PoseLabel { get; set; }
        public double[] TextureDescriptor { get; set; }
        public double[] AppearanceDescriptor { get; set; }
        public double[] GeometricDescriptor { get; set; }

        public EnrolledFaceTemplate()
        {
            PoseLabel = "Center";
            TextureDescriptor = new double[0];
            AppearanceDescriptor = new double[0];
            GeometricDescriptor = new double[0];
        }
    }

    [Serializable]
    public sealed class EnrolledOwnerProfile
    {
        public string OwnerName { get; set; }
        public string EnrolledAt { get; set; }
        public List<EnrolledFaceTemplate> Templates { get; set; }

        public EnrolledOwnerProfile()
        {
            OwnerName = Environment.UserName;
            EnrolledAt = DateTime.UtcNow.ToString("o");
            Templates = new List<EnrolledFaceTemplate>();
        }
    }

    [Serializable]
    public sealed class AuditEvent
    {
        public string Id { get; set; }
        public string Kind { get; set; }
        public string AppName { get; set; }
        public string Detail { get; set; }
        public string PhotoPath { get; set; }
        public string Timestamp { get; set; }

        public AuditEvent()
        {
            Id = Guid.NewGuid().ToString();
            Kind = "info";
            AppName = "";
            Detail = "";
            PhotoPath = "";
            Timestamp = DateTime.UtcNow.ToString("o");
        }
    }

    [Serializable]
    public sealed class VaultManifest
    {
        public int Version { get; set; }
        public string MachineName { get; set; }
        public string HardwareBindingId { get; set; }
        public string OwnerName { get; set; }
        public string DeviceWrappedKeyBase64 { get; set; }
        public string RecoverySaltBase64 { get; set; }
        public string RecoveryWrappedKeyBase64 { get; set; }
        public string PasswordSaltBase64 { get; set; }
        public string PasswordHashBase64 { get; set; }
        public VaultSettings Settings { get; set; }
        public List<ProtectedAppEntry> Apps { get; set; }
        public List<ProtectedFileEntry> Files { get; set; }
        public List<DiscoveredWindowsApp> CustomApps { get; set; }

        public VaultManifest()
        {
            Version = 1;
            MachineName = Environment.MachineName;
            HardwareBindingId = "";
            OwnerName = Environment.UserName;
            DeviceWrappedKeyBase64 = "";
            RecoverySaltBase64 = "";
            RecoveryWrappedKeyBase64 = "";
            PasswordSaltBase64 = "";
            PasswordHashBase64 = "";
            Settings = new VaultSettings();
            Apps = new List<ProtectedAppEntry>();
            Files = new List<ProtectedFileEntry>();
            CustomApps = new List<DiscoveredWindowsApp>();
        }
    }
}
