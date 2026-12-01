import AppKit
import CryptoKit
import Foundation

/// Coordinates encrypted app storage, hardware-bound key slots, biometric templates, audit logs,
/// stub installation, runtime launching, and automatic re-locking.
public final class VaultManager: @unchecked Sendable {
    public let baseDirectory: URL
    public let vaultDirectory: URL
    public let runtimeDirectory: URL
    public let iconsDirectory: URL
    public let modelsDirectory: URL
    public let stagingDirectory: URL

    private let manifestURL: URL
    private let auditURL: URL
    private let biometricStore: BiometricStore
    private let secretStore: SecretStoreProtocol
    private let hardwareIdentity: HardwareIdentityProvider
    private let stubBinaryURL: URL?
    private let mainAppBundlePathProvider: () -> String

    private static let laptopSecretAccount = "applock.laptop.secret.v1"
    private static let auditAAD = Data("AppLock-AuditLog-v1".utf8)

    private let lock = NSLock()
    private var cachedManifest: VaultManifest?
    private var cachedMasterKey: SymmetricKey?

    public init(
        baseDirectory: URL = VaultManager.defaultBaseDirectory(),
        secretStore: SecretStoreProtocol = MacOSKeychainStore(),
        hardwareIdentity: HardwareIdentityProvider = MacHardwareIdentity(),
        stubBinaryURL: URL? = nil,
        mainAppBundlePathProvider: @escaping () -> String = { Bundle.main.bundleURL.path }
    ) {
        self.baseDirectory = baseDirectory
        self.vaultDirectory = baseDirectory.appendingPathComponent("Vault", isDirectory: true)
        self.runtimeDirectory = baseDirectory.appendingPathComponent("Runtime", isDirectory: true)
        self.iconsDirectory = baseDirectory.appendingPathComponent("Icons", isDirectory: true)
        self.modelsDirectory = baseDirectory.appendingPathComponent("Models", isDirectory: true)
        self.stagingDirectory = baseDirectory.appendingPathComponent("Staging", isDirectory: true)
        self.manifestURL = baseDirectory.appendingPathComponent("manifest.json")
        self.auditURL = baseDirectory.appendingPathComponent("audit.enc")
        self.biometricStore = BiometricStore(fileURL: baseDirectory.appendingPathComponent("biometrics.enc"))
        self.secretStore = secretStore
        self.hardwareIdentity = hardwareIdentity
        self.stubBinaryURL = stubBinaryURL
        self.mainAppBundlePathProvider = mainAppBundlePathProvider
    }

    public static func defaultBaseDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("AppLock", isDirectory: true)
    }

    public var isInitialized: Bool {
        FileManager.default.fileExists(atPath: manifestURL.path)
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        for dir in [baseDirectory, vaultDirectory, runtimeDirectory, iconsDirectory, modelsDirectory, stagingDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    // MARK: - Initialization & Key Slot Unlocking

    public func initializeVault(
        ownerName: String,
        recoveryPassphrase: String,
        templates: [EnrolledFaceTemplate],
        settings: VaultSettings = VaultSettings(),
        engineKind: String
    ) throws -> VaultManifest {
        guard !isInitialized else {
            throw AppLockError.vaultAlreadyInitialized
        }
        guard recoveryPassphrase.count >= 4 else {
            throw AppLockError.invalidPassphrase
        }

        try ensureDirectoriesExist()
        let masterKey = try VaultCrypto.generateMasterKey()
        let laptopSecret = try VaultCrypto.randomBytes(count: 32)
        try secretStore.saveSecret(laptopSecret, account: Self.laptopSecretAccount)

        let hwUUID = try hardwareIdentity.platformUUID()
        let keySlots = try VaultCrypto.createKeySlots(
            masterKey: masterKey,
            hardwareUUID: hwUUID,
            laptopSecret: laptopSecret,
            recoveryPassphrase: recoveryPassphrase
        )

        let profileMeta = EnrolledProfileMetadata(
            ownerName: ownerName,
            enrolledAt: Date(),
            sampleCount: templates.count,
            engineKind: engineKind
        )
        let manifest = VaultManifest(
            keySlots: keySlots,
            settings: settings,
            profile: profileMeta,
            apps: []
        )

        let ownerProfile = EnrolledOwnerProfile(ownerName: ownerName, templates: templates)
        try biometricStore.saveProfile(ownerProfile, masterKey: masterKey)
        try saveManifest(manifest)

        lock.withLock {
            cachedManifest = manifest
            cachedMasterKey = masterKey
        }

        try appendAuditEvent(
            AuditEvent(kind: .vaultCreated, detail: "Initialized hardware-bound vault for \(ownerName)"),
            masterKey: masterKey
        )
        let faceAuditDetail = templates.isEmpty
            ? "Initialized without face templates (no camera detected — Password / PIN mode)"
            : "Enrolled \(templates.count) owner face templates (\(engineKind))"
        try appendAuditEvent(
            AuditEvent(kind: .faceEnrolled, detail: faceAuditDetail),
            masterKey: masterKey
        )
        return manifest
    }

    public func loadManifest() throws -> VaultManifest {
        if let cached = lock.withLock({ cachedManifest }) {
            return cached
        }
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw AppLockError.vaultNotInitialized
        }
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(VaultManifest.self, from: data)
        lock.withLock { cachedManifest = manifest }
        return manifest
    }

    public func saveManifest(_ manifest: VaultManifest) throws {
        try ensureDirectoriesExist()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)
        try data.write(to: manifestURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)
        lock.withLock { cachedManifest = manifest }
    }

    /// Unwraps the Master Key bound to THIS physical laptop and Keychain secret.
    public func unwrapMasterKeyForThisLaptop() throws -> SymmetricKey {
        if let cached = lock.withLock({ cachedMasterKey }) {
            return cached
        }
        let manifest = try loadManifest()
        guard let laptopSecret = try secretStore.loadSecret(account: Self.laptopSecretAccount) else {
            throw AppLockError.invalidKeySlot
        }
        let hwUUID = try hardwareIdentity.platformUUID()
        let masterKey = try VaultCrypto.unwrapMasterKey(
            deviceSlot: manifest.keySlots.deviceSlot,
            hardwareUUID: hwUUID,
            laptopSecret: laptopSecret
        )
        lock.withLock { cachedMasterKey = masterKey }
        return masterKey
    }

    /// Unwraps the Master Key using the user's Master Recovery Passphrase and rebinds the local Keychain slot if needed.
    public func unwrapMasterKeyWithRecoveryPassphrase(_ passphrase: String, rebindDeviceSlot: Bool = true) throws -> SymmetricKey {
        var manifest = try loadManifest()
        let masterKey = try VaultCrypto.unwrapMasterKey(
            recoverySlot: manifest.keySlots.recoverySlot,
            passphrase: passphrase
        )
        if rebindDeviceSlot {
            let laptopSecret = try VaultCrypto.randomBytes(count: 32)
            try secretStore.saveSecret(laptopSecret, account: Self.laptopSecretAccount)
            let hwUUID = try hardwareIdentity.platformUUID()
            let deviceSalt = try VaultCrypto.randomBytes(count: 32)
            let deviceKEK = VaultCrypto.deriveDeviceSlotKey(
                hardwareUUID: hwUUID,
                laptopSecret: laptopSecret,
                salt: deviceSalt
            )
            let hwHash = try hardwareIdentity.platformUUIDHash()
            let masterData = masterKey.withUnsafeBytes { Data($0) }
            let sealed = try VaultCrypto.sealData(
                masterData,
                using: deviceKEK,
                authenticating: Data("AppLock-DeviceSlot-\(hwHash)".utf8)
            )
            manifest.keySlots.deviceSlot = DeviceWrappedKeySlot(
                salt: deviceSalt,
                sealedMasterKey: sealed,
                hardwareUUIDHash: hwHash
            )
            try saveManifest(manifest)
        }
        lock.withLock { cachedMasterKey = masterKey }
        return masterKey
    }

    public func loadEnrolledProfile(masterKey: SymmetricKey) throws -> EnrolledOwnerProfile {
        guard let profile = try biometricStore.loadProfile(masterKey: masterKey) else {
            throw AppLockError.faceNotEnrolled
        }
        return profile
    }

    public func updateEnrolledProfile(
        ownerName: String,
        templates: [EnrolledFaceTemplate],
        engineKind: String,
        masterKey: SymmetricKey
    ) throws -> VaultManifest {
        var manifest = try loadManifest()
        let profile = EnrolledOwnerProfile(ownerName: ownerName, templates: templates)
        try biometricStore.saveProfile(profile, masterKey: masterKey)
        manifest.profile = EnrolledProfileMetadata(
            ownerName: ownerName,
            enrolledAt: Date(),
            sampleCount: templates.count,
            engineKind: engineKind
        )
        try saveManifest(manifest)
        try appendAuditEvent(
            AuditEvent(kind: .faceEnrolled, detail: "Re-enrolled \(templates.count) owner face templates"),
            masterKey: masterKey
        )
        return manifest
    }

    public func updateSettings(_ settings: VaultSettings, masterKey: SymmetricKey) throws -> VaultManifest {
        var manifest = try loadManifest()
        manifest.settings = settings
        try saveManifest(manifest)
        try appendAuditEvent(
            AuditEvent(kind: .settingsChanged, detail: "Updated security & face recognition settings"),
            masterKey: masterKey
        )
        return manifest
    }

    public func updateAppLockPassword(newPassphrase: String, masterKey: SymmetricKey) throws -> VaultManifest {
        guard newPassphrase.count >= 4 else {
            throw AppLockError.invalidPassphrase
        }
        var manifest = try loadManifest()
        let salt = try VaultCrypto.randomBytes(count: 32)
        let kek = try VaultCrypto.derivePBKDF2Key(
            passphrase: newPassphrase,
            salt: salt,
            iterations: VaultCrypto.pbkdf2Iterations
        )
        let masterData = masterKey.withUnsafeBytes { Data($0) }
        let sealed = try VaultCrypto.sealData(
            masterData,
            using: kek,
            authenticating: Data("AppLock-RecoverySlot-v1".utf8)
        )
        manifest.keySlots.recoverySlot = PassphraseWrappedKeySlot(
            salt: salt,
            iterations: VaultCrypto.pbkdf2Iterations,
            sealedMasterKey: sealed
        )
        try saveManifest(manifest)
        try appendAuditEvent(
            AuditEvent(kind: .settingsChanged, detail: "Updated App Lock PIN / Password"),
            masterKey: masterKey
        )
        return manifest
    }

    public func markAppState(id appID: UUID, state: LockedAppState) throws {
        var manifest = try loadManifest()
        guard let index = manifest.apps.firstIndex(where: { $0.id == appID }) else { return }
        manifest.apps[index].state = state
        if state == .unlockedRunning {
            manifest.apps[index].lastUnlockedAt = Date()
        }
        try saveManifest(manifest)
    }

    // MARK: - App Encryption & Locking

    /// Locks `app` either in Instant App Guard mode (mobile-style interceptor) or full AES-256-GCM bundle encryption.
    public func lockApp(
        _ app: DiscoveredApp,
        mode: LockMode,
        masterKey: SymmetricKey,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> LockedAppRecord {
        if app.isSelfApp {
            throw AppLockError.appIsSelfProtected
        }
        if mode != .instantGuard && app.isSystemProtected {
            throw AppLockError.appProtectedBySIP(app.name)
        }
        var manifest = try loadManifest()
        if manifest.apps.contains(where: { $0.originalPath == app.path || $0.bundleIdentifier == app.bundleIdentifier }) {
            throw AppLockError.appAlreadyLocked(app.name)
        }

        let sourceURL = URL(fileURLWithPath: app.path)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw AppLockError.appNotFound(app.path)
        }

        if mode == .instantGuard {
            try ensureDirectoriesExist()
            let appID = UUID()
            let iconURL = iconsDirectory.appendingPathComponent("\(appID.uuidString).icns")
            progress?(0.3, "Preparing Instant App Lock...")
            let iconExported = extractIconSync(from: sourceURL, to: iconURL)

            let record = LockedAppRecord(
                id: appID,
                displayName: app.name,
                bundleIdentifier: app.bundleIdentifier,
                originalPath: app.path,
                vaultFileName: "",
                iconFileName: iconExported ? "\(appID.uuidString).icns" : nil,
                lockMode: .instantGuard,
                originalSizeBytes: app.sizeBytes,
                encryptedSizeBytes: 0,
                plaintextArchiveSHA256: "",
                needsAdminPrivileges: false,
                state: .locked
            )
            manifest.apps.append(record)
            try saveManifest(manifest)
            try appendAuditEvent(
                AuditEvent(kind: .appLocked, appName: app.name, detail: "Enabled Instant App Lock for \(app.name)"),
                masterKey: masterKey
            )
            progress?(1.0, "Locked")
            return record
        }

        // Refuse file-level vault encryption if the target app is currently running
        if !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier).isEmpty {
            throw AppLockError.appCurrentlyRunning(app.name)
        }

        try ensureDirectoriesExist()
        let appID = UUID()
        let vaultFileName = "\(appID.uuidString).applock"
        let encryptedURL = vaultDirectory.appendingPathComponent(vaultFileName)
        let tempArchiveURL = stagingDirectory.appendingPathComponent("\(appID.uuidString).zip")
        let iconURL = iconsDirectory.appendingPathComponent("\(appID.uuidString).icns")
        let stubStagingURL = stagingDirectory.appendingPathComponent("\(app.name)-Stub-\(appID.uuidString).app")

        defer {
            try? FileManager.default.removeItem(at: tempArchiveURL)
            try? FileManager.default.removeItem(at: stubStagingURL)
        }

        progress?(0.05, "Extracting application icon...")
        let iconExported = extractIconSync(from: sourceURL, to: iconURL)

        progress?(0.15, "Packaging \(app.name) bundle...")
        try createDittoArchive(of: sourceURL, to: tempArchiveURL)

        progress?(0.35, "Encrypting with AES-256-GCM...")
        let metadata = try VaultCrypto.encryptFile(
            at: tempArchiveURL,
            to: encryptedURL,
            masterKey: masterKey,
            appID: appID,
            displayName: app.name,
            bundleIdentifier: app.bundleIdentifier
        ) { frac in
            progress?(0.35 + frac * 0.45, "Encrypting with AES-256-GCM...")
        }

        // Remove temporary unencrypted zip immediately
        try? FileManager.default.removeItem(at: tempArchiveURL)

        progress?(0.85, "Verifying encrypted archive...")
        guard FileManager.default.fileExists(atPath: encryptedURL.path) else {
            throw AppLockError.encryptionFailed("Encrypted vault file missing after write")
        }

        if mode == .stubLauncher {
            progress?(0.90, "Building launcher stub...")
            try StubManager.createStubBundle(
                at: stubStagingURL,
                appID: appID,
                displayName: app.name,
                originalBundleIdentifier: app.bundleIdentifier,
                mainAppBundlePath: mainAppBundlePathProvider(),
                iconURL: iconExported ? iconURL : nil,
                stubBinaryURL: stubBinaryURL
            )
            progress?(0.95, "Installing stub at original path...")
            try StubManager.replaceApplication(
                at: app.path,
                with: stubStagingURL,
                needsAdmin: app.needsAdminPrivileges
            )
        } else {
            progress?(0.95, "Removing unencrypted copy...")
            try StubManager.replaceApplication(
                at: app.path,
                with: nil,
                needsAdmin: app.needsAdminPrivileges
            )
        }

        let encryptedSize = Int64((try? FileManager.default.attributesOfItem(atPath: encryptedURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
        let record = LockedAppRecord(
            id: appID,
            displayName: app.name,
            bundleIdentifier: app.bundleIdentifier,
            originalPath: app.path,
            vaultFileName: vaultFileName,
            iconFileName: iconExported ? "\(appID.uuidString).icns" : nil,
            lockMode: mode,
            originalSizeBytes: app.sizeBytes,
            encryptedSizeBytes: encryptedSize,
            plaintextArchiveSHA256: metadata.plaintextSHA256,
            needsAdminPrivileges: app.needsAdminPrivileges,
            state: .locked
        )

        manifest.apps.append(record)
        try saveManifest(manifest)
        try appendAuditEvent(
            AuditEvent(kind: .appLocked, appName: app.name, detail: "Encrypted \(app.name) (\(mode.title))"),
            masterKey: masterKey
        )

        progress?(1.0, "Encrypted & locked")
        return record
    }

    // MARK: - Decrypt, Launch & Auto-Relock

    public struct UnlockedLaunchResult: Sendable {
        public let appRecord: LockedAppRecord
        public let runtimeAppURL: URL
        public let processID: pid_t?
    }

    /// Decrypts `appID` into `Runtime/<uuid>/` and optionally launches the app.
    public func unlockApp(
        id appID: UUID,
        masterKey: SymmetricKey,
        authMethod: AuditEventKind,
        launchInWorkspace: Bool = true,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> UnlockedLaunchResult {
        var manifest = try loadManifest()
        guard let index = manifest.apps.firstIndex(where: { $0.id == appID }) else {
            throw AppLockError.appNotFound(appID.uuidString)
        }
        var record = manifest.apps[index]

        if record.lockMode == .instantGuard {
            var pid: pid_t?
            if launchInWorkspace {
                let appURL = URL(fileURLWithPath: record.originalPath)
                if FileManager.default.fileExists(atPath: appURL.path) {
                    pid = try launchAppBundle(at: appURL)?.processIdentifier
                }
            }
            record.state = .unlockedRunning
            record.lastUnlockedAt = Date()
            manifest.apps[index] = record
            try saveManifest(manifest)
            try appendAuditEvent(
                AuditEvent(kind: authMethod, appName: record.displayName, detail: "Unlocked \(record.displayName)"),
                masterKey: masterKey
            )
            progress?(1.0, "Unlocked")
            return UnlockedLaunchResult(
                appRecord: record,
                runtimeAppURL: URL(fileURLWithPath: record.originalPath),
                processID: pid
            )
        }

        let appRuntimeDir = runtimeDirectory.appendingPathComponent(appID.uuidString, isDirectory: true)
        if let existingApp = findAppBundle(in: appRuntimeDir) {
            if launchInWorkspace {
                let running = try launchAppBundle(at: existingApp)
                record.state = .unlockedRunning
                record.lastUnlockedAt = Date()
                manifest.apps[index] = record
                try saveManifest(manifest)
                return UnlockedLaunchResult(appRecord: record, runtimeAppURL: existingApp, processID: running?.processIdentifier)
            } else {
                return UnlockedLaunchResult(appRecord: record, runtimeAppURL: existingApp, processID: nil)
            }
        }

        let encryptedURL = vaultDirectory.appendingPathComponent(record.vaultFileName)
        guard FileManager.default.fileExists(atPath: encryptedURL.path) else {
            throw AppLockError.appNotFound(encryptedURL.path)
        }

        let tempZip = stagingDirectory.appendingPathComponent("unlock-\(appID.uuidString).zip")
        defer { try? FileManager.default.removeItem(at: tempZip) }

        progress?(0.15, "Decrypting \(record.displayName)...")
        try VaultCrypto.decryptFile(
            at: encryptedURL,
            to: tempZip,
            masterKey: masterKey,
            expectedAppID: appID
        ) { frac in
            progress?(0.15 + frac * 0.55, "Decrypting \(record.displayName)...")
        }

        try? FileManager.default.removeItem(at: appRuntimeDir)
        try FileManager.default.createDirectory(at: appRuntimeDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appRuntimeDir.path)

        progress?(0.75, "Unpacking verified bundle...")
        try extractDittoArchive(from: tempZip, toDirectory: appRuntimeDir)
        try? FileManager.default.removeItem(at: tempZip)

        guard let runtimeAppURL = findAppBundle(in: appRuntimeDir) else {
            throw AppLockError.decryptionFailed("Decrypted archive did not contain a valid .app bundle")
        }

        var pid: pid_t?
        if launchInWorkspace {
            progress?(0.92, "Launching \(record.displayName)...")
            pid = try launchAppBundle(at: runtimeAppURL)?.processIdentifier
        }

        record.state = .unlockedRunning
        record.lastUnlockedAt = Date()
        manifest.apps[index] = record
        try saveManifest(manifest)
        try appendAuditEvent(
            AuditEvent(kind: authMethod, appName: record.displayName, detail: "Unlocked \(record.displayName)"),
            masterKey: masterKey
        )

        progress?(1.0, "Unlocked")
        return UnlockedLaunchResult(appRecord: record, runtimeAppURL: runtimeAppURL, processID: pid)
    }

    /// Wipes the plaintext runtime directory for `appID` so only the AES-256-GCM encrypted copy remains.
    public func relockApp(id appID: UUID, terminateIfRunning: Bool = false, reason: String = "Auto-relocked") throws {
        var manifest = try loadManifest()
        guard let index = manifest.apps.firstIndex(where: { $0.id == appID }) else { return }
        var record = manifest.apps[index]

        if record.lockMode == .instantGuard {
            if record.state == .unlockedRunning {
                record.state = .locked
                manifest.apps[index] = record
                try saveManifest(manifest)
                if let key = lock.withLock({ cachedMasterKey }) {
                    try? appendAuditEvent(
                        AuditEvent(kind: .appRelocked, appName: record.displayName, detail: "\(record.displayName): \(reason)"),
                        masterKey: key
                    )
                }
            }
            return
        }

        if terminateIfRunning {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: record.bundleIdentifier)
            for app in running {
                app.terminate()
            }
            // Give the process a short moment to flush and exit before wiping its bundle directory
            let deadline = Date().addingTimeInterval(2.5)
            while !NSRunningApplication.runningApplications(withBundleIdentifier: record.bundleIdentifier).isEmpty && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: record.bundleIdentifier) {
                app.forceTerminate()
            }
        }

        let appRuntimeDir = runtimeDirectory.appendingPathComponent(appID.uuidString, isDirectory: true)
        let hadRuntimeCopy = FileManager.default.fileExists(atPath: appRuntimeDir.path)
        let wasUnlocked = record.state == .unlockedRunning || hadRuntimeCopy

        if hadRuntimeCopy {
            try FileManager.default.removeItem(at: appRuntimeDir)
        }

        record.state = .locked
        manifest.apps[index] = record
        try saveManifest(manifest)

        if wasUnlocked, let key = lock.withLock({ cachedMasterKey }) {
            try? appendAuditEvent(
                AuditEvent(kind: .appRelocked, appName: record.displayName, detail: "\(record.displayName): \(reason)"),
                masterKey: key
            )
        }
    }

    public func relockAllApps(terminateRunning: Bool = true, reason: String = "System locked") {
        guard let manifest = try? loadManifest() else { return }
        for app in manifest.apps {
            let appRuntimeDir = runtimeDirectory.appendingPathComponent(app.id.uuidString, isDirectory: true)
            if app.state == .unlockedRunning || FileManager.default.fileExists(atPath: appRuntimeDir.path) {
                try? relockApp(id: app.id, terminateIfRunning: terminateRunning, reason: reason)
            }
        }
    }

    /// Permanently decrypts `appID`, restores the original `.app` back to its `originalPath`,
    /// removes the stub, and deletes the encrypted vault archive.
    public func restoreAppPermanently(
        id appID: UUID,
        masterKey: SymmetricKey,
        progress: ((Double, String) -> Void)? = nil
    ) throws {
        var manifest = try loadManifest()
        guard let index = manifest.apps.firstIndex(where: { $0.id == appID }) else {
            throw AppLockError.appNotFound(appID.uuidString)
        }
        let record = manifest.apps[index]

        if record.lockMode == .instantGuard {
            if let iconName = record.iconFileName {
                try? FileManager.default.removeItem(at: iconsDirectory.appendingPathComponent(iconName))
            }
            manifest.apps.remove(at: index)
            try saveManifest(manifest)
            try appendAuditEvent(
                AuditEvent(kind: .appRestored, appName: record.displayName, detail: "Removed App Lock from \(record.displayName)"),
                masterKey: masterKey
            )
            progress?(1.0, "Unlocked")
            return
        }

        if record.state == .unlockedRunning {
            try relockApp(id: appID, terminateIfRunning: true, reason: "Preparing permanent restore")
        } else {
            let appRuntimeDir = runtimeDirectory.appendingPathComponent(appID.uuidString, isDirectory: true)
            if FileManager.default.fileExists(atPath: appRuntimeDir.path) {
                try FileManager.default.removeItem(at: appRuntimeDir)
            }
        }

        let encryptedURL = vaultDirectory.appendingPathComponent(record.vaultFileName)
        guard FileManager.default.fileExists(atPath: encryptedURL.path) else {
            throw AppLockError.appNotFound(encryptedURL.path)
        }

        let tempZip = stagingDirectory.appendingPathComponent("restore-\(appID.uuidString).zip")
        let unpackDir = stagingDirectory.appendingPathComponent("restore-\(appID.uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: tempZip)
            try? FileManager.default.removeItem(at: unpackDir)
        }

        progress?(0.15, "Decrypting \(record.displayName)...")
        try VaultCrypto.decryptFile(
            at: encryptedURL,
            to: tempZip,
            masterKey: masterKey,
            expectedAppID: appID
        ) { frac in
            progress?(0.15 + frac * 0.50, "Decrypting \(record.displayName)...")
        }

        try FileManager.default.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        progress?(0.70, "Unpacking original application...")
        try extractDittoArchive(from: tempZip, toDirectory: unpackDir)

        guard let restoredAppURL = findAppBundle(in: unpackDir) else {
            throw AppLockError.decryptionFailed("Restored archive did not contain a valid .app bundle")
        }

        progress?(0.88, "Restoring to \(record.originalPath)...")
        try StubManager.replaceApplication(
            at: record.originalPath,
            with: restoredAppURL,
            needsAdmin: record.needsAdminPrivileges
        )

        // Clean up vault artifacts only after the restored .app is verified at originalPath
        guard FileManager.default.fileExists(atPath: record.originalPath) else {
            throw AppLockError.ioFailure("Restored application missing at \(record.originalPath)")
        }

        try? FileManager.default.removeItem(at: encryptedURL)
        if let iconName = record.iconFileName {
            try? FileManager.default.removeItem(at: iconsDirectory.appendingPathComponent(iconName))
        }

        manifest.apps.remove(at: index)
        try saveManifest(manifest)
        try appendAuditEvent(
            AuditEvent(kind: .appRestored, appName: record.displayName, detail: "Permanently decrypted & restored \(record.displayName)"),
            masterKey: masterKey
        )
        progress?(1.0, "Restored")
    }

    // MARK: - Encrypted Audit Log

    public func appendAuditEvent(_ event: AuditEvent, masterKey: SymmetricKey) throws {
        var events = (try? loadAuditLog(masterKey: masterKey)) ?? []
        events.insert(event, at: 0)
        if events.count > 250 {
            events = Array(events.prefix(250))
        }
        let data = try JSONEncoder().encode(events)
        let sealed = try VaultCrypto.sealData(data, using: masterKey, authenticating: Self.auditAAD)
        try sealed.write(to: auditURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: auditURL.path)
    }

    public func loadAuditLog(masterKey: SymmetricKey) throws -> [AuditEvent] {
        guard FileManager.default.fileExists(atPath: auditURL.path) else {
            return []
        }
        let sealed = try Data(contentsOf: auditURL)
        let data = try VaultCrypto.openData(sealed, using: masterKey, authenticating: Self.auditAAD)
        return try JSONDecoder().decode([AuditEvent].self, from: data)
    }

    public func clearAuditLog(masterKey: SymmetricKey) throws {
        let empty: [AuditEvent] = []
        let data = try JSONEncoder().encode(empty)
        let sealed = try VaultCrypto.sealData(data, using: masterKey, authenticating: Self.auditAAD)
        try sealed.write(to: auditURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: auditURL.path)
    }

    public func iconURL(for record: LockedAppRecord) -> URL? {
        guard let iconName = record.iconFileName else { return nil }
        let url = iconsDirectory.appendingPathComponent(iconName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Archive & Launch Helpers

    private func createDittoArchive(of appURL: URL, to archiveURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", appURL.path, archiveURL.path]
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw AppLockError.archiveFailed("ditto archive error: \(err)")
        }
    }

    private func extractDittoArchive(from archiveURL: URL, toDirectory directoryURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archiveURL.path, directoryURL.path]
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw AppLockError.archiveFailed("ditto extract error: \(err)")
        }
    }

    private func findAppBundle(in directory: URL) -> URL? {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return items.first(where: { $0.pathExtension == "app" })
    }

    private func launchAppBundle(at appURL: URL) throws -> NSRunningApplication? {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false

        let semaphore = DispatchSemaphore(value: 0)
        var launchedApp: NSRunningApplication?
        var launchError: Error?

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { runningApp, error in
            launchedApp = runningApp
            launchError = error
            semaphore.signal()
        }
        semaphore.wait()

        if let launchError {
            throw AppLockError.ioFailure("Failed to launch \(appURL.lastPathComponent): \(launchError.localizedDescription)")
        }
        return launchedApp
    }

    private func extractIconSync(from sourceURL: URL, to destinationICNS: URL) -> Bool {
        let workDir = stagingDirectory
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                StubManager.exportAppIconICNS(from: sourceURL, to: destinationICNS, workingDirectory: workDir)
            }
        }
        var ok = false
        DispatchQueue.main.sync {
            ok = MainActor.assumeIsolated {
                StubManager.exportAppIconICNS(from: sourceURL, to: destinationICNS, workingDirectory: workDir)
            }
        }
        return ok
    }
}
