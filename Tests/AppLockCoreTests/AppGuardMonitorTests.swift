import Foundation
import Testing
@testable import AppLockCore

private struct MockGuardHardwareIdentity: HardwareIdentityProvider {
    func platformUUID() throws -> String { "TEST-GUARD-MAC-UUID" }
    func platformUUIDHash() throws -> String { "test-guard-mac-hash" }
}

@Suite("Mobile-Style App Guard & Instant Lock")
struct AppGuardMonitorTests {
    @Test("AppGuardMonitor intercepts locked app launch, suppresses duplicate prompt, unlocks, and relocks on quit/sleep")
    func guardLifecycleStateMachine() {
        let monitor = AppGuardMonitor()
        let record = LockedAppRecord(
            displayName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            originalPath: "/Applications/Safari.app",
            vaultFileName: "",
            lockMode: .instantGuard,
            originalSizeBytes: 0,
            encryptedSizeBytes: 0,
            plaintextArchiveSHA256: "",
            needsAdminPrivileges: false
        )
        monitor.updateGuardedApps([record])

        // Non-guarded app is ignored
        #expect(monitor.evaluateActivation(bundleIdentifier: "com.apple.Finder", pid: 101) == .ignore)

        // First launch/activation of guarded app prompts unlock
        let first = monitor.evaluateActivation(bundleIdentifier: "com.apple.Safari", pid: 555)
        #expect(first == .promptUnlock(appID: record.id, bundleIdentifier: "com.apple.Safari", pid: 555))

        // Duplicate activation while prompt is active is ignored
        #expect(monitor.evaluateActivation(bundleIdentifier: "com.apple.Safari", pid: 555) == .ignore)

        // Unlocking marks session active
        monitor.markUnlocked(bundleIdentifier: "com.apple.Safari", appPath: record.originalPath, activateInWorkspace: false)
        #expect(monitor.isCurrentlyUnlocked(bundleIdentifier: "com.apple.Safari"))
        #expect(monitor.evaluateActivation(bundleIdentifier: "com.apple.Safari", pid: 555) == .alreadyUnlocked)

        // Quitting app relocks automatically
        let terminated = monitor.handleApplicationTerminated(bundleIdentifier: "com.apple.Safari")
        #expect(terminated?.id == record.id)
        #expect(!monitor.isCurrentlyUnlocked(bundleIdentifier: "com.apple.Safari"))

        // Next open prompts again
        let second = monitor.evaluateActivation(bundleIdentifier: "com.apple.Safari", pid: 777)
        #expect(second == .promptUnlock(appID: record.id, bundleIdentifier: "com.apple.Safari", pid: 777))

        // Cancelling clears prompt state so a later launch prompts again
        monitor.cancelPrompt(bundleIdentifier: "com.apple.Safari", terminateBlockedProcess: false)
        monitor.markUnlocked(bundleIdentifier: "com.apple.Safari", appPath: record.originalPath, activateInWorkspace: false)
        _ = monitor.relockAll(hideRunning: false)
        #expect(!monitor.isCurrentlyUnlocked(bundleIdentifier: "com.apple.Safari"))

        // Single-app relock on window close / hide only locks that app without unlocking/affecting other apps
        let notes = LockedAppRecord(
            displayName: "Notes",
            bundleIdentifier: "com.apple.Notes",
            originalPath: "/System/Applications/Notes.app",
            vaultFileName: "",
            lockMode: .instantGuard,
            originalSizeBytes: 0,
            encryptedSizeBytes: 0,
            plaintextArchiveSHA256: "",
            needsAdminPrivileges: false
        )
        monitor.updateGuardedApps([record, notes])
        monitor.markUnlocked(bundleIdentifier: "com.apple.Safari", appPath: record.originalPath, activateInWorkspace: false)
        monitor.markUnlocked(bundleIdentifier: "com.apple.Notes", appPath: notes.originalPath, activateInWorkspace: false)
        let relockedSafari = monitor.relockApp(bundleIdentifier: "com.apple.Safari", hideOrTerminate: false)
        #expect(relockedSafari?.id == record.id)
        #expect(!monitor.isCurrentlyUnlocked(bundleIdentifier: "com.apple.Safari"))
        #expect(monitor.isCurrentlyUnlocked(bundleIdentifier: "com.apple.Notes"))

        // Freshly unlocked app must stay unlocked during initial cold-launch grace period before its PID/window appears
        monitor.markUnlocked(bundleIdentifier: "com.apple.Safari", appPath: record.originalPath, activateInWorkspace: false)
        monitor.evaluateUnlockedWindowsSnapshot(runningBundleIDs: [:], visiblePIDs: [], now: Date().addingTimeInterval(2.0))
        #expect(monitor.isCurrentlyUnlocked(bundleIdentifier: "com.apple.Safari"))

        // Once a window was seen and then closed, it locks immediately
        monitor.evaluateUnlockedWindowsSnapshot(runningBundleIDs: ["com.apple.Safari": 555], visiblePIDs: [555], now: Date().addingTimeInterval(2.5))
        #expect(monitor.isCurrentlyUnlocked(bundleIdentifier: "com.apple.Safari"))
        monitor.evaluateUnlockedWindowsSnapshot(runningBundleIDs: ["com.apple.Safari": 555], visiblePIDs: [], now: Date().addingTimeInterval(3.0))
        #expect(!monitor.isCurrentlyUnlocked(bundleIdentifier: "com.apple.Safari"))

        // If the app exits or exceeds launch grace period without appearing, it also locks automatically
        monitor.markUnlocked(bundleIdentifier: "com.apple.Safari", appPath: record.originalPath, activateInWorkspace: false)
        monitor.evaluateUnlockedWindowsSnapshot(runningBundleIDs: [:], visiblePIDs: [], now: Date().addingTimeInterval(9.0))
        #expect(!monitor.isCurrentlyUnlocked(bundleIdentifier: "com.apple.Safari"))
    }

    @Test("Switching apps, hiding, Spaces, or background running never falsely relocks an unlocked app")
    func switchAndMultiSpacePreservation() {
        let monitor = AppGuardMonitor()
        let record = LockedAppRecord(
            displayName: "WhatsApp",
            bundleIdentifier: "net.whatsapp.WhatsApp",
            originalPath: "/Applications/WhatsApp.app",
            vaultFileName: "",
            lockMode: .instantGuard,
            originalSizeBytes: 0,
            encryptedSizeBytes: 0,
            plaintextArchiveSHA256: "",
            needsAdminPrivileges: false
        )
        monitor.updateGuardedApps([record])

        // Real window in another Space (isOnscreen = false) is recognized as open; menu bars and offscreen 500x500 stubs are excluded
        #expect(AppGuardMonitor.isStandardApplicationWindow(bounds: CGRect(x: 215, y: 38, width: 1495, height: 1074), layer: 0, alpha: 1.0, isOnscreen: false))
        #expect(!AppGuardMonitor.isStandardApplicationWindow(bounds: CGRect(x: 0, y: 0, width: 1710, height: 38), layer: 0, alpha: 1.0, isOnscreen: false))
        #expect(!AppGuardMonitor.isStandardApplicationWindow(bounds: CGRect(x: 0, y: 612, width: 500, height: 500), layer: 0, alpha: 1.0, isOnscreen: false))
        #expect(!AppGuardMonitor.isStandardApplicationWindow(bounds: CGRect(x: 0, y: 612, width: 64, height: 64), layer: 0, alpha: 1.0, isOnscreen: false))

        // 1. Switching to another app / hiding (Cmd+H / Stage Manager) must keep the unlocked app unlocked
        monitor.markUnlocked(bundleIdentifier: "net.whatsapp.WhatsApp", appPath: record.originalPath, activateInWorkspace: false)
        monitor.evaluateUnlockedWindowsSnapshot(runningBundleIDs: ["net.whatsapp.WhatsApp": 901], visiblePIDs: [901], now: Date().addingTimeInterval(1.0))
        monitor.evaluateUnlockedWindowsSnapshot(runningBundleIDs: ["net.whatsapp.WhatsApp": 901], visiblePIDs: [], hiddenBundleIDs: ["net.whatsapp.WhatsApp"], now: Date().addingTimeInterval(2.0))
        #expect(monitor.isCurrentlyUnlocked(bundleIdentifier: "net.whatsapp.WhatsApp"))

        // 2. A running background/menu-bar/helper app that hasn't registered a main-PID window stays unlocked past 8s while running
        monitor.markUnlocked(bundleIdentifier: "net.whatsapp.WhatsApp", appPath: record.originalPath, activateInWorkspace: false)
        monitor.evaluateUnlockedWindowsSnapshot(runningBundleIDs: ["net.whatsapp.WhatsApp": 902], visiblePIDs: [], now: Date().addingTimeInterval(15.0))
        #expect(monitor.isCurrentlyUnlocked(bundleIdentifier: "net.whatsapp.WhatsApp"))

        // 3. Disabling autoRelockOnAppQuit keeps the unlocked session open even when windows disappear or exit
        monitor.setAutoRelockOnAppQuit(false)
        monitor.evaluateUnlockedWindowsSnapshot(runningBundleIDs: ["net.whatsapp.WhatsApp": 902], visiblePIDs: [902], now: Date().addingTimeInterval(16.0))
        monitor.evaluateUnlockedWindowsSnapshot(runningBundleIDs: [:], visiblePIDs: [], now: Date().addingTimeInterval(17.0))
        #expect(monitor.isCurrentlyUnlocked(bundleIdentifier: "net.whatsapp.WhatsApp"))
    }

    @Test("Instant Guard lock, unlock, password change, and removal work on SIP-flagged apps")
    func instantGuardInVaultManager() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-instant-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dummySystemApp = root.appendingPathComponent("Safari.app")
        let contents = dummySystemApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleName": "Safari", "CFBundleIdentifier": "com.apple.Safari"]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))

        let vault = VaultManager(
            baseDirectory: root.appendingPathComponent("Vault", isDirectory: true),
            secretStore: InMemorySecretStore(),
            hardwareIdentity: MockGuardHardwareIdentity()
        )
        _ = try vault.initializeVault(
            ownerName: "Owner",
            recoveryPassphrase: "1234",
            templates: [EnrolledFaceTemplate(poseLabel: "Center", coreMLEmbedding: nil, visionFeaturePrint: [1.0], geometricDescriptor: [1.0])],
            engineKind: "Unit Test"
        )
        let key = try vault.unwrapMasterKeyForThisLaptop()

        // Mark as system-protected (like Safari): instantGuard should still succeed!
        let app = DiscoveredApp(
            name: "Safari",
            bundleIdentifier: "com.apple.Safari",
            version: "18.0",
            path: dummySystemApp.path,
            iconPath: nil,
            sizeBytes: 1024,
            isSystemProtected: true,
            isSelfApp: false,
            isAlreadyStub: false,
            needsAdminPrivileges: false,
            protectionReason: "macOS system app"
        )

        let record = try vault.lockApp(app, mode: .instantGuard, masterKey: key)
        #expect(record.lockMode == .instantGuard)
        #expect(FileManager.default.fileExists(atPath: dummySystemApp.path))

        // Unlock with 4-digit PIN works and can be updated
        let pinKey = try vault.unwrapMasterKeyWithRecoveryPassphrase("1234", rebindDeviceSlot: false)
        _ = try vault.updateAppLockPassword(newPassphrase: "9876", masterKey: pinKey)
        #expect(throws: (any Error).self) {
            try vault.unwrapMasterKeyWithRecoveryPassphrase("1234", rebindDeviceSlot: false)
        }
        _ = try vault.unwrapMasterKeyWithRecoveryPassphrase("9876", rebindDeviceSlot: false)

        // Remove lock cleans manifest entry without removing original app
        try vault.restoreAppPermanently(id: record.id, masterKey: key)
        #expect(try vault.loadManifest().apps.isEmpty)
        #expect(FileManager.default.fileExists(atPath: dummySystemApp.path))
    }
}
