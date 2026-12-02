import Foundation

/// How a locked application is protected on this Mac.
public enum LockMode: String, Codable, CaseIterable, Sendable {
    /// Mobile-style real-time App Guard: intercepts app launch/activation immediately, hides/pauses it,
    /// and requires Face Recognition or App Lock Password/PIN. Works on all apps including Safari/System apps.
    case instantGuard
    /// Encrypts the real .app into the AES-256-GCM vault and places an identical-looking Stub .app at its original location.
    case stubLauncher
    /// Encrypts and moves the .app into the AES-256-GCM vault without leaving a stub in /Applications.
    case vaultOnly

    public var title: String {
        switch self {
        case .instantGuard: return "Instant App Lock (Mobile Style)"
        case .stubLauncher: return "AES-256 Encrypted + Stub Launcher"
        case .vaultOnly: return "AES-256 Encrypted Vault Only"
        }
    }

    public var shortLabel: String {
        switch self {
        case .instantGuard: return "Instant Lock"
        case .stubLauncher: return "AES-256 + Stub"
        case .vaultOnly: return "AES-256 Hidden"
        }
    }

    public var summary: String {
        switch self {
        case .instantGuard:
            return "Locks instantly like mobile AppLock; prompts for Face Recognition or Password whenever opened."
        case .stubLauncher:
            return "AES-256 encrypts the app bundle on disk and leaves a launcher stub in Applications."
        case .vaultOnly:
            return "AES-256 encrypts and hides the app from Applications; launch from AppLock."
        }
    }
}

/// Who and which mechanisms are permitted to unlock locked apps on this laptop.
public enum UnlockPolicy: String, Codable, CaseIterable, Sendable {
    /// Owner Face Recognition or App Lock Password/PIN.
    case faceOrLaptopFallback
    /// Owner Face Recognition primary; App Lock Password/PIN recovery only.
    case strictFaceOnly
    /// Owner Face Recognition or App Lock Password/PIN.
    case faceOrInstantLaptop

    public var title: String {
        switch self {
        case .faceOrLaptopFallback:
            return "Face Recognition + App Lock Password"
        case .strictFaceOnly:
            return "Strict Face Recognition + Recovery Password"
        case .faceOrInstantLaptop:
            return "Face Recognition + Password"
        }
    }
}

public enum LockedAppState: String, Codable, Sendable {
    case locked
    case unlockedRunning
}

public struct LockedAppRecord: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var displayName: String
    public var bundleIdentifier: String
    public var originalPath: String
    public var vaultFileName: String
    public var iconFileName: String?
    public var lockMode: LockMode
    public var lockedAt: Date
    public var lastUnlockedAt: Date?
    public var originalSizeBytes: Int64
    public var encryptedSizeBytes: Int64
    public var plaintextArchiveSHA256: String
    public var needsAdminPrivileges: Bool
    public var state: LockedAppState

    public init(
        id: UUID = UUID(),
        displayName: String,
        bundleIdentifier: String,
        originalPath: String,
        vaultFileName: String,
        iconFileName: String? = nil,
        lockMode: LockMode,
        lockedAt: Date = Date(),
        lastUnlockedAt: Date? = nil,
        originalSizeBytes: Int64,
        encryptedSizeBytes: Int64,
        plaintextArchiveSHA256: String,
        needsAdminPrivileges: Bool,
        state: LockedAppState = .locked
    ) {
        self.id = id
        self.displayName = displayName
        self.bundleIdentifier = bundleIdentifier
        self.originalPath = originalPath
        self.vaultFileName = vaultFileName
        self.iconFileName = iconFileName
        self.lockMode = lockMode
        self.lockedAt = lockedAt
        self.lastUnlockedAt = lastUnlockedAt
        self.originalSizeBytes = originalSizeBytes
        self.encryptedSizeBytes = encryptedSizeBytes
        self.plaintextArchiveSHA256 = plaintextArchiveSHA256
        self.needsAdminPrivileges = needsAdminPrivileges
        self.state = state
    }
}

public struct DiscoveredApp: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let name: String
    public let bundleIdentifier: String
    public let version: String
    public let path: String
    public let iconPath: String?
    public let sizeBytes: Int64
    public let isSystemProtected: Bool
    public let isSelfApp: Bool
    public let isAlreadyStub: Bool
    public let needsAdminPrivileges: Bool
    public let protectionReason: String?

    public var canUseInstantGuard: Bool {
        !isSelfApp && !isAlreadyStub
    }

    public var canUseDiskEncryption: Bool {
        !isSystemProtected && !isSelfApp && !isAlreadyStub
    }

    public init(
        name: String,
        bundleIdentifier: String,
        version: String,
        path: String,
        iconPath: String?,
        sizeBytes: Int64,
        isSystemProtected: Bool,
        isSelfApp: Bool = false,
        isAlreadyStub: Bool,
        needsAdminPrivileges: Bool,
        protectionReason: String?
    ) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.version = version
        self.path = path
        self.iconPath = iconPath
        self.sizeBytes = sizeBytes
        self.isSystemProtected = isSystemProtected
        self.isSelfApp = isSelfApp
        self.isAlreadyStub = isAlreadyStub
        self.needsAdminPrivileges = needsAdminPrivileges
        self.protectionReason = protectionReason
    }
}

public struct DeviceWrappedKeySlot: Codable, Sendable {
    public let salt: Data
    public let sealedMasterKey: Data
    public let hardwareUUIDHash: String

    public init(salt: Data, sealedMasterKey: Data, hardwareUUIDHash: String) {
        self.salt = salt
        self.sealedMasterKey = sealedMasterKey
        self.hardwareUUIDHash = hardwareUUIDHash
    }
}

public struct PassphraseWrappedKeySlot: Codable, Sendable {
    public let salt: Data
    public let iterations: UInt32
    public let sealedMasterKey: Data

    public init(salt: Data, iterations: UInt32, sealedMasterKey: Data) {
        self.salt = salt
        self.iterations = iterations
        self.sealedMasterKey = sealedMasterKey
    }
}

public struct VaultKeySlots: Codable, Sendable {
    public var deviceSlot: DeviceWrappedKeySlot
    public var recoverySlot: PassphraseWrappedKeySlot

    public init(deviceSlot: DeviceWrappedKeySlot, recoverySlot: PassphraseWrappedKeySlot) {
        self.deviceSlot = deviceSlot
        self.recoverySlot = recoverySlot
    }
}

public struct EnrolledProfileMetadata: Codable, Sendable {
    public var ownerName: String
    public var enrolledAt: Date
    public var sampleCount: Int
    public var engineKind: String

    public init(ownerName: String, enrolledAt: Date, sampleCount: Int, engineKind: String) {
        self.ownerName = ownerName
        self.enrolledAt = enrolledAt
        self.sampleCount = sampleCount
        self.engineKind = engineKind
    }
}

public struct VaultSettings: Codable, Sendable {
    public var unlockPolicy: UnlockPolicy
    public var defaultLockMode: LockMode
    public var allowFaceUnlock: Bool
    public var allowPasswordUnlock: Bool
    public var backgroundFaceUnlock: Bool
    public var silentBackgroundOnly: Bool
    public var requireBlinkLiveness: Bool
    public var captureTheftPhotos: Bool
    public var matchThreshold: Double
    public var autoRelockOnAppQuit: Bool
    public var autoRelockOnScreenLock: Bool
    public var enableMobileMonitor: Bool
    public var autoStartRemoteTunnel: Bool
    public var autoPublishEncryptedBeacon: Bool
    public var keepMacAwakeForRemoteAccess: Bool
    public var cloudflareTunnelToken: String?
    public var cloudflareNamedTunnelURL: String?
    public var mobileMonitorPort: UInt16
    public var mobileAccessToken: String
    public var coreMLModelPath: String?
    public var customAppPaths: [String]

    public init(
        unlockPolicy: UnlockPolicy = .faceOrLaptopFallback,
        defaultLockMode: LockMode = .instantGuard,
        allowFaceUnlock: Bool = true,
        allowPasswordUnlock: Bool = true,
        backgroundFaceUnlock: Bool = true,
        silentBackgroundOnly: Bool = true,
        requireBlinkLiveness: Bool = true,
        captureTheftPhotos: Bool = true,
        matchThreshold: Double = 0.78,
        autoRelockOnAppQuit: Bool = true,
        autoRelockOnScreenLock: Bool = true,
        enableMobileMonitor: Bool = true,
        autoStartRemoteTunnel: Bool = true,
        autoPublishEncryptedBeacon: Bool = true,
        keepMacAwakeForRemoteAccess: Bool = true,
        cloudflareTunnelToken: String? = nil,
        cloudflareNamedTunnelURL: String? = nil,
        mobileMonitorPort: UInt16 = 8745,
        mobileAccessToken: String = VaultSettings.generateToken(),
        coreMLModelPath: String? = nil,
        customAppPaths: [String] = []
    ) {
        self.unlockPolicy = unlockPolicy
        self.defaultLockMode = defaultLockMode
        self.allowFaceUnlock = allowFaceUnlock
        self.allowPasswordUnlock = allowPasswordUnlock
        self.backgroundFaceUnlock = backgroundFaceUnlock
        self.silentBackgroundOnly = silentBackgroundOnly
        self.requireBlinkLiveness = requireBlinkLiveness
        self.captureTheftPhotos = captureTheftPhotos
        self.matchThreshold = matchThreshold
        self.autoRelockOnAppQuit = autoRelockOnAppQuit
        self.autoRelockOnScreenLock = autoRelockOnScreenLock
        self.enableMobileMonitor = enableMobileMonitor
        self.autoStartRemoteTunnel = autoStartRemoteTunnel
        self.autoPublishEncryptedBeacon = autoPublishEncryptedBeacon
        self.keepMacAwakeForRemoteAccess = keepMacAwakeForRemoteAccess
        self.cloudflareTunnelToken = cloudflareTunnelToken
        self.cloudflareNamedTunnelURL = cloudflareNamedTunnelURL
        self.mobileMonitorPort = mobileMonitorPort
        self.mobileAccessToken = mobileAccessToken
        self.coreMLModelPath = coreMLModelPath
        self.customAppPaths = customAppPaths
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.unlockPolicy = try c.decodeIfPresent(UnlockPolicy.self, forKey: .unlockPolicy) ?? .faceOrLaptopFallback
        self.defaultLockMode = try c.decodeIfPresent(LockMode.self, forKey: .defaultLockMode) ?? .instantGuard
        self.allowFaceUnlock = try c.decodeIfPresent(Bool.self, forKey: .allowFaceUnlock) ?? true
        self.allowPasswordUnlock = try c.decodeIfPresent(Bool.self, forKey: .allowPasswordUnlock) ?? true
        self.backgroundFaceUnlock = try c.decodeIfPresent(Bool.self, forKey: .backgroundFaceUnlock) ?? true
        self.silentBackgroundOnly = try c.decodeIfPresent(Bool.self, forKey: .silentBackgroundOnly) ?? true
        self.requireBlinkLiveness = try c.decodeIfPresent(Bool.self, forKey: .requireBlinkLiveness) ?? true
        self.captureTheftPhotos = try c.decodeIfPresent(Bool.self, forKey: .captureTheftPhotos) ?? true
        self.matchThreshold = try c.decodeIfPresent(Double.self, forKey: .matchThreshold) ?? 0.78
        self.autoRelockOnAppQuit = try c.decodeIfPresent(Bool.self, forKey: .autoRelockOnAppQuit) ?? true
        self.autoRelockOnScreenLock = try c.decodeIfPresent(Bool.self, forKey: .autoRelockOnScreenLock) ?? true
        self.enableMobileMonitor = try c.decodeIfPresent(Bool.self, forKey: .enableMobileMonitor) ?? true
        self.autoStartRemoteTunnel = try c.decodeIfPresent(Bool.self, forKey: .autoStartRemoteTunnel) ?? true
        self.autoPublishEncryptedBeacon = try c.decodeIfPresent(Bool.self, forKey: .autoPublishEncryptedBeacon) ?? true
        self.keepMacAwakeForRemoteAccess = try c.decodeIfPresent(Bool.self, forKey: .keepMacAwakeForRemoteAccess) ?? true
        self.cloudflareTunnelToken = try c.decodeIfPresent(String.self, forKey: .cloudflareTunnelToken)
        self.cloudflareNamedTunnelURL = try c.decodeIfPresent(String.self, forKey: .cloudflareNamedTunnelURL)
        self.mobileMonitorPort = try c.decodeIfPresent(UInt16.self, forKey: .mobileMonitorPort) ?? 8745
        self.mobileAccessToken = try c.decodeIfPresent(String.self, forKey: .mobileAccessToken) ?? VaultSettings.generateToken()
        self.coreMLModelPath = try c.decodeIfPresent(String.self, forKey: .coreMLModelPath)
        self.customAppPaths = try c.decodeIfPresent([String].self, forKey: .customAppPaths) ?? []
    }

    public static func generateToken() -> String {
        let bytes = (try? VaultCrypto.randomBytes(count: 24)) ?? Data(UUID().uuidString.utf8)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

public enum FileLockMode: String, Codable, CaseIterable, Sendable {
    /// Encrypts the file or folder into the vault and leaves a clickable `.applock` shortcut in its original folder.
    case shortcutStub
    /// Encrypts and completely hides the file or folder inside the vault (no shortcut left behind).
    case vaultOnly

    public var title: String {
        switch self {
        case .shortcutStub: return "Encrypt + Clickable .applock Shortcut"
        case .vaultOnly: return "Encrypt & Hide in Vault Only"
        }
    }

    public var shortLabel: String {
        switch self {
        case .shortcutStub: return "AES-256 + Shortcut"
        case .vaultOnly: return "AES-256 Hidden"
        }
    }
}

public struct LockedItemRecord: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var displayName: String
    public var originalPath: String
    public var vaultFileName: String
    public var shortcutPath: String?
    public var isDirectory: Bool
    public var lockMode: FileLockMode
    public var lockedAt: Date
    public var lastUnlockedAt: Date?
    public var originalSizeBytes: Int64
    public var encryptedSizeBytes: Int64
    public var plaintextSHA256: String
    public var state: LockedAppState

    public init(
        id: UUID = UUID(),
        displayName: String,
        originalPath: String,
        vaultFileName: String,
        shortcutPath: String? = nil,
        isDirectory: Bool,
        lockMode: FileLockMode,
        lockedAt: Date = Date(),
        lastUnlockedAt: Date? = nil,
        originalSizeBytes: Int64,
        encryptedSizeBytes: Int64,
        plaintextSHA256: String,
        state: LockedAppState = .locked
    ) {
        self.id = id
        self.displayName = displayName
        self.originalPath = originalPath
        self.vaultFileName = vaultFileName
        self.shortcutPath = shortcutPath
        self.isDirectory = isDirectory
        self.lockMode = lockMode
        self.lockedAt = lockedAt
        self.lastUnlockedAt = lastUnlockedAt
        self.originalSizeBytes = originalSizeBytes
        self.encryptedSizeBytes = encryptedSizeBytes
        self.plaintextSHA256 = plaintextSHA256
        self.state = state
    }
}

public struct VaultManifest: Codable, Sendable {
    public var version: Int
    public var createdAt: Date
    public var keySlots: VaultKeySlots
    public var settings: VaultSettings
    public var profile: EnrolledProfileMetadata?
    public var apps: [LockedAppRecord]
    public var files: [LockedItemRecord]

    public init(
        version: Int = 1,
        createdAt: Date = Date(),
        keySlots: VaultKeySlots,
        settings: VaultSettings = VaultSettings(),
        profile: EnrolledProfileMetadata? = nil,
        apps: [LockedAppRecord] = [],
        files: [LockedItemRecord] = []
    ) {
        self.version = version
        self.createdAt = createdAt
        self.keySlots = keySlots
        self.settings = settings
        self.profile = profile
        self.apps = apps
        self.files = files
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.keySlots = try c.decode(VaultKeySlots.self, forKey: .keySlots)
        self.settings = try c.decodeIfPresent(VaultSettings.self, forKey: .settings) ?? VaultSettings()
        self.profile = try c.decodeIfPresent(EnrolledProfileMetadata.self, forKey: .profile)
        self.apps = try c.decodeIfPresent([LockedAppRecord].self, forKey: .apps) ?? []
        self.files = try c.decodeIfPresent([LockedItemRecord].self, forKey: .files) ?? []
    }
}

public enum AuditEventKind: String, Codable, Sendable {
    case vaultCreated
    case faceEnrolled
    case appLocked
    case appUnlockedFace
    case appUnlockedTouchID
    case appUnlockedPassphrase
    case itemLocked
    case itemUnlockedFace
    case itemUnlockedTouchID
    case itemUnlockedPassphrase
    case itemRelocked
    case itemRestored
    case faceRejected
    case intruderCaptured
    case appRelocked
    case appRestored
    case settingsChanged
}

public struct AuditEvent: Identifiable, Codable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let kind: AuditEventKind
    public let appName: String?
    public let detail: String
    public let photoPath: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: AuditEventKind,
        appName: String? = nil,
        detail: String,
        photoPath: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.appName = appName
        self.detail = detail
        self.photoPath = photoPath
    }
}
