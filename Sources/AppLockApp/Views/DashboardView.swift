import AppKit
import AppLockCore
import CoreImage.CIFilterBuiltins
import SwiftUI
import UniformTypeIdentifiers

public struct DashboardView: View {
    @EnvironmentObject private var appState: AppState

    private enum SidebarTab: String, CaseIterable, Identifiable {
        case applications = "Locked Apps"
        case files = "Files & Folders"
        case activity = "Activity Log"
        case mobile = "Mobile Monitor"
        case settings = "Security & Biometrics"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .applications: return "lock.shield.fill"
            case .files: return "folder.fill"
            case .activity: return "clock.arrow.circlepath"
            case .mobile: return "iphone"
            case .settings: return "faceid"
            }
        }
    }

    @State private var selectedTab: SidebarTab = .applications
    @State private var searchText = ""
    @State private var fileSearchText = ""
    @State private var selectedLockMode: LockMode = .instantGuard
    @State private var selectedFileLockMode: FileLockMode = .shortcutStub
    @State private var isDropTargeted = false
    @State private var isAppsDropTargeted = false
    @State private var isAddAppsSheetPresented = false
    @State private var qrMode: Int = 0
    @State private var isReenrolling = false
    @State private var newPassword = ""
    @State private var confirmNewPassword = ""
    @State private var passwordNotice: String?

    public init() {}

    public var body: some View {
        NavigationSplitView {
            List(SidebarTab.allCases, selection: $selectedTab) { tab in
                Label(tab.rawValue, systemImage: tab.icon)
                    .tag(tab)
            }
            .navigationTitle("AppLock")
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Divider()
                    HStack(spacing: 8) {
                        Image(systemName: appState.isInitialized ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(appState.isInitialized ? .green : .orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(appState.isInitialized ? "AppLock Active" : "Setup Required")
                                .font(.caption.weight(.semibold))
                            Text("Mac ID: \(appState.hardwareUUIDShort)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }
            }
        } detail: {
            VStack(spacing: 0) {
                if let progress = appState.busyProgress {
                    HStack(spacing: 12) {
                        ProgressView(value: progress)
                            .frame(width: 180)
                        Text(appState.busyTitle ?? "Working...")
                            .font(.callout.weight(.medium))
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial)
                    Divider()
                }

                if !appState.isInitialized {
                    uninitializedBanner
                } else {
                    if appState.needsMandatoryFaceEnrollment {
                        HStack(spacing: 12) {
                            Image(systemName: "video.badge.checkmark")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Camera Detected — Face Recognition Enrollment Required")
                                    .font(.callout.weight(.semibold))
                                Text("Your computer now has a camera available. Complete your 5-angle owner face scan to activate mandatory biometric lock protection.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Enroll Face Now") {
                                isReenrolling = true
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.orange.opacity(0.14))
                        Divider()
                    }
                    switch selectedTab {
                    case .applications:
                        applicationsTabView
                    case .files:
                        filesTabView
                    case .activity:
                        activityTabView
                    case .mobile:
                        mobileMonitorTabView
                    case .settings:
                        settingsTabView
                    }
                }
            }
        }
        .frame(minWidth: 880, minHeight: 590)
        .sheet(isPresented: $appState.isEnrollmentPresented) {
            EnrollmentWizardView(isReenrollment: false)
                .environmentObject(appState)
        }
        .sheet(isPresented: $isReenrolling) {
            EnrollmentWizardView(isReenrollment: true)
                .environmentObject(appState)
        }
        .sheet(isPresented: $isAddAppsSheetPresented) {
            AddAppsPickerSheet(initialLockMode: selectedLockMode)
                .environmentObject(appState)
        }
        .alert("AppLock", isPresented: Binding(
            get: { appState.errorMessage != nil },
            set: { if !$0 { appState.errorMessage = nil } }
        )) {
            Button("OK") { appState.errorMessage = nil }
        } message: {
            Text(appState.errorMessage ?? "")
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    appState.refreshDiscoveredApps()
                } label: {
                    Label("Refresh Apps", systemImage: "arrow.clockwise")
                }
            }
            if hasAnyUnlockedItems {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        appState.relockAllNow()
                    } label: {
                        Label("Lock All Now", systemImage: "lock.fill")
                    }
                }
            }
        }
    }

    private var hasAnyUnlockedItems: Bool {
        let unlockedApps = appState.manifest?.apps.contains(where: { $0.state == .unlockedRunning }) ?? false
        let unlockedFiles = appState.manifest?.files.contains(where: { $0.state == .unlockedRunning }) ?? false
        return unlockedApps || unlockedFiles
    }

    private var uninitializedBanner: some View {
        ContentUnavailableView {
            Label(
                appState.isCameraAvailable
                    ? "Lock Your Mac Apps, Files & Folders with Face Recognition"
                    : "Lock Apps, Files & Folders (No Camera Detected — Password Mode)",
                systemImage: appState.isCameraAvailable ? "faceid" : "lock.shield.fill"
            )
        } description: {
            Text(
                appState.isCameraAvailable
                    ? "Camera detected on this computer: Face Recognition is mandatory during setup alongside your App Lock Password/PIN."
                    : "No camera facility detected on this computer: Face Recognition is optional. Set up AppLock with your Password/PIN, and connect a camera anytime later if you want Face Unlock."
            )
        } actions: {
            Button("Set Up AppLock") {
                appState.isEnrollmentPresented = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }

    // MARK: - Locked Apps Tab (Shows only user-selected locked apps)

    private var applicationsTabView: some View {
        let lockedApps = appState.manifest?.apps ?? []
        let filtered = lockedApps.filter { record in
            if searchText.isEmpty { return true }
            return record.displayName.localizedCaseInsensitiveContains(searchText)
                || record.bundleIdentifier.localizedCaseInsensitiveContains(searchText)
                || record.originalPath.localizedCaseInsensitiveContains(searchText)
        }

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    appState.refreshDiscoveredApps()
                    isAddAppsSheetPresented = true
                } label: {
                    Label("Add Apps", systemImage: "plus.app.fill")
                }
                .buttonStyle(.borderedProminent)

                TextField("Search locked apps...", text: $searchText)
                    .textFieldStyle(.roundedBorder)
            }
            .padding(12)
            Divider()

            ZStack {
                if lockedApps.isEmpty {
                    ContentUnavailableView {
                        Label("No Locked Apps Yet", systemImage: "lock.open")
                    } description: {
                        Text("Click Add Apps above to see installed apps on your Mac and select only the specific apps you want to lock (or drag .app bundles here).")
                    } actions: {
                        Button {
                            appState.refreshDiscoveredApps()
                            isAddAppsSheetPresented = true
                        } label: {
                            Label("Add Apps", systemImage: "plus.app.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                } else if filtered.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    List(filtered) { record in
                        HStack(spacing: 14) {
                            vaultAppIcon(for: record)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    Text(record.displayName)
                                        .font(.headline)
                                    statusBadge(for: record)
                                }
                                Text(record.originalPath)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 10) {
                                    Text(record.lockMode.title)
                                    if record.encryptedSizeBytes > 0 {
                                        Text("•")
                                        Text("Vault \(ByteCountFormatter.string(fromByteCount: record.encryptedSizeBytes, countStyle: .file))")
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if record.state == .unlockedRunning {
                                Button("Lock Now") {
                                    appState.relockRunningApp(appID: record.id)
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Button("Unlock & Open") {
                                    appState.requestUnlockAndLaunch(appID: record.id)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            Button("Remove Lock") {
                                appState.requestPermanentRestore(appID: record.id)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .overlay {
                if isAppsDropTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .background(Color.accentColor.opacity(0.08))
                        .padding(10)
                }
            }
            .onDrop(of: [UTType.fileURL], isTargeted: $isAppsDropTargeted) { providers in
                handleDroppedProviders(providers)
            }
        }
        .onAppear {
            selectedLockMode = appState.manifest?.settings.defaultLockMode ?? .instantGuard
        }
        .navigationTitle("Locked Apps (\(lockedApps.count))")
    }

    // MARK: - Files & Folders Tab (Shows only user-selected locked files & folders)

    private var filesTabView: some View {
        let items = appState.manifest?.files ?? []
        let filteredItems = items.filter { item in
            if fileSearchText.isEmpty { return true }
            return item.displayName.localizedCaseInsensitiveContains(fileSearchText)
                || item.originalPath.localizedCaseInsensitiveContains(fileSearchText)
        }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    pickFilesOrFolders(canChooseFiles: true, canChooseDirectories: true)
                } label: {
                    Label("Add Files / Folders", systemImage: "plus.circle.fill")
                }
                .buttonStyle(.borderedProminent)

                TextField("Search locked files & folders...", text: $fileSearchText)
                    .textFieldStyle(.roundedBorder)

                Picker("Mode", selection: $selectedFileLockMode) {
                    ForEach(FileLockMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .frame(width: 240)
            }
            .padding(12)
            Divider()

            ZStack {
                if items.isEmpty {
                    ContentUnavailableView {
                        Label("No Locked Files or Folders Yet", systemImage: "folder.badge.gearshape")
                    } description: {
                        Text("Click Add Files / Folders above (or drag & drop here) to select the specific files or folders you want to encrypt and lock.")
                    } actions: {
                        Button {
                            pickFilesOrFolders(canChooseFiles: true, canChooseDirectories: true)
                        } label: {
                            Label("Add Files / Folders", systemImage: "plus.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                } else if filteredItems.isEmpty {
                    ContentUnavailableView.search(text: fileSearchText)
                } else {
                    List {
                        ForEach(filteredItems) { item in
                            let isUnlocked = item.state == .unlockedRunning
                            HStack(spacing: 14) {
                                Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                                    .font(.system(size: 28))
                                    .foregroundStyle(isUnlocked ? .orange : .blue)
                                    .frame(width: 38, height: 38)

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Text(item.displayName)
                                            .font(.headline)
                                        Text(isUnlocked ? "Unlocked" : item.lockMode.shortLabel)
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(isUnlocked ? Color.orange.opacity(0.2) : Color.green.opacity(0.18)))
                                            .foregroundStyle(isUnlocked ? .orange : .green)
                                    }
                                    Text(item.originalPath)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text("Encrypted \(ByteCountFormatter.string(fromByteCount: item.encryptedSizeBytes, countStyle: .file))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                if isUnlocked {
                                    Button("Re-Lock & Save") {
                                        appState.relockItem(id: item.id)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.orange)
                                } else {
                                    Button("Unlock & Open") {
                                        appState.requestUnlockAndOpenItem(id: item.id)
                                    }
                                    .buttonStyle(.borderedProminent)
                                }

                                Button("Decrypt & Restore") {
                                    appState.requestPermanentRestoreItem(id: item.id)
                                }
                                .buttonStyle(.bordered)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .background(Color.accentColor.opacity(0.08))
                        .padding(10)
                }
            }
            .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDroppedProviders(providers)
            }
        }
        .navigationTitle("Files & Folders (\(items.count))")
    }

    private func pickFilesOrFolders(canChooseFiles: Bool, canChooseDirectories: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = canChooseFiles
        panel.canChooseDirectories = canChooseDirectories
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        if canChooseFiles && canChooseDirectories {
            panel.message = "Select any files or folders to encrypt with AES-256-GCM"
        } else {
            panel.message = canChooseDirectories
                ? "Select folders to encrypt with AES-256-GCM"
                : "Select files to encrypt with AES-256-GCM"
        }
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            routePickedURLs(panel.urls)
        }
    }

    private func routePickedURLs(_ urls: [URL]) {
        let standardized = urls.map(\.standardizedFileURL)
        let apps = standardized.filter { $0.pathExtension.lowercased() == "app" }
        let filesAndFolders = standardized.filter { $0.pathExtension.lowercased() != "app" }
        if !apps.isEmpty {
            appState.addAndLockCustomApps(urls: apps, mode: selectedLockMode)
        }
        if !filesAndFolders.isEmpty {
            appState.lockFilesOrFolders(urls: filesAndFolders, mode: selectedFileLockMode)
        }
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    lock.withLock { urls.append(url) }
                } else if let url = item as? URL {
                    lock.withLock { urls.append(url) }
                }
            }
        }

        group.notify(queue: .main) {
            if !urls.isEmpty {
                routePickedURLs(urls)
            }
        }
        return !providers.isEmpty
    }

    @ViewBuilder
    private func vaultAppIcon(for record: LockedAppRecord) -> some View {
        if let url = appState.vaultManager.iconURL(for: record), let img = NSImage(contentsOf: url) {
            Image(nsImage: img)
                .resizable()
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 9))
        } else {
            Image(systemName: "app.badge.checkmark")
                .font(.system(size: 28))
                .frame(width: 40, height: 40)
        }
    }

    private func statusBadge(for record: LockedAppRecord) -> some View {
        let isUnlocked = record.state == .unlockedRunning
        return Text(isUnlocked ? "Temporarily Unlocked" : record.lockMode.shortLabel)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(isUnlocked ? Color.orange.opacity(0.2) : Color.green.opacity(0.18)))
            .foregroundStyle(isUnlocked ? .orange : .green)
    }

    // MARK: - Activity Log Tab

    private var activityTabView: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Theft Folder: \(appState.theftDirectoryURL.path)", systemImage: "folder.badge.person.crop")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Clear Photos") {
                    _ = appState.clearTheftPhotos()
                }
                .buttonStyle(.bordered)
                if appState.hasSessionMasterKey {
                    Button("Clear Activity") {
                        _ = appState.clearRecentActivity()
                    }
                    .buttonStyle(.bordered)
                }
                Button("Open theft Folder") {
                    appState.openTheftFolderInFinder()
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Divider()

            if !appState.hasSessionMasterKey {
                ContentUnavailableView {
                    Label("Encrypted Activity Log", systemImage: "lock.doc")
                } description: {
                    VStack(spacing: 4) {
                        Text("Verify with Face Recognition or Password to inspect recent unlock and intruder photo events.")
                        if appState.needsStrictFaceReenrollment {
                            Text("Tip: Re-Enroll Owner Face once in Settings -> Security & Biometrics for stricter inner-face texture verification.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                } actions: {
                    Button("Unlock Activity Log") {
                        appState.requestSessionUnlock()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if appState.auditEvents.isEmpty {
                ContentUnavailableView("No Activity Recorded", systemImage: "clock")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(appState.auditEvents) { event in
                    HStack(spacing: 12) {
                        Image(systemName: iconForEvent(event.kind))
                            .foregroundStyle(colorForEvent(event.kind))
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(event.detail)
                                .font(.callout.weight(.medium))
                            Text(event.timestamp.formatted(date: .abbreviated, time: .standard))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let photoPath = event.photoPath, let img = NSImage(contentsOfFile: photoPath) {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: photoPath)])
                            } label: {
                                Image(nsImage: img)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 56, height: 42)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .strokeBorder(Color.red.opacity(0.6), lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help("Reveal intruder photo in Finder")
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .navigationTitle("Activity Log")
    }

    private func iconForEvent(_ kind: AuditEventKind) -> String {
        switch kind {
        case .vaultCreated: return "checkmark.shield"
        case .faceEnrolled: return "faceid"
        case .appLocked, .itemLocked: return "lock.fill"
        case .appUnlockedFace, .itemUnlockedFace: return "faceid"
        case .appUnlockedTouchID, .itemUnlockedTouchID: return "touchid"
        case .appUnlockedPassphrase, .itemUnlockedPassphrase: return "key.fill"
        case .faceRejected: return "exclamationmark.triangle.fill"
        case .intruderCaptured: return "camera.badge.ellipsis"
        case .appRelocked, .itemRelocked: return "lock.rotation"
        case .appRestored, .itemRestored: return "arrow.uturn.backward.circle"
        case .settingsChanged: return "gearshape"
        }
    }

    private func colorForEvent(_ kind: AuditEventKind) -> Color {
        switch kind {
        case .faceRejected, .intruderCaptured: return .red
        case .appLocked, .appRelocked, .itemLocked, .itemRelocked: return .green
        case .appUnlockedFace, .appUnlockedTouchID, .appUnlockedPassphrase,
             .itemUnlockedFace, .itemUnlockedTouchID, .itemUnlockedPassphrase:
            return .blue
        default: return .secondary
        }
    }

    // MARK: - Mobile Monitor Tab

    private var mobileMonitorTabView: some View {
        let current = appState.manifest?.settings ?? VaultSettings()
        let qrPayload: String? = {
            switch qrMode {
            case 0: return appState.apkDownloadURL
            case 1: return appState.androidPairDeepLinkURL
            default: return appState.webMonitorConnectURL
            }
        }()

        return Form {
            Section("Mobile Connection Server") {
                Toggle("Enable Mobile Monitor Server", isOn: binding(for: current, keyPath: \.enableMobileMonitor))

                HStack {
                    Label(
                        appState.isMobileServerRunning
                            ? "Listening on port \(appState.mobileServerPort) (\(appState.mobileLANIP ?? "localhost"))"
                            : "Server stopped",
                        systemImage: appState.isMobileServerRunning ? "checkmark.circle.fill" : "xmark.circle"
                    )
                    .foregroundStyle(appState.isMobileServerRunning ? .green : .secondary)
                    Spacer()
                }

                Toggle("Enable Remote Access Anywhere (Cloudflare HTTPS Tunnel)", isOn: Binding(
                    get: { current.autoStartRemoteTunnel || appState.isCloudflareTunnelEnabled },
                    set: { enabled in
                        var updated = appState.manifest?.settings ?? current
                        updated.autoStartRemoteTunnel = enabled
                        appState.updateSettings(updated)
                        appState.setCloudflareTunnelEnabled(enabled, forceRestart: enabled)
                    }
                ))

                Toggle("Auto-sync Anywhere URL via encrypted relay (no QR re-scan after Mac restart)", isOn: binding(for: current, keyPath: \.autoPublishEncryptedBeacon))

                Toggle("Keep Mac network awake when display sleeps (reach Mac while away)", isOn: binding(for: current, keyPath: \.keepMacAwakeForRemoteAccess))

                Toggle("Start AppLock automatically when Mac logs in", isOn: Binding(
                    get: { appState.isLaunchAtLoginEnabled },
                    set: { appState.setLaunchAtLogin($0) }
                ))

                if let msg = appState.cloudflareStatusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(appState.cloudflareTunnelURL != nil ? .green : .orange)
                }

                if let apkLink = appState.apkDownloadURL {
                    LabeledContent("Direct APK Install Link", value: apkLink)
                }
                if let remoteURL = appState.cloudflareTunnelURL {
                    LabeledContent("Anywhere HTTPS URL", value: remoteURL)
                }
                if let localURL = appState.localMonitorBaseURL {
                    LabeledContent("Local Wi-Fi URL", value: localURL)
                }
                LabeledContent("Pairing Token", value: appState.mobilePairingToken)

                DisclosureGroup("Optional Permanent Cloudflare Tunnel (Never Rotates / Zero 429)") {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField(
                            "Permanent Tunnel HTTPS URL (e.g. https://mac.yourdomain.com)",
                            text: Binding(
                                get: { current.cloudflareNamedTunnelURL ?? "" },
                                set: { val in
                                    var updated = appState.manifest?.settings ?? current
                                    updated.cloudflareNamedTunnelURL = val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : val
                                    appState.updateSettings(updated)
                                }
                            )
                        )
                        .textFieldStyle(.roundedBorder)

                        SecureField(
                            "Cloudflare Zero Trust Tunnel Token",
                            text: Binding(
                                get: { current.cloudflareTunnelToken ?? "" },
                                set: { val in
                                    var updated = appState.manifest?.settings ?? current
                                    updated.cloudflareTunnelToken = val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : val
                                    appState.updateSettings(updated)
                                }
                            )
                        )
                        .textFieldStyle(.roundedBorder)

                        Text("Leave blank for free automatic TryCloudflare Anywhere URLs + encrypted auto-sync. Add your Cloudflare Zero Trust tunnel token + URL above for a fixed permanent URL that never changes.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                }

                HStack {
                    if let apkLink = appState.apkDownloadURL {
                        Button("Copy APK Install Link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(apkLink, forType: .string)
                        }
                    }
                    if let webURL = appState.webMonitorConnectURL {
                        Button("Copy Web Monitor Link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(webURL, forType: .string)
                        }
                    }
                    if let apkFile = appState.resolvedAPKFileURL() {
                        Button("Show APK in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([apkFile])
                        }
                    }
                    Button("Rotate Token") {
                        appState.rotateMobileAccessToken()
                    }
                }
            }

            Section("Install APK & Pair Mobile Device") {
                Picker("QR Code Target", selection: $qrMode) {
                    Text("1. Download Android APK").tag(0)
                    Text("2. Pair Android APK").tag(1)
                    Text("3. Browser / iPhone Web App").tag(2)
                }
                .pickerStyle(.segmented)

                if let qrPayload, let qrImage = generateQRCode(from: qrPayload) {
                    HStack(spacing: 20) {
                        Image(nsImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 170, height: 170)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 12).fill(.white))

                        VStack(alignment: .leading, spacing: 8) {
                            Text(qrDescription(for: qrMode))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Text("Tip: Turn on Cloudflare HTTPS Tunnel above to install & monitor over mobile data anywhere.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6)
                } else {
                    Text("Enable the Mobile Monitor Server above to generate your download & pairing QR code.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Mobile Monitor")
    }

    private func qrDescription(for mode: Int) -> String {
        switch mode {
        case 0:
            return "Scan with your Android phone camera to download & install AppLockMonitor.apk directly from your Mac."
        case 1:
            return "After installing AppLock Monitor, scan this QR code to pair your phone automatically."
        default:
            return "Scan with any phone (Android or iPhone) to open the live Mobile Monitor dashboard in Chrome/Safari."
        }
    }

    private func generateQRCode(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }

    // MARK: - Settings Tab

    private var settingsTabView: some View {
        let current = appState.manifest?.settings ?? VaultSettings()
        let sampleCount = appState.manifest?.profile?.sampleCount ?? 0
        let policy = appState.currentCameraPolicy
        return Form {
            Section("Biometric Profile") {
                LabeledContent("Owner", value: appState.manifest?.profile?.ownerName ?? "Not enrolled")
                LabeledContent("Camera Auto-Detection", value: appState.isCameraAvailable
                               ? "Detected (Face Recognition Mandatory)"
                               : "Not Detected (Face Recognition Optional)")
                LabeledContent("Face Templates", value: sampleCount > 0
                               ? "\(sampleCount) encrypted angles"
                               : "0 (Password / PIN mode)")
                LabeledContent("Face Engine", value: appState.activeFaceEngineDescription)
                LabeledContent("Hardware Mac Binding", value: "IOPlatformUUID (\(appState.hardwareUUIDShort)) + Keychain")

                if appState.needsMandatoryFaceEnrollment {
                    Label("Camera detected with no face profile yet — Face Recognition is mandatory when a camera is available. Click 'Enroll Owner Face' below.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if appState.needsStrictFaceReenrollment {
                    Label("Re-Enroll Owner Face Recommended (Strict Anti-Stranger Texture) — your existing profile uses legacy descriptors without inner-face texture verification.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                HStack {
                    Button(sampleCount == 0 ? "Enroll Owner Face" : "Re-Enroll Owner Face") {
                        isReenrolling = true
                    }
                    .disabled(!appState.isCameraAvailable)
                    Button("Import CoreML Face Model (.mlmodel)") {
                        pickCoreMLModel()
                    }
                }
                if !appState.isCameraAvailable {
                    Text("Connect a built-in or USB camera to enroll Face Recognition (optional without camera).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Unlock Methods on Lock Screen") {
                Toggle("Silent background face check only (never show Unlock popup on locked apps)", isOn: binding(for: current, keyPath: \.silentBackgroundOnly))
                    .disabled(!policy.isFaceVerificationActive)
                Toggle("Silent background face unlock (unlocks without opening AppLock)", isOn: binding(for: current, keyPath: \.backgroundFaceUnlock))
                    .disabled(!policy.isFaceVerificationActive)
                Toggle("Face Recognition (Webcam)", isOn: .constant(appState.isCameraAvailable && sampleCount > 0))
                    .disabled(true)
                Text(appState.isCameraAvailable
                     ? "Mandatory whenever a camera is connected to this computer."
                     : "Optional — inactive while no camera is detected (automatically activates when a camera is connected).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle(
                    "App Lock Password / PIN",
                    isOn: policy.isPasswordUnlockForced ? .constant(true) : binding(for: current, keyPath: \.allowPasswordUnlock)
                )
                .disabled(policy.isPasswordUnlockForced)
                Toggle("Require blink / head-turn liveness on fallback screen", isOn: binding(for: current, keyPath: \.requireBlinkLiveness))
                Toggle("Capture intruder photo in 'theft' folder on failed unlock", isOn: binding(for: current, keyPath: \.captureTheftPhotos))
                HStack {
                    LabeledContent("Theft Folder", value: appState.theftDirectoryURL.path)
                    Button("Open") {
                        appState.openTheftFolderInFinder()
                    }
                }
                VStack(alignment: .leading) {
                    Text("Face Match Sensitivity: \(Int(current.matchThreshold * 100))%")
                    Slider(value: binding(for: current, keyPath: \.matchThreshold), in: 0.65...0.92, step: 0.01)
                }
            }

            Section("Change App Lock Password / PIN") {
                SecureField("New Password or PIN (min 4 characters)", text: $newPassword)
                SecureField("Confirm New Password or PIN", text: $confirmNewPassword)
                HStack {
                    Button("Update Password / PIN") {
                        changePassword()
                    }
                    .disabled(newPassword.count < 4 || newPassword != confirmNewPassword)
                    if let passwordNotice {
                        Text(passwordNotice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Background & Automatic Re-Lock") {
                Toggle("Start AppLock silently in background when Mac logs in", isOn: Binding(
                    get: { appState.isLaunchAtLoginEnabled },
                    set: { appState.setLaunchAtLogin($0) }
                ))
                Picker("Default Lock Mode", selection: binding(for: current, keyPath: \.defaultLockMode)) {
                    ForEach(LockMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Toggle("Auto-lock again when unlocked app quits", isOn: binding(for: current, keyPath: \.autoRelockOnAppQuit))
                Toggle("Auto-lock all apps when Mac sleeps or screen locks", isOn: binding(for: current, keyPath: \.autoRelockOnScreenLock))
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Security & Biometrics")
    }

    private func changePassword() {
        guard newPassword.count >= 4, newPassword == confirmNewPassword else {
            passwordNotice = "Passwords must match and be at least 4 characters."
            return
        }
        appState.updateAppLockPassword(newPassword)
        newPassword = ""
        confirmNewPassword = ""
        passwordNotice = "Password updated"
    }

    private func binding<T>(for base: VaultSettings, keyPath: WritableKeyPath<VaultSettings, T>) -> Binding<T> {
        Binding(
            get: { (appState.manifest?.settings ?? base)[keyPath: keyPath] },
            set: { newValue in
                var copy = appState.manifest?.settings ?? base
                copy[keyPath: keyPath] = newValue
                appState.updateSettings(copy)
            }
        )
    }

    private func pickCoreMLModel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Select a MobileFaceNet or FaceNet .mlmodel / .mlpackage / .mlmodelc file"
        if panel.runModal() == .OK, let url = panel.url {
            appState.importCoreMLModel(from: url)
        }
    }
}

private struct AddAppsPickerSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var selectedPaths: Set<String> = []
    @State private var customApps: [DiscoveredApp] = []
    @State private var lockMode: LockMode

    init(initialLockMode: LockMode) {
        _lockMode = State(initialValue: initialLockMode)
    }

    private var allAvailableApps: [DiscoveredApp] {
        let lockedPaths = Set((appState.manifest?.apps ?? []).map(\.originalPath))
        let lockedBundleIDs = Set((appState.manifest?.apps ?? []).map(\.bundleIdentifier))
        var mergedByPath: [String: DiscoveredApp] = [:]
        for app in appState.discoveredApps + customApps {
            guard !app.isSelfApp,
                  !lockedPaths.contains(app.path),
                  !lockedBundleIDs.contains(app.bundleIdentifier)
            else { continue }
            mergedByPath[app.path] = app
        }
        return mergedByPath.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private var availableApps: [DiscoveredApp] {
        let all = allAvailableApps
        if searchText.isEmpty { return all }
        return all.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.bundleIdentifier.localizedCaseInsensitiveContains(searchText)
                || $0.path.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var selectedApps: [DiscoveredApp] {
        allAvailableApps.filter { selectedPaths.contains($0.path) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "plus.app.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add Apps to Lock")
                        .font(.title3.weight(.semibold))
                    Text("Select only the specific apps you want to add, or browse for any .app on your Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    browseCustomApp()
                } label: {
                    Label("Browse (.app)...", systemImage: "folder")
                }
                .buttonStyle(.bordered)
            }
            .padding(16)
            Divider()

            HStack(spacing: 10) {
                TextField("Search apps on your Mac...", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                Picker("Mode", selection: $lockMode) {
                    ForEach(LockMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .frame(width: 240)
            }
            .padding(12)
            Divider()

            if availableApps.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Apps", systemImage: "app.dashed")
                } description: {
                    Text("Try clearing your search, or click Browse (.app)... above to pick an app from anywhere on your Mac.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(availableApps) { app in
                    let isSelected = selectedPaths.contains(app.path)
                    Button {
                        if isSelected {
                            selectedPaths.remove(app.path)
                        } else {
                            selectedPaths.insert(app.path)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                                .resizable()
                                .frame(width: 34, height: 34)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(app.name)
                                        .font(.headline)
                                    Text("v\(app.version)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if app.isSystemProtected {
                                        Text("System")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.secondary.opacity(0.16)))
                                    }
                                }
                                Text("\(app.path) • \(ByteCountFormatter.string(fromByteCount: app.sizeBytes, countStyle: .file))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                        .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()
            HStack {
                Text("\(selectedPaths.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !selectedPaths.isEmpty {
                    Button("Clear") {
                        selectedPaths.removeAll()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                Button("Add & Lock (\(selectedPaths.count))") {
                    let chosen = selectedApps
                    dismiss()
                    if !chosen.isEmpty {
                        appState.lockApplications(chosen, mode: lockMode)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedPaths.isEmpty)
            }
            .padding(14)
        }
        .frame(width: 660, height: 560)
        .onAppear {
            if appState.discoveredApps.isEmpty {
                appState.refreshDiscoveredApps()
            }
        }
    }

    private func browseCustomApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = [.applicationBundle, .application]
        panel.message = "Select any apps (.app) from your Mac"
        if panel.runModal() == .OK {
            for url in panel.urls {
                if let app = AppDiscovery.inspectApp(at: url.standardizedFileURL), !app.isSelfApp {
                    if !customApps.contains(where: { $0.path == app.path }) {
                        customApps.append(app)
                    }
                    selectedPaths.insert(app.path)
                }
            }
        }
    }
}
