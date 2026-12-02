import AppKit
import CoreGraphics
import Foundation

/// Mobile-style real-time application lock guard for macOS.
/// Monitors application launches and activations so any guarded app is immediately hidden/paused
/// until the owner unlocks it via Face Recognition or App Lock Password/PIN.
public final class AppGuardMonitor: @unchecked Sendable {
    public enum ActivationAction: Equatable, Sendable {
        case ignore
        case alreadyUnlocked
        case promptUnlock(appID: UUID, bundleIdentifier: String, pid: pid_t)
    }

    public typealias UnlockPromptCallback = @Sendable (LockedAppRecord, pid_t) -> Void
    public typealias StateSyncCallback = @Sendable (UUID, LockedAppState) -> Void

    private let lock = NSLock()
    private var guardedByBundleID: [String: LockedAppRecord] = [:]
    private var unlockedBundleIDs: Set<String> = []
    private var unlockedSince: [String: Date] = [:]
    private var sawRunningForBundleID: Set<String> = []
    private var sawWindowForBundleID: Set<String> = []
    private var pausedPIDs: [String: pid_t] = [:]
    private var activePromptBundleIDs: Set<String> = []
    private var observers: [NSObjectProtocol] = []
    private var windowWatchTimer: Timer?
    private var autoRelockOnAppQuit: Bool = true
    private var onPromptUnlock: UnlockPromptCallback?
    private var onStateSync: StateSyncCallback?

    public init() {}

    public func setAutoRelockOnAppQuit(_ enabled: Bool) {
        lock.withLock {
            autoRelockOnAppQuit = enabled
        }
    }

    public func updateGuardedApps(_ apps: [LockedAppRecord]) {
        let guardRecords = apps.filter { $0.lockMode == .instantGuard }
        lock.withLock {
            var next: [String: LockedAppRecord] = [:]
            for r in guardRecords {
                next[r.bundleIdentifier] = r
            }
            guardedByBundleID = next
            // Clean up unlock state for apps that were unlocked/removed from guard list
            unlockedBundleIDs = unlockedBundleIDs.filter { next[$0] != nil }
        }
    }

    public func start(
        onPromptUnlock: @escaping UnlockPromptCallback,
        onStateSync: @escaping StateSyncCallback
    ) {
        lock.withLock {
            self.onPromptUnlock = onPromptUnlock
            self.onStateSync = onStateSync
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        let launchObs = wsCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.handleWorkspaceNotification(note)
        }

        let activateObs = wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.handleWorkspaceNotification(note)
        }

        let termObs = wsCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard
                let self,
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                let bundleID = app.bundleIdentifier
            else { return }
            let shouldAutoRelock = self.lock.withLock { self.autoRelockOnAppQuit }
            guard shouldAutoRelock else { return }

            // Ignore helper/launcher exits when another instance of the same app stays open.
            let anotherInstanceRunning = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleID)
                .contains { !$0.isTerminated && $0.processIdentifier != app.processIdentifier }
            guard !anotherInstanceRunning else { return }

            if let terminatedRecord = self.handleApplicationTerminated(bundleIdentifier: bundleID) {
                let sync = self.lock.withLock { self.onStateSync }
                sync?(terminatedRecord.id, .locked)
            }
        }

        lock.withLock {
            observers = [launchObs, activateObs, termObs]
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.windowWatchTimer?.invalidate()
            let timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                self?.pollUnlockedAppWindows()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.windowWatchTimer = timer
        }
    }

    public func stop() {
        let obs = lock.withLock { () -> [NSObjectProtocol] in
            let copy = observers
            observers.removeAll()
            return copy
        }
        if Thread.isMainThread {
            windowWatchTimer?.invalidate()
            windowWatchTimer = nil
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.windowWatchTimer?.invalidate()
                self?.windowWatchTimer = nil
            }
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for o in obs { wsCenter.removeObserver(o) }
        resumeAllPausedProcesses()
    }

    /// Re-locks a single guarded application immediately (for example, when its window closes or user locks it remotely).
    @discardableResult
    public func relockApp(bundleIdentifier: String, hideOrTerminate: Bool = false) -> LockedAppRecord? {
        let (record, pidToResume) = lock.withLock { () -> (LockedAppRecord?, pid_t?) in
            unlockedBundleIDs.remove(bundleIdentifier)
            unlockedSince.removeValue(forKey: bundleIdentifier)
            sawRunningForBundleID.remove(bundleIdentifier)
            sawWindowForBundleID.remove(bundleIdentifier)
            activePromptBundleIDs.remove(bundleIdentifier)
            let pid = pausedPIDs.removeValue(forKey: bundleIdentifier)
            return (guardedByBundleID[bundleIdentifier], pid)
        }

        if let pid = pidToResume, pid > 0 && pid != getpid() {
            _ = Darwin.kill(pid, SIGCONT)
        }

        if hideOrTerminate {
            DispatchQueue.main.async {
                for running in NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier) {
                    running.hide()
                }
            }
        }
        return record
    }

    private func pollUnlockedAppWindows() {
        let (activeUnlocked, shouldAutoRelock) = lock.withLock { (Array(unlockedBundleIDs), autoRelockOnAppQuit) }
        guard shouldAutoRelock, !activeUnlocked.isEmpty else { return }

        let windowPIDs = Self.allPIDsWithStandardWindows()
        var runningMap: [String: pid_t] = [:]
        var hiddenIDs = Set<String>()
        for bundleID in activeUnlocked {
            let runningInstances = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleID)
                .filter { !$0.isTerminated }
            if runningInstances.isEmpty {
                continue
            }
            if runningInstances.contains(where: { $0.isHidden }) {
                hiddenIDs.insert(bundleID)
            }
            if let matchingWindowApp = runningInstances.first(where: { windowPIDs.contains($0.processIdentifier) }) {
                runningMap[bundleID] = matchingWindowApp.processIdentifier
            } else if let primary = runningInstances.first {
                runningMap[bundleID] = primary.processIdentifier
            }
        }
        evaluateUnlockedWindowsSnapshot(
            runningBundleIDs: runningMap,
            visiblePIDs: windowPIDs,
            hiddenBundleIDs: hiddenIDs,
            now: Date()
        )
    }

    /// Evaluates running processes and windows across all Spaces for unlocked apps, respecting quit preferences and cold-launch grace periods.
    public func evaluateUnlockedWindowsSnapshot(
        runningBundleIDs: [String: pid_t],
        visiblePIDs: Set<pid_t>,
        hiddenBundleIDs: Set<String> = [],
        now: Date = Date()
    ) {
        let (activeUnlocked, shouldAutoRelock) = lock.withLock { (Array(unlockedBundleIDs), autoRelockOnAppQuit) }
        guard shouldAutoRelock, !activeUnlocked.isEmpty else { return }

        for bundleID in activeUnlocked {
            let (sawRun, sawWin, since) = lock.withLock {
                (sawRunningForBundleID.contains(bundleID), sawWindowForBundleID.contains(bundleID), unlockedSince[bundleID])
            }
            let elapsed = since.map { now.timeIntervalSince($0) } ?? 999

            if let pid = runningBundleIDs[bundleID] {
                lock.withLock { _ = sawRunningForBundleID.insert(bundleID) }
                // Switching to another app via Hide (Cmd+H / Stage Manager / Option-Click) must keep the app unlocked.
                if hiddenBundleIDs.contains(bundleID) {
                    continue
                }
                if visiblePIDs.contains(pid) {
                    lock.withLock { _ = sawWindowForBundleID.insert(bundleID) }
                    continue
                }
                // Only auto-lock a still-running app when we previously observed an open window and all real windows have now closed.
                if sawWin {
                    if let relocked = relockApp(bundleIdentifier: bundleID, hideOrTerminate: false) {
                        let sync = lock.withLock { onStateSync }
                        sync?(relocked.id, .locked)
                    }
                }
            } else if sawRun || elapsed >= 8.0 {
                if let relocked = relockApp(bundleIdentifier: bundleID, hideOrTerminate: false) {
                    let sync = lock.withLock { onStateSync }
                    sync?(relocked.id, .locked)
                }
            }
        }
    }

    /// Filters WindowServer entries to distinguish real application windows (on any Space or minimized) from macOS menu bars and offscreen backing stubs.
    public static func isStandardApplicationWindow(
        bounds: CGRect,
        layer: Int,
        alpha: Double,
        isOnscreen: Bool
    ) -> Bool {
        guard layer == 0, alpha > 0.01 else { return false }
        guard bounds.width >= 80, bounds.height >= 80 else { return false }
        // Exclude macOS per-Space menu bar windows pinned at y == 0.
        if bounds.origin.y <= 1 && bounds.height <= 48 && bounds.width >= 300 {
            return false
        }
        // Exclude AppKit's offscreen default 500x500 backing window at x == 0 when no window is onscreen.
        if !isOnscreen
            && abs(bounds.origin.x) < 1.0
            && abs(bounds.width - 500.0) < 0.5
            && abs(bounds.height - 500.0) < 0.5 {
            return false
        }
        return true
    }

    private static func allPIDsWithStandardWindows() -> Set<pid_t> {
        // Use .optionAll rather than .optionOnScreenOnly so windows on other Spaces, behind full-screen apps, or minimized stay detected.
        guard let infoList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var pids = Set<pid_t>()
        for entry in infoList {
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? -1
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            let isOnscreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
            guard
                let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                isStandardApplicationWindow(bounds: rect, layer: layer, alpha: alpha, isOnscreen: isOnscreen)
            else { continue }
            pids.insert(pid)
        }
        return pids
    }

    private func handleWorkspaceNotification(_ notification: Notification) {
        guard
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            let bundleID = app.bundleIdentifier
        else { return }

        let pid = app.processIdentifier
        let action = evaluateActivation(bundleIdentifier: bundleID, pid: pid)

        switch action {
        case .ignore, .alreadyUnlocked:
            return
        case .promptUnlock(_, _, _):
            // Immediately conceal and pause the guarded app so its UI cannot be interacted with
            if pid > 0 && pid != getpid() {
                app.hide()
                _ = Darwin.kill(pid, SIGSTOP)
            }
            if let record = lock.withLock({ guardedByBundleID[bundleID] }) {
                let callback = lock.withLock { onPromptUnlock }
                callback?(record, pid)
            }
        }
    }

    /// Pure state-machine evaluation used by both live observers and unit tests.
    public func evaluateActivation(bundleIdentifier: String, pid: pid_t) -> ActivationAction {
        lock.withLock {
            guard let record = guardedByBundleID[bundleIdentifier] else {
                return .ignore
            }
            if unlockedBundleIDs.contains(bundleIdentifier) {
                return .alreadyUnlocked
            }
            if activePromptBundleIDs.contains(bundleIdentifier) {
                return .ignore
            }
            activePromptBundleIDs.insert(bundleIdentifier)
            if pid > 0 {
                pausedPIDs[bundleIdentifier] = pid
            }
            return .promptUnlock(appID: record.id, bundleIdentifier: bundleIdentifier, pid: pid)
        }
    }

    /// Marks `bundleIdentifier` unlocked for this session, resumes any paused process, and activates/launches the app.
    public func markUnlocked(bundleIdentifier: String, appPath: String?, activateInWorkspace: Bool = true) {
        let pausedPID: pid_t? = lock.withLock {
            unlockedBundleIDs.insert(bundleIdentifier)
            unlockedSince[bundleIdentifier] = Date()
            sawRunningForBundleID.remove(bundleIdentifier)
            sawWindowForBundleID.remove(bundleIdentifier)
            activePromptBundleIDs.remove(bundleIdentifier)
            return pausedPIDs.removeValue(forKey: bundleIdentifier)
        }

        if let pid = pausedPID, pid > 0 && pid != getpid() {
            _ = Darwin.kill(pid, SIGCONT)
        }

        guard activateInWorkspace else { return }

        DispatchQueue.main.async {
            let activeInstances = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleIdentifier)
                .filter { !$0.isTerminated }
            for running in activeInstances {
                running.unhide()
                running.activate(options: [.activateAllWindows])
            }
            if activeInstances.isEmpty, let appPath {
                let url = URL(fileURLWithPath: appPath)
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
            }
        }
    }

    /// Cancels an active unlock prompt: resumes and terminates the blocked process so the app stays locked.
    public func cancelPrompt(bundleIdentifier: String, terminateBlockedProcess: Bool = true) {
        let pausedPID: pid_t? = lock.withLock {
            activePromptBundleIDs.remove(bundleIdentifier)
            return pausedPIDs.removeValue(forKey: bundleIdentifier)
        }

        if let pid = pausedPID, pid > 0 && pid != getpid() {
            _ = Darwin.kill(pid, SIGCONT)
            if terminateBlockedProcess {
                DispatchQueue.main.async { [weak self] in
                    for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier) {
                        if app.processIdentifier == pid {
                            if !app.terminate() {
                                _ = app.forceTerminate()
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                guard let self else { return }
                                if !self.isCurrentlyUnlocked(bundleIdentifier: bundleIdentifier) && !app.isTerminated {
                                    _ = app.forceTerminate()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    public func handleApplicationTerminated(bundleIdentifier: String) -> LockedAppRecord? {
        lock.withLock {
            unlockedBundleIDs.remove(bundleIdentifier)
            unlockedSince.removeValue(forKey: bundleIdentifier)
            sawRunningForBundleID.remove(bundleIdentifier)
            sawWindowForBundleID.remove(bundleIdentifier)
            activePromptBundleIDs.remove(bundleIdentifier)
            pausedPIDs.removeValue(forKey: bundleIdentifier)
            return guardedByBundleID[bundleIdentifier]
        }
    }

    /// Re-locks all guarded apps (e.g., on screen lock, sleep, or manual Lock All).
    public func relockAll(hideRunning: Bool = true) -> [LockedAppRecord] {
        let (lockedRecords, pidsToResume) = lock.withLock { () -> ([LockedAppRecord], [pid_t]) in
            unlockedBundleIDs.removeAll()
            unlockedSince.removeAll()
            sawRunningForBundleID.removeAll()
            sawWindowForBundleID.removeAll()
            activePromptBundleIDs.removeAll()
            let pids = Array(pausedPIDs.values)
            pausedPIDs.removeAll()
            return (Array(guardedByBundleID.values), pids)
        }

        for pid in pidsToResume where pid > 0 && pid != getpid() {
            _ = Darwin.kill(pid, SIGCONT)
        }

        if hideRunning {
            DispatchQueue.main.async {
                for record in lockedRecords {
                    for running in NSRunningApplication.runningApplications(withBundleIdentifier: record.bundleIdentifier) {
                        running.hide()
                    }
                }
            }
        }
        return lockedRecords
    }

    public func isCurrentlyUnlocked(bundleIdentifier: String) -> Bool {
        lock.withLock { unlockedBundleIDs.contains(bundleIdentifier) }
    }

    private func resumeAllPausedProcesses() {
        let pids = lock.withLock { () -> [pid_t] in
            let all = Array(pausedPIDs.values)
            pausedPIDs.removeAll()
            return all
        }
        for pid in pids where pid > 0 && pid != getpid() {
            _ = Darwin.kill(pid, SIGCONT)
        }
    }

    deinit {
        stop()
    }
}
