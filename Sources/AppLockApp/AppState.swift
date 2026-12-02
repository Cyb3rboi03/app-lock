import AppKit
import AppLockCore
import AVFoundation
import CryptoKit
import Foundation
import IOKit.pwr_mgt
import SwiftUI

public struct UnlockSessionRequest: Identifiable, Equatable {
    public enum Purpose: Equatable {
        case launchApp(UUID)
        case unlockGuardedApp(appID: UUID, bundleIdentifier: String, appPath: String)
        case launchItem(UUID)
        case restoreItem(UUID)
        case unlockVaultAccess
        case permanentRestore(UUID)
    }

    public let id = UUID()
    public let purpose: Purpose
    public let title: String
    public let subtitle: String
    public let iconPath: String?

    public init(purpose: Purpose, title: String, subtitle: String, iconPath: String?) {
        self.purpose = purpose
        self.title = title
        self.subtitle = subtitle
        self.iconPath = iconPath
    }
}

@MainActor
public final class AppState: ObservableObject {
    @Published public var isInitialized: Bool = false
    @Published public var manifest: VaultManifest?
    @Published public var discoveredApps: [DiscoveredApp] = []
    @Published public var auditEvents: [AuditEvent] = []
    @Published public var statusMessage: String?
    @Published public var errorMessage: String?
    @Published public var busyProgress: Double?
    @Published public var busyTitle: String?
    @Published public var activeUnlockRequest: UnlockSessionRequest?
    @Published public var isBackgroundScanning: Bool = false
    @Published public var isEnrollmentPresented: Bool = false
    @Published public var isLaunchAtLoginEnabled: Bool = false
    @Published public var hardwareUUIDShort: String = "Checking..."
    @Published public var activeFaceEngineDescription: String = ""
    @Published public var isCameraAvailable: Bool = CameraManager.hasAvailableCamera()
    @Published public var needsStrictFaceReenrollment: Bool = false
    @Published public var needsMandatoryFaceEnrollment: Bool = false
    @Published public var mobileServerPort: UInt16 = 0
    @Published public var mobileLANIP: String?
    @Published public var isMobileServerRunning: Bool = false
    @Published public var isCloudflareTunnelEnabled: Bool = false
    @Published public var cloudflareTunnelURL: String?
    @Published public var cloudflareStatusMessage: String?

    public let vaultManager: VaultManager
    public let faceEngine: FaceRecognitionEngine
    public let processMonitor: AppProcessMonitor
    public let appGuardMonitor: AppGuardMonitor
    public let theftCapture: TheftCaptureManager

    private let backgroundVerifier = BackgroundFaceVerifier()
    private let tunnelManager = CloudflareTunnelManager()
    private let monitorCache = MonitorSnapshotCache()
    private var mobileServer: MobileMonitorServer?
    private var sessionMasterKey: SymmetricKey?
    private var lastUnlockTrigger: (appID: UUID, date: Date)?
    private var unlockObserver: NSObjectProtocol?
    private var workspaceSyncObservers: [NSObjectProtocol] = []
    private var cameraSyncObservers: [NSObjectProtocol] = []
    private var sleepAssertionID: IOPMAssertionID = 0
    private var beaconKeepAliveTask: Task<Void, Never>?
    private var tunnelRetryCount: Int = 0
    private var tunnelRetryWorkItem: DispatchWorkItem?
    private var onAuthenticatedAction: ((SymmetricKey) -> Void)?

    public let launchedFromTrigger: Bool

    public init() {
        let args = CommandLine.arguments
        self.launchedFromTrigger = args.contains("--unlock") || args.contains("--background")

        let vault = VaultManager()
        self.vaultManager = vault
        let savedModelPath = (try? vault.loadManifest())?.settings.coreMLModelPath
        let explicitURL = savedModelPath.map { URL(fileURLWithPath: $0) }
        self.faceEngine = FaceRecognitionEngine(modelsDirectory: vault.modelsDirectory, explicitModelURL: explicitURL)
        self.processMonitor = AppProcessMonitor()
        self.appGuardMonitor = AppGuardMonitor()
        let theft = TheftCaptureManager()
        self.theftCapture = theft
        self.theftDirectoryURL = theft.resolveTheftDirectory(fallbackBaseDirectory: vault.baseDirectory)
        self.isLaunchAtLoginEnabled = FileManager.default.fileExists(atPath: Self.launchAgentURL().path)

        refreshHardwareInfo()
        reloadState()
        startObservers()
        syncMobileMonitorServer()
        handleLaunchArguments(args)
    }

    @Published public var theftDirectoryURL: URL

    public var menuBarIconName: String {
        if isBackgroundScanning { return "faceid" }
        guard isInitialized else { return "lock.slash" }
        let unlockedApps = manifest?.apps.filter { $0.state == .unlockedRunning }.count ?? 0
        let unlockedFiles = manifest?.files.filter { $0.state == .unlockedRunning }.count ?? 0
        return (unlockedApps + unlockedFiles) > 0 ? "lock.open.fill" : "lock.shield.fill"
    }

    public var hasSessionMasterKey: Bool {
        sessionMasterKey != nil
    }

    public func refreshHardwareInfo() {
        if let hash = try? MacHardwareIdentity().platformUUIDHash() {
            hardwareUUIDShort = String(hash.prefix(12)).uppercased()
        } else {
            hardwareUUIDShort = "Unavailable"
        }
        activeFaceEngineDescription = faceEngine.activeEngineDescription
    }

    public var currentCameraPolicy: CameraRequirementPolicy {
        CameraRequirementPolicy.evaluate(
            cameraDetected: isCameraAvailable,
            enrolledFaceCount: manifest?.profile?.sampleCount ?? 0,
            allowFaceSetting: manifest?.settings.allowFaceUnlock ?? true,
            silentBackgroundOnlySetting: manifest?.settings.silentBackgroundOnly ?? true
        )
    }

    public func refreshCameraAvailability() {
        let available = CameraManager.hasAvailableCamera()
        if isCameraAvailable != available {
            isCameraAvailable = available
        }
        let enrolledCount = manifest?.profile?.sampleCount ?? 0
        needsMandatoryFaceEnrollment = isInitialized && available && enrolledCount == 0
    }

    public func reloadState() {
        isInitialized = vaultManager.isInitialized
        isCameraAvailable = CameraManager.hasAvailableCamera()
        if isInitialized {
            do {
                let loaded = try vaultManager.loadManifest()
                manifest = loaded
                appGuardMonitor.updateGuardedApps(loaded.apps)
                appGuardMonitor.setAutoRelockOnAppQuit(loaded.settings.autoRelockOnAppQuit)
                faceEngine.reloadCoreMLModel(
                    modelsDirectory: vaultManager.modelsDirectory,
                    explicitModelURL: loaded.settings.coreMLModelPath.map { URL(fileURLWithPath: $0) }
                )
                activeFaceEngineDescription = faceEngine.activeEngineDescription
                if let key = sessionMasterKey {
                    auditEvents = (try? vaultManager.loadAuditLog(masterKey: key)) ?? []
                }
                let enrolledCount = loaded.profile?.sampleCount ?? 0
                needsMandatoryFaceEnrollment = isCameraAvailable && enrolledCount == 0
                if enrolledCount > 0,
                   let key = sessionMasterKey ?? (try? vaultManager.unwrapMasterKeyForThisLaptop()),
                   let profile = try? vaultManager.loadEnrolledProfile(masterKey: key) {
                    needsStrictFaceReenrollment = !faceEngine.isCoreMLActive && !profile.hasStrictTextureDescriptors
                } else {
                    needsStrictFaceReenrollment = false
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            manifest = nil
            auditEvents = []
            needsStrictFaceReenrollment = false
            needsMandatoryFaceEnrollment = false
            appGuardMonitor.updateGuardedApps([])
        }
        updateMonitorCache()
        syncMobileMonitorServer()
        refreshDiscoveredApps()
    }

    public func refreshDiscoveredApps() {
        let customPaths = (manifest?.settings.customAppPaths ?? []) + (manifest?.apps.map(\.originalPath) ?? [])
        Task.detached(priority: .userInitiated) {
            let apps = AppDiscovery.discoverApplications(additionalAppPaths: customPaths)
            await MainActor.run {
                self.discoveredApps = apps
                self.updateMonitorCache()
            }
        }
    }

    private func startObservers() {
        appGuardMonitor.start(
            onPromptUnlock: { [weak self] record, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.presentGuardUnlockPrompt(for: record)
                }
            },
            onStateSync: { [weak self] appID, newState in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    try? self.vaultManager.markAppState(id: appID, state: newState)
                    if newState == .locked,
                       let key = try? self.vaultManager.unwrapMasterKeyForThisLaptop(),
                       let name = self.manifest?.apps.first(where: { $0.id == appID })?.displayName {
                        try? self.vaultManager.appendAuditEvent(
                            AuditEvent(kind: .appRelocked, appName: name, detail: "Auto-locked \(name) after closing"),
                            masterKey: key
                        )
                    }
                    self.reloadState()
                }
            }
        )

        processMonitor.start(
            onAppTerminated: { [weak self] appID, reason in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.manifest?.settings.autoRelockOnAppQuit ?? true else { return }
                    try? self.vaultManager.relockApp(id: appID, terminateIfRunning: false, reason: reason)
                    self.reloadState()
                }
            },
            onSystemLock: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let currentKey = self.sessionMasterKey
                    self.sessionMasterKey = nil
                    if self.manifest?.settings.autoRelockOnScreenLock ?? true {
                        _ = self.appGuardMonitor.relockAll(hideRunning: true)
                        self.vaultManager.relockAllApps(terminateRunning: true, reason: reason)
                        self.vaultManager.relockAllFilesAndFolders(masterKey: currentKey, reason: reason)
                    }
                    self.reloadState()
                }
            }
        )

        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.applock.unlockRequest"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let rawID = notification.userInfo?["appID"] as? String else { return }
            Task { @MainActor [weak self] in
                self?.handleUnlockTrigger(appIDString: rawID)
            }
        }

        // Sync live running Mac app status to connected mobile devices immediately on launch/quit/focus
        let wsCenter = NSWorkspace.shared.notificationCenter
        let launchSync = wsCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateMonitorCache() }
        }
        let termSync = wsCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateMonitorCache() }
        }
        let wakeSync = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncMobileMonitorServer()
                await self.verifyOrRestartCloudflareTunnelAfterWake()
            }
        }
        workspaceSyncObservers = [launchSync, termSync, wakeSync]

        let devCenter = NotificationCenter.default
        let camConn = devCenter.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCameraAvailability()
                self?.updateMonitorCache()
            }
        }
        let camDisc = devCenter.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCameraAvailability()
                self?.updateMonitorCache()
            }
        }
        cameraSyncObservers = [camConn, camDisc]
    }

    private func verifyOrRestartCloudflareTunnelAfterWake() async {
        guard manifest?.settings.autoStartRemoteTunnel == true,
              manifest?.settings.enableMobileMonitor == true
        else { return }

        guard let activeURLString = cloudflareTunnelURL,
              let healthURL = URL(string: activeURLString + "/api/health")
        else {
            setCloudflareTunnelEnabled(true, forceRestart: true)
            return
        }

        var req = URLRequest(url: healthURL)
        req.timeoutInterval = 5
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                // Keep existing live tunnel URL untouched so links/browsers never hit Error 1033
                if manifest?.settings.autoPublishEncryptedBeacon ?? true {
                    publishEncryptedTunnelBeacon(url: activeURLString)
                }
                return
            }
        } catch {
            // Fall through and restart tunnel only when health check genuinely fails
        }
        setCloudflareTunnelEnabled(true, forceRestart: true)
    }

    private func presentGuardUnlockPrompt(for record: LockedAppRecord) {
        guard activeUnlockRequest == nil, !isBackgroundScanning else { return }
        let req = UnlockSessionRequest(
            purpose: .unlockGuardedApp(
                appID: record.id,
                bundleIdentifier: record.bundleIdentifier,
                appPath: record.originalPath
            ),
            title: "\(record.displayName) is Locked",
            subtitle: "Unlock with Face Recognition or App Lock Password",
            iconPath: vaultManager.iconURL(for: record)?.path
        )
        beginSilentBackgroundThenFallback(req)
    }

    public func handleIncomingURL(_ url: URL) {
        if url.isFileURL && url.pathExtension.lowercased() == "applock" {
            if let itemID = VaultManager.parseShortcutItemID(at: url) {
                requestUnlockAndOpenItem(id: itemID, allowSilentBackground: true)
            } else {
                errorMessage = "Unrecognized .applock shortcut file."
            }
            return
        }
        guard url.scheme?.lowercased() == "applock" else { return }
        if url.host == "unlock",
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let idValue = components.queryItems?.first(where: { $0.name == "id" })?.value {
            handleUnlockTrigger(appIDString: idValue)
        }
    }

    public func handleLaunchArguments(_ args: [String]) {
        if let idx = args.firstIndex(of: "--unlock"), idx + 1 < args.count {
            handleUnlockTrigger(appIDString: args[idx + 1])
        }
        for arg in args.dropFirst() where arg.hasSuffix(".applock") {
            let fileURL = URL(fileURLWithPath: arg)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                handleIncomingURL(fileURL)
            }
        }
    }

    public func handleUnlockTrigger(appIDString: String) {
        guard let uuid = UUID(uuidString: appIDString) else { return }
        if let last = lastUnlockTrigger, last.appID == uuid, Date().timeIntervalSince(last.date) < 1.5 {
            return
        }
        lastUnlockTrigger = (uuid, Date())
        requestUnlockAndLaunch(appID: uuid, allowSilentBackground: true)
    }

    // MARK: - Enrollment & Vault Setup

    public func completeEnrollment(
        ownerName: String,
        recoveryPassphrase: String,
        templates: [EnrolledFaceTemplate],
        settings: VaultSettings
    ) throws {
        var resolvedSettings = settings
        if CameraManager.hasAvailableCamera() {
            resolvedSettings.allowFaceUnlock = true
        } else if templates.isEmpty {
            resolvedSettings.allowPasswordUnlock = true
        }
        let engineLabel = templates.isEmpty
            ? "Password / PIN Only (No Camera)"
            : faceEngine.activeEngineDescription

        if vaultManager.isInitialized {
            let key = try resolveOrThrowMasterKey()
            var updated = try vaultManager.updateEnrolledProfile(
                ownerName: ownerName,
                templates: templates,
                engineKind: engineLabel,
                masterKey: key
            )
            updated = try vaultManager.updateSettings(resolvedSettings, masterKey: key)
            manifest = updated
            statusMessage = templates.isEmpty
                ? "Updated Password / PIN mode for \(ownerName)"
                : "Updated face profile for \(ownerName)"
        } else {
            let created = try vaultManager.initializeVault(
                ownerName: ownerName,
                recoveryPassphrase: recoveryPassphrase,
                templates: templates,
                settings: resolvedSettings,
                engineKind: engineLabel
            )
            sessionMasterKey = try vaultManager.unwrapMasterKeyForThisLaptop()
            manifest = created
            statusMessage = templates.isEmpty
                ? "AppLock ready in Password / PIN mode (no camera detected)"
                : "AppLock is ready"
        }
        isEnrollmentPresented = false
        reloadState()
    }

    // MARK: - Locking & Unlocking Apps

    public func lockApplication(_ app: DiscoveredApp, mode: LockMode) {
        lockApplications([app], mode: mode)
    }

    public func addAndLockCustomApps(urls: [URL], mode: LockMode) {
        guard isInitialized else {
            isEnrollmentPresented = true
            return
        }
        let appURLs = urls.map(\.standardizedFileURL).filter { $0.pathExtension.lowercased() == "app" }
        guard !appURLs.isEmpty else {
            errorMessage = "Select one or more .app application bundles to add."
            return
        }

        let inspected = appURLs.compactMap { AppDiscovery.inspectApp(at: $0) }
        let eligible = inspected.filter { !$0.isSelfApp }
        guard !eligible.isEmpty else {
            errorMessage = inspected.isEmpty
                ? "Selected application could not be read."
                : "AppLock cannot lock itself."
            return
        }
        lockApplications(eligible, mode: mode)
    }

    public func lockApplications(_ apps: [DiscoveredApp], mode: LockMode) {
        guard isInitialized else {
            isEnrollmentPresented = true
            return
        }
        let eligible = apps.filter { !$0.isSelfApp }
        guard !eligible.isEmpty else {
            errorMessage = "AppLock cannot lock itself."
            return
        }

        let homeAppsPrefix = FileManager.default.homeDirectoryForCurrentUser.path + "/Applications/"
        requireAuthenticatedSession { [weak self] masterKey in
            guard let self else { return }
            self.busyTitle = eligible.count == 1
                ? "Locking \(eligible[0].name)..."
                : "Locking \(eligible.count) app(s)..."
            self.busyProgress = 0.15

            Task.detached(priority: .userInitiated) {
                var lockedCount = 0
                var lastRecord: LockedAppRecord?
                var lastError: Error?
                do {
                    var latestManifest = try self.vaultManager.loadManifest()
                    var customSet = Set(latestManifest.settings.customAppPaths)
                    var settingsChanged = false
                    for app in eligible {
                        let isStandard = app.path.hasPrefix("/Applications/")
                            || app.path.hasPrefix("/System/Applications/")
                            || app.path.hasPrefix(homeAppsPrefix)
                        if !isStandard && !customSet.contains(app.path) {
                            customSet.insert(app.path)
                            latestManifest.settings.customAppPaths.append(app.path)
                            settingsChanged = true
                        }
                    }
                    if settingsChanged {
                        try self.vaultManager.saveManifest(latestManifest)
                    }

                    for (idx, app) in eligible.enumerated() {
                        let alreadyLocked = (try? self.vaultManager.loadManifest())?.apps.contains(where: {
                            $0.originalPath == app.path || $0.bundleIdentifier == app.bundleIdentifier
                        }) ?? false
                        if alreadyLocked { continue }

                        let effectiveMode: LockMode = (mode != .instantGuard && app.isSystemProtected) ? .instantGuard : mode
                        do {
                            let record = try self.vaultManager.lockApp(app, mode: effectiveMode, masterKey: masterKey) { frac, msg in
                                Task { @MainActor in
                                    self.busyProgress = (Double(idx) + frac) / Double(eligible.count)
                                    self.busyTitle = msg
                                }
                            }
                            lastRecord = record
                            lockedCount += 1
                        } catch {
                            lastError = error
                        }
                    }
                } catch {
                    lastError = error
                }

                let finalCount = lockedCount
                let singleRecord = lastRecord
                let finalError = lastError
                await MainActor.run {
                    self.busyProgress = nil
                    self.busyTitle = nil
                    if let finalError {
                        self.errorMessage = finalError.localizedDescription
                    } else if finalCount == 1, let singleRecord {
                        self.statusMessage = "\(singleRecord.displayName) locked (\(singleRecord.lockMode.shortLabel))"
                    } else if finalCount > 1 {
                        self.statusMessage = "Locked \(finalCount) app(s)"
                    } else {
                        self.statusMessage = "Selected app(s) are already locked"
                    }
                    self.reloadState()
                }
            }
        }
    }

    public func requestUnlockAndLaunch(appID: UUID, allowSilentBackground: Bool = true) {
        guard isInitialized else {
            NotificationCenter.default.post(name: NSNotification.Name("com.applock.openDashboard"), object: nil)
            isEnrollmentPresented = true
            return
        }
        guard let record = manifest?.apps.first(where: { $0.id == appID }) else {
            errorMessage = "Locked application entry not found."
            return
        }
        let req: UnlockSessionRequest
        if record.lockMode == .instantGuard {
            req = UnlockSessionRequest(
                purpose: .unlockGuardedApp(
                    appID: record.id,
                    bundleIdentifier: record.bundleIdentifier,
                    appPath: record.originalPath
                ),
                title: "\(record.displayName) is Locked",
                subtitle: "Unlock with Face Recognition or Password",
                iconPath: vaultManager.iconURL(for: record)?.path
            )
        } else {
            req = UnlockSessionRequest(
                purpose: .launchApp(appID),
                title: "\(record.displayName) is Locked",
                subtitle: "Verify Face or Password to decrypt & open",
                iconPath: vaultManager.iconURL(for: record)?.path
            )
        }

        if allowSilentBackground {
            beginSilentBackgroundThenFallback(req)
        } else {
            activeUnlockRequest = req
        }
    }

    /// Runs face recognition silently in the background with ZERO AppLock popup if the owner's face matches;
    /// when `silentBackgroundOnly` is enabled AND a camera with an enrolled face profile is available, denies blocked launches silently without showing any popup window.
    private func beginSilentBackgroundThenFallback(_ request: UnlockSessionRequest) {
        refreshCameraAvailability()
        let settings = manifest?.settings ?? VaultSettings()
        let policy = currentCameraPolicy
        guard policy.isFaceVerificationActive,
              policy.shouldUseSilentBackgroundOnly || settings.backgroundFaceUnlock
        else {
            activeUnlockRequest = request
            return
        }
        guard !isBackgroundScanning && activeUnlockRequest == nil else { return }

        isBackgroundScanning = true
        let vault = vaultManager
        let engine = faceEngine
        let threshold = settings.matchThreshold
        let enforceSilentOnly = policy.shouldUseSilentBackgroundOnly

        Task {
            let outcome = await backgroundVerifier.verifySilently(
                vaultManager: vault,
                faceEngine: engine,
                threshold: threshold
            )

            await MainActor.run {
                self.isBackgroundScanning = false
                switch outcome {
                case .verified(let masterKey):
                    // Owner verified silently in background — unlock immediately without opening AppLock!
                    self.completeUnlockVerification(
                        request: request,
                        masterKey: masterKey,
                        method: .appUnlockedFace
                    )
                case .stranger(let pixelBuffer):
                    self.recordIntruderPhoto(
                        pixelBuffer: pixelBuffer,
                        appName: request.title,
                        reason: .faceMismatch
                    )
                    if enforceSilentOnly {
                        self.silentlyDenyBlockedLaunch(for: request)
                    } else {
                        self.activeUnlockRequest = request
                    }
                case .timedOut(let pixelBuffer):
                    if enforceSilentOnly {
                        if let pixelBuffer {
                            self.recordIntruderPhoto(
                                pixelBuffer: pixelBuffer,
                                appName: request.title,
                                reason: .authFailed
                            )
                        }
                        self.silentlyDenyBlockedLaunch(for: request)
                    } else {
                        self.activeUnlockRequest = request
                    }
                case .unavailable:
                    if enforceSilentOnly && CameraManager.hasAvailableCamera() {
                        self.silentlyDenyBlockedLaunch(for: request)
                    } else {
                        self.activeUnlockRequest = request
                    }
                }
            }
        }
    }

    private func silentlyDenyBlockedLaunch(for request: UnlockSessionRequest) {
        activeUnlockRequest = nil
        if case .unlockGuardedApp(_, let bundleID, _) = request.purpose {
            appGuardMonitor.cancelPrompt(bundleIdentifier: bundleID, terminateBlockedProcess: true)
        }
    }

    public func requestPermanentRestore(appID: UUID) {
        guard let record = manifest?.apps.first(where: { $0.id == appID }) else { return }
        let actionWord = record.lockMode == .instantGuard ? "Unlock & Remove Guard" : "Decrypt & Restore"
        activeUnlockRequest = UnlockSessionRequest(
            purpose: .permanentRestore(appID),
            title: "\(actionWord): \(record.displayName)",
            subtitle: "Authenticate to remove lock protection from \(record.displayName)",
            iconPath: vaultManager.iconURL(for: record)?.path
        )
    }

    public func requestSessionUnlock(onUnlocked: ((SymmetricKey) -> Void)? = nil) {
        onAuthenticatedAction = onUnlocked
        activeUnlockRequest = UnlockSessionRequest(
            purpose: .unlockVaultAccess,
            title: "Unlock AppLock Controls",
            subtitle: "Verify with Face Recognition or App Lock Password",
            iconPath: nil
        )
    }

    public func cancelActiveUnlockPrompt() {
        guard let req = activeUnlockRequest else { return }
        activeUnlockRequest = nil
        onAuthenticatedAction = nil
        if case .unlockGuardedApp(_, let bundleID, _) = req.purpose {
            appGuardMonitor.cancelPrompt(bundleIdentifier: bundleID, terminateBlockedProcess: true)
        }
    }

    private func requireAuthenticatedSession(_ action: @escaping (SymmetricKey) -> Void) {
        if let key = sessionMasterKey {
            action(key)
        } else {
            requestSessionUnlock(onUnlocked: action)
        }
    }

    private func resolveOrThrowMasterKey() throws -> SymmetricKey {
        if let key = sessionMasterKey {
            return key
        }
        let key = try vaultManager.unwrapMasterKeyForThisLaptop()
        sessionMasterKey = key
        return key
    }

    public func completeUnlockVerification(
        request: UnlockSessionRequest,
        masterKey: SymmetricKey,
        method: AuditEventKind
    ) {
        sessionMasterKey = masterKey
        activeUnlockRequest = nil

        switch request.purpose {
        case .unlockVaultAccess:
            let pending = onAuthenticatedAction
            onAuthenticatedAction = nil
            reloadState()
            pending?(masterKey)

        case .unlockGuardedApp(let appID, let bundleID, let appPath):
            appGuardMonitor.markUnlocked(bundleIdentifier: bundleID, appPath: appPath, activateInWorkspace: true)
            try? vaultManager.markAppState(id: appID, state: .unlockedRunning)
            let appName = manifest?.apps.first(where: { $0.id == appID })?.displayName ?? bundleID
            try? vaultManager.appendAuditEvent(
                AuditEvent(kind: method, appName: appName, detail: "Unlocked \(appName)"),
                masterKey: masterKey
            )
            statusMessage = "\(appName) unlocked"
            reloadState()

        case .launchApp(let appID):
            let appName = manifest?.apps.first(where: { $0.id == appID })?.displayName ?? "Application"
            busyTitle = "Decrypting \(appName)..."
            busyProgress = 0.1

            Task.detached(priority: .userInitiated) {
                do {
                    let result = try self.vaultManager.unlockApp(
                        id: appID,
                        masterKey: masterKey,
                        authMethod: method,
                        launchInWorkspace: true
                    ) { frac, msg in
                        Task { @MainActor in
                            self.busyProgress = frac
                            self.busyTitle = msg
                        }
                    }
                    await MainActor.run {
                        if let pid = result.processID {
                            self.processMonitor.track(pid: pid, appID: appID)
                        }
                        self.busyProgress = nil
                        self.busyTitle = nil
                        self.statusMessage = "\(result.appRecord.displayName) unlocked & launched"
                        self.reloadState()
                    }
                } catch {
                    await MainActor.run {
                        self.busyProgress = nil
                        self.busyTitle = nil
                        self.errorMessage = error.localizedDescription
                    }
                }
            }

        case .permanentRestore(let appID):
            let appName = manifest?.apps.first(where: { $0.id == appID })?.displayName ?? "Application"
            busyTitle = "Removing lock on \(appName)..."
            busyProgress = 0.1

            Task.detached(priority: .userInitiated) {
                do {
                    try self.vaultManager.restoreAppPermanently(id: appID, masterKey: masterKey) { frac, msg in
                        Task { @MainActor in
                            self.busyProgress = frac
                            self.busyTitle = msg
                        }
                    }
                    await MainActor.run {
                        self.processMonitor.untrack(appID: appID)
                        self.busyProgress = nil
                        self.busyTitle = nil
                        self.statusMessage = "\(appName) unlocked and restored"
                        self.reloadState()
                    }
                } catch {
                    await MainActor.run {
                        self.busyProgress = nil
                        self.busyTitle = nil
                        self.errorMessage = error.localizedDescription
                    }
                }
            }

        case .launchItem(let itemID):
            let itemName = manifest?.files.first(where: { $0.id == itemID })?.displayName ?? "Item"
            busyTitle = "Decrypting \(itemName)..."
            busyProgress = 0.1

            Task.detached(priority: .userInitiated) {
                do {
                    let mappedMethod: AuditEventKind
                    switch method {
                    case .appUnlockedFace: mappedMethod = .itemUnlockedFace
                    default: mappedMethod = .itemUnlockedPassphrase
                    }
                    _ = try self.vaultManager.unlockFileOrFolder(
                        id: itemID,
                        masterKey: masterKey,
                        authMethod: mappedMethod,
                        openInWorkspace: true
                    ) { frac, msg in
                        Task { @MainActor in
                            self.busyProgress = frac
                            self.busyTitle = msg
                        }
                    }
                    await MainActor.run {
                        self.busyProgress = nil
                        self.busyTitle = nil
                        self.statusMessage = "\(itemName) unlocked"
                        self.reloadState()
                    }
                } catch {
                    await MainActor.run {
                        self.busyProgress = nil
                        self.busyTitle = nil
                        self.errorMessage = error.localizedDescription
                    }
                }
            }

        case .restoreItem(let itemID):
            let itemName = manifest?.files.first(where: { $0.id == itemID })?.displayName ?? "Item"
            busyTitle = "Restoring \(itemName)..."
            busyProgress = 0.1

            Task.detached(priority: .userInitiated) {
                do {
                    try self.vaultManager.restoreFileOrFolderPermanently(id: itemID, masterKey: masterKey) { frac, msg in
                        Task { @MainActor in
                            self.busyProgress = frac
                            self.busyTitle = msg
                        }
                    }
                    await MainActor.run {
                        self.busyProgress = nil
                        self.busyTitle = nil
                        self.statusMessage = "\(itemName) decrypted and restored"
                        self.reloadState()
                    }
                } catch {
                    await MainActor.run {
                        self.busyProgress = nil
                        self.busyTitle = nil
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    // MARK: - Files & Folders Operations

    public func lockFilesOrFolders(urls: [URL], mode: FileLockMode) {
        guard isInitialized else {
            isEnrollmentPresented = true
            return
        }
        guard !urls.isEmpty else { return }
        requireAuthenticatedSession { [weak self] masterKey in
            guard let self else { return }
            self.busyTitle = "Encrypting \(urls.count) item(s)..."
            self.busyProgress = 0.1

            Task.detached(priority: .userInitiated) {
                var lockedCount = 0
                var lastError: Error?
                for (idx, url) in urls.enumerated() {
                    do {
                        _ = try self.vaultManager.lockFileOrFolder(at: url, mode: mode, masterKey: masterKey) { frac, msg in
                            Task { @MainActor in
                                self.busyProgress = (Double(idx) + frac) / Double(urls.count)
                                self.busyTitle = msg
                            }
                        }
                        lockedCount += 1
                    } catch {
                        lastError = error
                    }
                }
                let finalCount = lockedCount
                let finalError = lastError
                await MainActor.run {
                    self.busyProgress = nil
                    self.busyTitle = nil
                    if let finalError {
                        self.errorMessage = finalError.localizedDescription
                    } else {
                        self.statusMessage = "Encrypted \(finalCount) item(s) with AES-256-GCM"
                    }
                    self.reloadState()
                }
            }
        }
    }

    public func requestUnlockAndOpenItem(id itemID: UUID, allowSilentBackground: Bool = true) {
        guard isInitialized else {
            NotificationCenter.default.post(name: NSNotification.Name("com.applock.openDashboard"), object: nil)
            isEnrollmentPresented = true
            return
        }
        guard let record = manifest?.files.first(where: { $0.id == itemID }) else {
            errorMessage = "Encrypted file or folder entry not found in vault."
            return
        }
        let req = UnlockSessionRequest(
            purpose: .launchItem(itemID),
            title: "\(record.displayName) is Locked",
            subtitle: "Verify Face or Password to decrypt & open",
            iconPath: nil
        )
        if allowSilentBackground {
            beginSilentBackgroundThenFallback(req)
        } else {
            activeUnlockRequest = req
        }
    }

    public func requestPermanentRestoreItem(id itemID: UUID) {
        guard let record = manifest?.files.first(where: { $0.id == itemID }) else { return }
        activeUnlockRequest = UnlockSessionRequest(
            purpose: .restoreItem(itemID),
            title: "Decrypt & Restore \(record.displayName)",
            subtitle: "Authenticate to permanently restore to \(record.originalPath)",
            iconPath: nil
        )
    }

    public func relockItem(id itemID: UUID) {
        busyTitle = "Re-encrypting & locking..."
        busyProgress = 0.3
        let key = sessionMasterKey
        Task.detached(priority: .userInitiated) {
            do {
                try self.vaultManager.relockFileOrFolder(id: itemID, masterKey: key, reason: "Locked by owner")
                await MainActor.run {
                    self.busyProgress = nil
                    self.busyTitle = nil
                    self.statusMessage = "Re-encrypted and wiped runtime copy"
                    self.reloadState()
                }
            } catch {
                await MainActor.run {
                    self.busyProgress = nil
                    self.busyTitle = nil
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    public func relockRunningApp(appID: UUID) {
        do {
            if let rec = manifest?.apps.first(where: { $0.id == appID }), rec.lockMode == .instantGuard {
                _ = appGuardMonitor.relockApp(bundleIdentifier: rec.bundleIdentifier, hideOrTerminate: true)
            }
            try vaultManager.relockApp(id: appID, terminateIfRunning: true, reason: "Locked manually by owner")
            processMonitor.untrack(appID: appID)
            statusMessage = "Application locked"
            reloadState()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func relockAllNow() {
        _ = appGuardMonitor.relockAll(hideRunning: true)
        vaultManager.relockAllApps(terminateRunning: true, reason: "Lock All triggered by owner")
        vaultManager.relockAllFilesAndFolders(masterKey: sessionMasterKey, reason: "Lock All triggered by owner")
        statusMessage = "All locked apps, files, and folders secured"
        reloadState()
    }

    public func recordRejectedFaceAttempt(appName: String, score: Double) {
        guard let key = try? vaultManager.unwrapMasterKeyForThisLaptop() else { return }
        let formatted = String(format: "%.0f%%", score * 100)
        try? vaultManager.appendAuditEvent(
            AuditEvent(kind: .faceRejected, appName: appName, detail: "Rejected unknown face on \(appName) (similarity \(formatted))"),
            masterKey: key
        )
        if sessionMasterKey != nil {
            auditEvents = (try? vaultManager.loadAuditLog(masterKey: key)) ?? auditEvents
        }
    }

    public func recordIntruderPhoto(
        pixelBuffer: CVPixelBuffer?,
        appName: String,
        reason: TheftReason
    ) {
        guard manifest?.settings.captureTheftPhotos ?? true else { return }
        let theftManager = theftCapture
        let bufferBox = UnsafePixelBufferBox(pixelBuffer)
        Task.detached(priority: .userInitiated) {
            let savedURL = await theftManager.captureIntruderPhoto(
                latestPixelBuffer: bufferBox.buffer,
                appName: appName,
                reason: reason
            )
            await MainActor.run {
                if let savedURL {
                    self.theftDirectoryURL = savedURL.deletingLastPathComponent()
                }
                guard let key = try? self.vaultManager.unwrapMasterKeyForThisLaptop() else { return }
                let reasonLabel: String
                switch reason {
                case .wrongPassword: reasonLabel = "Wrong password/PIN"
                case .faceMismatch: reasonLabel = "Face did not match owner"
                case .authFailed: reasonLabel = "Biometric authentication failed"
                case .mobileFaceMismatch: reasonLabel = "Mobile unlock face did not match owner"
                }
                let detail = savedURL != nil
                    ? "Theft photo saved (\(reasonLabel)): \(savedURL!.lastPathComponent)"
                    : "Failed unlock attempt (\(reasonLabel))"
                try? self.vaultManager.appendAuditEvent(
                    AuditEvent(
                        kind: .intruderCaptured,
                        appName: appName,
                        detail: detail,
                        photoPath: savedURL?.path
                    ),
                    masterKey: key
                )
                if self.sessionMasterKey != nil {
                    self.auditEvents = (try? self.vaultManager.loadAuditLog(masterKey: key)) ?? self.auditEvents
                }
                self.updateMonitorCache()
            }
        }
    }

    public func clearTheftPhotos() -> Int {
        let dir = theftCapture.resolveTheftDirectory(fallbackBaseDirectory: vaultManager.baseDirectory)
        var deleted = 0
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for url in files where url.pathExtension.lowercased() == "jpg" {
                if (try? FileManager.default.removeItem(at: url)) != nil {
                    deleted += 1
                }
            }
        }
        statusMessage = "Cleared \(deleted) theft photo(s)"
        updateMonitorCache()
        return deleted
    }

    public func clearRecentActivity() -> Bool {
        let activeKey = sessionMasterKey ?? (try? vaultManager.unwrapMasterKeyForThisLaptop())
        guard let key = activeKey else { return false }
        do {
            try vaultManager.clearAuditLog(masterKey: key)
            auditEvents = []
            statusMessage = "Cleared recent activity log"
            updateMonitorCache()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    public func remoteLockMacApp(path: String?, bundleIdentifier: String?) -> Bool {
        guard isInitialized else { return false }
        guard let key = sessionMasterKey ?? (try? vaultManager.unwrapMasterKeyForThisLaptop()) else { return false }

        let targetApp: DiscoveredApp? = discoveredApps.first(where: {
            if let path, $0.path == path { return true }
            if let bid = bundleIdentifier, $0.bundleIdentifier == bid { return true }
            return false
        }) ?? path.flatMap { AppDiscovery.inspectApp(at: URL(fileURLWithPath: $0)) }

        guard let app = targetApp, !app.isSelfApp else { return false }

        // If already in manifest, lock this specific app immediately without clearing other unlocked apps
        if let existing = manifest?.apps.first(where: { $0.originalPath == app.path || $0.bundleIdentifier == app.bundleIdentifier }) {
            if existing.lockMode == .instantGuard {
                _ = appGuardMonitor.relockApp(bundleIdentifier: existing.bundleIdentifier, hideOrTerminate: true)
            }
            try? vaultManager.relockApp(id: existing.id, terminateIfRunning: true, reason: "Locked remotely from mobile")
            processMonitor.untrack(appID: existing.id)
            for running in NSRunningApplication.runningApplications(withBundleIdentifier: existing.bundleIdentifier) {
                running.hide()
            }
            reloadState()
            return true
        }

        do {
            let created = try vaultManager.lockApp(app, mode: .instantGuard, masterKey: key)
            appGuardMonitor.updateGuardedApps(manifest?.apps ?? [created])
            for running in NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier) {
                running.hide()
                _ = running.terminate()
            }
            reloadState()
            return true
        } catch {
            return false
        }
    }

    public func remoteUnlockMacApp(
        id: UUID?,
        bundleIdentifier: String?,
        path: String?,
        faceImageData: Data?
    ) -> RemoteUnlockResult {
        guard isInitialized else {
            return RemoteUnlockResult(ok: false, statusCode: 400, message: "AppLock is not initialized on Mac.")
        }
        guard let key = sessionMasterKey ?? (try? vaultManager.unwrapMasterKeyForThisLaptop()) else {
            return RemoteUnlockResult(ok: false, statusCode: 403, message: "Vault key unavailable.")
        }
        guard let record = manifest?.apps.first(where: {
            if let id, $0.id == id { return true }
            if let path, $0.originalPath == path { return true }
            if let bid = bundleIdentifier, $0.bundleIdentifier == bid { return true }
            return false
        }) else {
            return RemoteUnlockResult(ok: false, statusCode: 404, message: "Locked app not found.")
        }

        let faceGate = verifyMobileFace(
            faceImageData: faceImageData,
            targetName: record.displayName,
            masterKey: key
        )
        guard faceGate.ok else { return faceGate }

        do {
            // Keep app protected in AppLock AND activate/open it on Mac right away!
            if record.lockMode == .instantGuard {
                appGuardMonitor.markUnlocked(
                    bundleIdentifier: record.bundleIdentifier,
                    appPath: record.originalPath,
                    activateInWorkspace: true
                )
                try vaultManager.markAppState(id: record.id, state: .unlockedRunning)
            } else {
                let res = try vaultManager.unlockApp(
                    id: record.id,
                    masterKey: key,
                    authMethod: .appUnlockedFace,
                    launchInWorkspace: true
                )
                if let pid = res.processID {
                    processMonitor.track(pid: pid, appID: record.id)
                }
            }
            try? vaultManager.appendAuditEvent(
                AuditEvent(kind: .appUnlockedFace, appName: record.displayName, detail: "Unlocked \(record.displayName) via Mobile Face Recognition"),
                masterKey: key
            )
            reloadState()
            return RemoteUnlockResult(ok: true, statusCode: 200, message: "Face verified. \(record.displayName) unlocked.", similarityScore: faceGate.similarityScore)
        } catch {
            return RemoteUnlockResult(ok: false, statusCode: 500, message: error.localizedDescription)
        }
    }

    public func remoteUnlockFile(id: UUID, faceImageData: Data?) -> RemoteUnlockResult {
        guard isInitialized else {
            return RemoteUnlockResult(ok: false, statusCode: 400, message: "AppLock is not initialized on Mac.")
        }
        guard let key = sessionMasterKey ?? (try? vaultManager.unwrapMasterKeyForThisLaptop()) else {
            return RemoteUnlockResult(ok: false, statusCode: 403, message: "Vault key unavailable.")
        }
        guard let record = manifest?.files.first(where: { $0.id == id }) else {
            return RemoteUnlockResult(ok: false, statusCode: 404, message: "Locked file or folder not found.")
        }

        let faceGate = verifyMobileFace(
            faceImageData: faceImageData,
            targetName: record.displayName,
            masterKey: key
        )
        guard faceGate.ok else { return faceGate }

        do {
            _ = try vaultManager.unlockFileOrFolder(
                id: id,
                masterKey: key,
                authMethod: .itemUnlockedFace,
                openInWorkspace: true
            )
            reloadState()
            return RemoteUnlockResult(ok: true, statusCode: 200, message: "Face verified. \(record.displayName) unlocked.", similarityScore: faceGate.similarityScore)
        } catch {
            return RemoteUnlockResult(ok: false, statusCode: 500, message: error.localizedDescription)
        }
    }

    private func verifyMobileFace(
        faceImageData: Data?,
        targetName: String,
        masterKey: SymmetricKey
    ) -> RemoteUnlockResult {
        guard let faceImageData, !faceImageData.isEmpty else {
            return RemoteUnlockResult(ok: false, statusCode: 403, message: "Face recognition selfie photo is required to unlock.")
        }
        guard let profile = try? vaultManager.loadEnrolledProfile(masterKey: masterKey) else {
            return RemoteUnlockResult(ok: false, statusCode: 403, message: "No owner face profile enrolled on this computer.")
        }
        guard !profile.templates.isEmpty else {
            return RemoteUnlockResult(
                ok: false,
                statusCode: 403,
                message: "This computer was set up without a camera (Password/PIN mode). Unlock locally or enroll an owner face when a camera is connected."
            )
        }

        let baseThreshold = manifest?.settings.matchThreshold ?? 0.78
        // Slight tolerance for cross-camera differences between phone selfie camera and Mac webcam
        let mobileThreshold = faceEngine.isCoreMLActive ? min(baseThreshold, 0.70) : max(0.74, min(baseThreshold, 0.80))

        let (analysis, match, detectedFacesCount) = faceEngine.matchBestFaceInMobileJPEG(
            faceImageData,
            against: profile,
            threshold: mobileThreshold
        )
        guard
            detectedFacesCount > 0,
            analysis.faceDetected,
            analysis.geometricDescriptor != nil,
            analysis.visionFeaturePrint != nil || analysis.coreMLEmbedding != nil
        else {
            if manifest?.settings.captureTheftPhotos ?? true {
                let saved = try? theftCapture.savePhoto(fromJPEGData: faceImageData, appName: targetName, reason: .mobileFaceMismatch)
                try? vaultManager.appendAuditEvent(
                    AuditEvent(kind: .intruderCaptured, appName: targetName, detail: "Mobile unlock rejected (no clear face detected)", photoPath: saved?.path),
                    masterKey: masterKey
                )
                updateMonitorCache()
            }
            return RemoteUnlockResult(ok: false, statusCode: 403, message: "No clear face detected. Position your face clearly in front of the phone camera.")
        }

        if !match.matched {
            if manifest?.settings.captureTheftPhotos ?? true {
                let saved = try? theftCapture.savePhoto(fromJPEGData: faceImageData, appName: targetName, reason: .mobileFaceMismatch)
                let pct = Int(match.similarityScore * 100)
                try? vaultManager.appendAuditEvent(
                    AuditEvent(kind: .intruderCaptured, appName: targetName, detail: "Rejected mobile face unlock on \(targetName) (\(pct)%)", photoPath: saved?.path),
                    masterKey: masterKey
                )
                updateMonitorCache()
            }
            return RemoteUnlockResult(
                ok: false,
                statusCode: 403,
                message: "Face does not match owner (\(Int(match.similarityScore * 100))%). Photo saved to theft alerts.",
                similarityScore: match.similarityScore
            )
        }

        return RemoteUnlockResult(ok: true, statusCode: 200, message: "Face verified", similarityScore: match.similarityScore)
    }

    public func openTheftFolderInFinder() {
        let dir = theftCapture.resolveTheftDirectory(fallbackBaseDirectory: vaultManager.baseDirectory)
        theftDirectoryURL = dir
        NSWorkspace.shared.open(dir)
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        let plistURL = Self.launchAgentURL()
        do {
            if enabled {
                guard let execPath = Bundle.main.executablePath else { return }
                let dir = plistURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let plist: [String: Any] = [
                    "Label": "com.applock.agent",
                    "ProgramArguments": [execPath, "--background"],
                    "RunAtLoad": true,
                    "KeepAlive": false
                ]
                let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try data.write(to: plistURL, options: [.atomic])
            } else if FileManager.default.fileExists(atPath: plistURL.path) {
                try FileManager.default.removeItem(at: plistURL)
            }
            isLaunchAtLoginEnabled = enabled
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func launchAgentURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.applock.agent.plist")
    }

    public func updateSettings(_ newSettings: VaultSettings) {
        requireAuthenticatedSession { [weak self] key in
            guard let self else { return }
            do {
                self.manifest = try self.vaultManager.updateSettings(newSettings, masterKey: key)
                self.faceEngine.reloadCoreMLModel(
                    modelsDirectory: self.vaultManager.modelsDirectory,
                    explicitModelURL: newSettings.coreMLModelPath.map { URL(fileURLWithPath: $0) }
                )
                self.activeFaceEngineDescription = self.faceEngine.activeEngineDescription
                self.statusMessage = "Settings saved"
                self.reloadState()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func updateAppLockPassword(_ newPassword: String) {
        requireAuthenticatedSession { [weak self] key in
            guard let self else { return }
            do {
                self.manifest = try self.vaultManager.updateAppLockPassword(newPassphrase: newPassword, masterKey: key)
                self.statusMessage = "App Lock password updated"
                self.reloadState()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public var mobilePairingToken: String {
        manifest?.settings.mobileAccessToken ?? ""
    }

    public var localMonitorBaseURL: String? {
        guard isMobileServerRunning, mobileServerPort > 0 else { return nil }
        let host = mobileLANIP ?? "127.0.0.1"
        return "http://\(host):\(mobileServerPort)"
    }

    public var activeRemoteMonitorBaseURL: String? {
        if let active = cloudflareTunnelURL { return active }
        if let named = manifest?.settings.cloudflareNamedTunnelURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !named.isEmpty {
            return named.hasSuffix("/") ? String(named.dropLast()) : named
        }
        return localMonitorBaseURL
    }

    public var webMonitorConnectURL: String? {
        guard let base = activeRemoteMonitorBaseURL, !mobilePairingToken.isEmpty else { return nil }
        return "\(base)/?token=\(mobilePairingToken)"
    }

    public var apkDownloadURL: String? {
        guard let base = activeRemoteMonitorBaseURL else { return nil }
        return "\(base)/download/AppLockMonitor.apk"
    }

    public func resolvedAPKFileURL() -> URL? {
        if let bundled = Bundle.main.url(forResource: "AppLockMonitor", withExtension: "apk"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        let devPath = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("AppLockMonitor.apk")
        if FileManager.default.fileExists(atPath: devPath.path) {
            return devPath
        }
        let workspaceFallback = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/App lock/build/AppLockMonitor.apk")
        if FileManager.default.fileExists(atPath: workspaceFallback.path) {
            return workspaceFallback
        }
        return nil
    }

    public var androidPairDeepLinkURL: String? {
        guard let base = activeRemoteMonitorBaseURL,
              !mobilePairingToken.isEmpty,
              let encodedBase = base.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let encodedToken = mobilePairingToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
        else { return nil }
        var deepLink = "applockmonitor://pair?url=\(encodedBase)&token=\(encodedToken)"
        if let remote = cloudflareTunnelURL?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            deepLink += "&remote=\(remote)"
        }
        if let local = localMonitorBaseURL?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            deepLink += "&local=\(local)"
        }
        return deepLink
    }

    public func syncMobileMonitorServer() {
        mobileLANIP = MobileMonitorServer.localLANIPv4Address()
        guard isInitialized, let settings = manifest?.settings, settings.enableMobileMonitor else {
            mobileServer?.stop()
            mobileServer = nil
            isMobileServerRunning = false
            mobileServerPort = 0
            setCloudflareTunnelEnabled(false)
            syncSleepPrevention()
            return
        }

        if let existing = mobileServer {
            existing.updateToken(settings.mobileAccessToken)
            if existing.activePort > 0 {
                mobileServerPort = existing.activePort
                isMobileServerRunning = true
                if settings.autoStartRemoteTunnel && !isCloudflareTunnelEnabled && CloudflareTunnelManager.locateCloudflaredBinary() != nil {
                    setCloudflareTunnelEnabled(true)
                }
                syncSleepPrevention()
                if let activeURL = cloudflareTunnelURL, settings.autoPublishEncryptedBeacon {
                    publishEncryptedTunnelBeacon(url: activeURL)
                }
                return
            }
        }

        let server = MobileMonitorServer(token: settings.mobileAccessToken, delegate: self)
        do {
            let port = try server.start(preferredPort: settings.mobileMonitorPort)
            mobileServer = server
            mobileServerPort = port
            isMobileServerRunning = true
            if settings.autoStartRemoteTunnel && !isCloudflareTunnelEnabled && CloudflareTunnelManager.locateCloudflaredBinary() != nil {
                setCloudflareTunnelEnabled(true)
            }
            syncSleepPrevention()
        } catch {
            isMobileServerRunning = false
            cloudflareStatusMessage = error.localizedDescription
            syncSleepPrevention()
        }
    }

    public func setCloudflareTunnelEnabled(_ enabled: Bool, forceRestart: Bool = false) {
        tunnelRetryWorkItem?.cancel()
        tunnelRetryWorkItem = nil

        if !enabled {
            tunnelRetryCount = 0
            beaconKeepAliveTask?.cancel()
            beaconKeepAliveTask = nil
            tunnelManager.stop()
            isCloudflareTunnelEnabled = false
            cloudflareTunnelURL = nil
            cloudflareStatusMessage = nil
            updateMonitorCache()
            syncSleepPrevention()
            return
        }
        guard isMobileServerRunning, mobileServerPort > 0 else {
            cloudflareStatusMessage = "Start the Mobile Monitor Server first."
            isCloudflareTunnelEnabled = false
            return
        }
        if !forceRestart && isCloudflareTunnelEnabled && cloudflareTunnelURL != nil {
            if manifest?.settings.autoPublishEncryptedBeacon ?? true, let active = cloudflareTunnelURL {
                publishEncryptedTunnelBeacon(url: active)
            }
            syncSleepPrevention()
            return
        }
        isCloudflareTunnelEnabled = true
        cloudflareStatusMessage = "Starting Cloudflare HTTPS tunnel..."
        syncSleepPrevention()
        do {
            try tunnelManager.start(
                localPort: mobileServerPort,
                namedToken: manifest?.settings.cloudflareTunnelToken,
                namedURL: manifest?.settings.cloudflareNamedTunnelURL,
                onURL: { [weak self] url in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.tunnelRetryCount = 0
                        self.tunnelRetryWorkItem?.cancel()
                        self.tunnelRetryWorkItem = nil
                        self.cloudflareTunnelURL = url
                        self.cloudflareStatusMessage = (self.manifest?.settings.autoPublishEncryptedBeacon ?? true)
                            ? "Anywhere HTTPS tunnel active • Encrypted auto-sync enabled"
                            : "Anywhere HTTPS tunnel active"
                        self.updateMonitorCache()
                        if self.manifest?.settings.autoPublishEncryptedBeacon ?? true {
                            self.publishEncryptedTunnelBeacon(url: url)
                        }
                    }
                },
                onStopped: { [weak self] err in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.beaconKeepAliveTask?.cancel()
                        self.beaconKeepAliveTask = nil
                        self.cloudflareTunnelURL = nil
                        self.updateMonitorCache()
                        let shouldAutoReconnect = self.isCloudflareTunnelEnabled
                            && (self.manifest?.settings.enableMobileMonitor ?? false)
                            && (self.manifest?.settings.autoStartRemoteTunnel ?? false)
                        if shouldAutoReconnect {
                            let isRateLimited = err?.contains("429") == true
                            let schedule: [TimeInterval] = isRateLimited ? [90, 180, 300] : [12, 25, 60, 120]
                            let delay = schedule[min(self.tunnelRetryCount, schedule.count - 1)]
                            self.tunnelRetryCount += 1
                            self.cloudflareStatusMessage = isRateLimited
                                ? "Cloudflare rate-limited quick tunnel (429) — auto-retrying in \(Int(delay))s. Wi-Fi link works immediately."
                                : "Reconnecting Anywhere HTTPS tunnel in \(Int(delay))s..."

                            let item = DispatchWorkItem { [weak self] in
                                guard let self else { return }
                                if self.isCloudflareTunnelEnabled
                                    && self.isMobileServerRunning
                                    && self.cloudflareTunnelURL == nil
                                    && (self.manifest?.settings.autoStartRemoteTunnel ?? false) {
                                    self.setCloudflareTunnelEnabled(true, forceRestart: true)
                                }
                            }
                            self.tunnelRetryWorkItem = item
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
                        } else if self.isCloudflareTunnelEnabled {
                            self.isCloudflareTunnelEnabled = false
                            self.cloudflareStatusMessage = err ?? "Tunnel stopped"
                        }
                    }
                }
            )
        } catch {
            isCloudflareTunnelEnabled = false
            cloudflareStatusMessage = error.localizedDescription
        }
    }

    private func publishEncryptedTunnelBeacon(url: String) {
        let token = mobilePairingToken
        guard !token.isEmpty else { return }
        beaconKeepAliveTask?.cancel()
        beaconKeepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                _ = await RemoteTunnelBeacon.publish(remoteURL: url, token: token)
                try? await Task.sleep(nanoseconds: 25 * 60 * 1_000_000_000)
                guard let self else { break }
                let stillSame = await MainActor.run {
                    self.isCloudflareTunnelEnabled
                        && self.cloudflareTunnelURL == url
                        && (self.manifest?.settings.autoPublishEncryptedBeacon ?? true)
                }
                if !stillSame { break }
            }
        }
    }

    private func syncSleepPrevention() {
        let shouldPreventSleep = isInitialized
            && (manifest?.settings.enableMobileMonitor ?? false)
            && (manifest?.settings.autoStartRemoteTunnel ?? false)
            && (manifest?.settings.keepMacAwakeForRemoteAccess ?? true)

        if shouldPreventSleep {
            if sleepAssertionID == 0 {
                var id: IOPMAssertionID = 0
                let res = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "AppLock Anywhere Mobile Access" as CFString,
                    &id
                )
                if res == kIOReturnSuccess {
                    sleepAssertionID = id
                }
            }
        } else if sleepAssertionID != 0 {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
        }
    }

    public func rotateMobileAccessToken() {
        var updated = manifest?.settings ?? VaultSettings()
        updated.mobileAccessToken = VaultSettings.generateToken()
        updateSettings(updated)
    }

    public func stopBackgroundServices() {
        beaconKeepAliveTask?.cancel()
        beaconKeepAliveTask = nil
        if sleepAssertionID != 0 {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
        }
        tunnelManager.stop()
        mobileServer?.stop()
        appGuardMonitor.stop()
        processMonitor.stop()
    }

    private func updateMonitorCache() {
        let hostName = Host.current().localizedName ?? "Mac"
        let currentManifest = manifest
        let theftDir = theftDirectoryURL
        let theftCount = ((try? FileManager.default.contentsOfDirectory(atPath: theftDir.path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".jpg") }
            .count

        let lockedByPath = Dictionary(
            uniqueKeysWithValues: (currentManifest?.apps ?? []).map { ($0.originalPath, $0) }
        )
        let lockedByBundle = Dictionary(
            uniqueKeysWithValues: (currentManifest?.apps ?? []).map { ($0.bundleIdentifier, $0) }
        )

        let runningBundleIDs = Set(
            NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        )

        var seenRecordIDs = Set<UUID>()
        var appItems: [RemoteMonitorStatusSnapshot.ItemSummary] = []

        for discovered in discoveredApps {
            let isRunning = runningBundleIDs.contains(discovered.bundleIdentifier)
            let existing = lockedByPath[discovered.path] ?? lockedByBundle[discovered.bundleIdentifier]
            if let existing {
                seenRecordIDs.insert(existing.id)
                let isLocked = existing.state == .locked
                appItems.append(
                    RemoteMonitorStatusSnapshot.ItemSummary(
                        id: existing.id,
                        displayName: existing.displayName,
                        bundleIdentifier: existing.bundleIdentifier,
                        path: existing.originalPath,
                        mode: existing.lockMode.shortLabel,
                        state: isLocked ? "locked" : "unlocked",
                        isLocked: isLocked,
                        isProtected: true,
                        isRunningOnMac: isRunning,
                        canToggleLock: true,
                        isDirectory: false
                    )
                )
            } else {
                appItems.append(
                    RemoteMonitorStatusSnapshot.ItemSummary(
                        id: UUID(),
                        displayName: discovered.name,
                        bundleIdentifier: discovered.bundleIdentifier,
                        path: discovered.path,
                        mode: discovered.isSelfApp ? "AppLock" : "Not Locked",
                        state: "unlocked",
                        isLocked: false,
                        isProtected: false,
                        isRunningOnMac: isRunning,
                        canToggleLock: !discovered.isSelfApp,
                        isDirectory: false
                    )
                )
            }
        }

        // Include vaultOnly hidden apps that are no longer on disk in /Applications
        for record in currentManifest?.apps ?? [] where !seenRecordIDs.contains(record.id) {
            let isLocked = record.state == .locked
            appItems.append(
                RemoteMonitorStatusSnapshot.ItemSummary(
                    id: record.id,
                    displayName: record.displayName,
                    bundleIdentifier: record.bundleIdentifier,
                    path: record.originalPath,
                    mode: record.lockMode.shortLabel,
                    state: isLocked ? "locked" : "unlocked",
                    isLocked: isLocked,
                    isProtected: true,
                    isRunningOnMac: runningBundleIDs.contains(record.bundleIdentifier),
                    canToggleLock: true,
                    isDirectory: false
                )
            )
        }

        appItems.sort { lhs, rhs in
            if lhs.isLocked != rhs.isLocked { return lhs.isLocked && !rhs.isLocked }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        let fileItems = (currentManifest?.files ?? []).map {
            let isLocked = $0.state == .locked
            return RemoteMonitorStatusSnapshot.ItemSummary(
                id: $0.id,
                displayName: $0.displayName,
                bundleIdentifier: nil,
                path: $0.originalPath,
                mode: $0.lockMode.shortLabel,
                state: isLocked ? "locked" : "unlocked",
                isLocked: isLocked,
                isProtected: true,
                canToggleLock: true,
                isDirectory: $0.isDirectory
            )
        }

        let lockedAppsCount = (currentManifest?.apps ?? []).filter { $0.state == .locked }.count
        let unlockedProtectedAppsCount = (currentManifest?.apps ?? []).filter { $0.state == .unlockedRunning }.count
        let lockedFilesCount = fileItems.filter { $0.isLocked }.count
        let unlockedFilesCount = fileItems.filter { !$0.isLocked }.count

        let snapshot = RemoteMonitorStatusSnapshot(
            deviceName: hostName,
            hardwareID: hardwareUUIDShort,
            localServerUrl: localMonitorBaseURL,
            remoteTunnelUrl: cloudflareTunnelURL,
            totalAppsCount: appItems.count,
            lockedAppsCount: lockedAppsCount,
            unlockedAppsCount: unlockedProtectedAppsCount,
            lockedFilesCount: lockedFilesCount,
            unlockedFilesCount: unlockedFilesCount,
            theftPhotoCount: theftCount,
            apps: appItems,
            files: fileItems
        )

        var events = auditEvents
        if events.isEmpty, let key = try? vaultManager.unwrapMasterKeyForThisLaptop() {
            events = (try? vaultManager.loadAuditLog(masterKey: key)) ?? []
        }

        monitorCache.update(snapshot: snapshot, events: events, theftDir: theftDir)
    }

    public func importCoreMLModel(from sourceURL: URL) {
        requireAuthenticatedSession { [weak self] key in
            guard let self else { return }
            do {
                try self.vaultManager.ensureDirectoriesExist()
                let destURL = self.vaultManager.modelsDirectory.appendingPathComponent(sourceURL.lastPathComponent)
                if FileManager.default.fileExists(atPath: destURL.path) {
                    try FileManager.default.removeItem(at: destURL)
                }
                try FileManager.default.copyItem(at: sourceURL, to: destURL)
                _ = try CoreMLFaceEmbedder(
                    modelURL: destURL,
                    compiledCacheDirectory: self.vaultManager.modelsDirectory.appendingPathComponent("Compiled", isDirectory: true)
                )
                var updated = self.manifest?.settings ?? VaultSettings()
                updated.coreMLModelPath = destURL.path
                self.manifest = try self.vaultManager.updateSettings(updated, masterKey: key)
                self.faceEngine.reloadCoreMLModel(modelsDirectory: self.vaultManager.modelsDirectory, explicitModelURL: destURL)
                self.activeFaceEngineDescription = self.faceEngine.activeEngineDescription
                self.statusMessage = "Loaded CoreML model \(sourceURL.lastPathComponent). Re-enroll face to index neural embeddings."
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }
}

private final class UnsafePixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer?
    init(_ buffer: CVPixelBuffer?) {
        self.buffer = buffer
    }
}

private final class MonitorSnapshotCache: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot = RemoteMonitorStatusSnapshot(
        deviceName: Host.current().localizedName ?? "Mac",
        hardwareID: "",
        lockedAppsCount: 0,
        unlockedAppsCount: 0,
        lockedFilesCount: 0,
        unlockedFilesCount: 0,
        theftPhotoCount: 0,
        apps: [],
        files: []
    )
    private var events: [AuditEvent] = []
    private var theftDir: URL = VaultManager.defaultBaseDirectory().appendingPathComponent("theft", isDirectory: true)

    func update(snapshot: RemoteMonitorStatusSnapshot, events: [AuditEvent], theftDir: URL) {
        lock.withLock {
            self.snapshot = snapshot
            self.events = events
            self.theftDir = theftDir
        }
    }

    func getSnapshot() -> RemoteMonitorStatusSnapshot {
        lock.withLock { snapshot }
    }

    func getEvents(limit: Int) -> [AuditEvent] {
        lock.withLock { Array(events.prefix(limit)) }
    }

    func getTheftDir() -> URL {
        lock.withLock { theftDir }
    }
}

extension AppState: MobileMonitorDelegate {
    nonisolated public func monitorStatusSnapshot() -> RemoteMonitorStatusSnapshot {
        monitorCache.getSnapshot()
    }

    nonisolated public func monitorRecentEvents(limit: Int) -> [AuditEvent] {
        monitorCache.getEvents(limit: limit)
    }

    nonisolated public func monitorTheftDirectory() -> URL {
        monitorCache.getTheftDir()
    }

    nonisolated public func monitorAPKFileURL() -> URL? {
        if let bundled = Bundle.main.url(forResource: "AppLockMonitor", withExtension: "apk"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        let fallback = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/App lock/build/AppLockMonitor.apk")
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    nonisolated public func monitorLockAll() {
        Task { @MainActor [weak self] in
            self?.relockAllNow()
        }
    }

    nonisolated public func monitorRelockItem(id: UUID) -> Bool {
        let isApp = monitorCache.getSnapshot().apps.contains(where: { $0.id == id && $0.isProtected })
        let isFile = monitorCache.getSnapshot().files.contains(where: { $0.id == id })
        guard isApp || isFile else { return false }
        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor [weak self] in
            if isApp {
                self?.relockRunningApp(appID: id)
            } else if let self {
                let key = self.sessionMasterKey ?? (try? self.vaultManager.unwrapMasterKeyForThisLaptop())
                try? self.vaultManager.relockFileOrFolder(id: id, masterKey: key, reason: "Locked remotely from mobile")
                self.reloadState()
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 8.0)
        return true
    }

    nonisolated public func monitorLockApp(path: String?, bundleIdentifier: String?) -> Bool {
        var result = false
        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor [weak self] in
            result = self?.remoteLockMacApp(path: path, bundleIdentifier: bundleIdentifier) ?? false
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5.0)
        return result
    }

    nonisolated public func monitorUnlockApp(
        id: UUID?,
        bundleIdentifier: String?,
        path: String?,
        faceImageData: Data?
    ) -> RemoteUnlockResult {
        var result = RemoteUnlockResult(ok: false, statusCode: 500, message: "Unlock timed out")
        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor [weak self] in
            result = self?.remoteUnlockMacApp(
                id: id,
                bundleIdentifier: bundleIdentifier,
                path: path,
                faceImageData: faceImageData
            ) ?? result
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 12.0)
        return result
    }

    nonisolated public func monitorUnlockFile(id: UUID, faceImageData: Data?) -> RemoteUnlockResult {
        var result = RemoteUnlockResult(ok: false, statusCode: 500, message: "Unlock timed out")
        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor [weak self] in
            result = self?.remoteUnlockFile(id: id, faceImageData: faceImageData) ?? result
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 15.0)
        return result
    }

    nonisolated public func monitorClearTheftPhotos() -> Int {
        var deleted = 0
        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor [weak self] in
            deleted = self?.clearTheftPhotos() ?? 0
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5.0)
        return deleted
    }

    nonisolated public func monitorClearRecentActivity() -> Bool {
        var cleared = false
        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor [weak self] in
            cleared = self?.clearRecentActivity() ?? false
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5.0)
        return cleared
    }
}
