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
    private var onPromptUnlock: UnlockPromptCallback?
    private var onStateSync: StateSyncCallback?

    public init() {}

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
            if let terminatedRecord = self.handleApplicationTerminated(bundleIdentifier: bundleID) {
                let sync = self.lock.withLock { self.onStateSync }
                sync?(terminatedRecord.id, .locked)
            }
        }

        let hideObs = wsCenter.addObserver(
            forName: NSWorkspace.didHideApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard
                let self,
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                let bundleID = app.bundleIdentifier
            else { return }
            self.handleApplicationClosedOrHidden(bundleIdentifier: bundleID, runningApp: app)
        }

        let deactivateObs = wsCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard
                let self,
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                let bundleID = app.bundleIdentifier
            else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.checkIfAppClosedAllWindows(bundleIdentifier: bundleID, runningApp: app)
            }
        }

        lock.withLock {
            observers = [launchObs, activateObs, termObs, hideObs, deactivateObs]
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.windowWatchTimer?.invalidate()
            let timer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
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

    private func handleApplicationClosedOrHidden(bundleIdentifier: String, runningApp: NSRunningApplication) {
        let wasUnlocked = lock.withLock { unlockedBundleIDs.contains(bundleIdentifier) }
        guard wasUnlocked else { return }
        if let relocked = relockApp(bundleIdentifier: bundleIdentifier, hideOrTerminate: true) {
            let sync = lock.withLock { onStateSync }
            sync?(relocked.id, .locked)
        }
    }

    private func checkIfAppClosedAllWindows(bundleIdentifier: String, runningApp: NSRunningApplication) {
        let checkState = lock.withLock { () -> (unlocked: Bool, since: Date?, sawWindow: Bool) in
            (unlockedBundleIDs.contains(bundleIdentifier), unlockedSince[bundleIdentifier], sawWindowForBundleID.contains(bundleIdentifier))
        }
        guard checkState.unlocked, !runningApp.isTerminated else { return }
        lock.withLock { _ = sawRunningForBundleID.insert(bundleIdentifier) }

        let pid = runningApp.processIdentifier
        let hasWindow = Self.hasVisibleStandardWindows(forPID: pid)
        if hasWindow {
            lock.withLock { _ = sawWindowForBundleID.insert(bundleIdentifier) }
            return
        }

        let elapsed = checkState.since.map { Date().timeIntervalSince($0) } ?? 999
        if checkState.sawWindow || elapsed >= 8.0 {
            handleApplicationClosedOrHidden(bundleIdentifier: bundleIdentifier, runningApp: runningApp)
        }
    }

    private func pollUnlockedAppWindows() {
        let activeUnlocked = lock.withLock { Array(unlockedBundleIDs) }
        guard !activeUnlocked.isEmpty else { return }

        var runningMap: [String: pid_t] = [:]
        for bundleID in activeUnlocked {
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated }) {
                runningMap[bundleID] = running.processIdentifier
            }
        }
        let visiblePIDs = Self.allPIDsWithVisibleStandardWindows()
        evaluateUnlockedWindowsSnapshot(runningBundleIDs: runningMap, visiblePIDs: visiblePIDs, now: Date())
    }

    /// Evaluates running processes and visible windows for unlocked apps, respecting cold-launch grace periods.
    public func evaluateUnlockedWindowsSnapshot(
        runningBundleIDs: [String: pid_t],
        visiblePIDs: Set<pid_t>,
        now: Date = Date()
    ) {
        let activeUnlocked = lock.withLock { Array(unlockedBundleIDs) }
        guard !activeUnlocked.isEmpty else { return }

        for bundleID in activeUnlocked {
            let (sawRun, sawWin, since) = lock.withLock {
                (sawRunningForBundleID.contains(bundleID), sawWindowForBundleID.contains(bundleID), unlockedSince[bundleID])
            }
            let elapsed = since.map { now.timeIntervalSince($0) } ?? 999

            if let pid = runningBundleIDs[bundleID] {
                lock.withLock { _ = sawRunningForBundleID.insert(bundleID) }
                if visiblePIDs.contains(pid) {
                    lock.withLock { _ = sawWindowForBundleID.insert(bundleID) }
                    continue
                }
                if sawWin || elapsed >= 8.0 {
                    if let relocked = relockApp(bundleIdentifier: bundleID, hideOrTerminate: true) {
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

    private static func hasVisibleStandardWindows(forPID pid: pid_t) -> Bool {
        allPIDsWithVisibleStandardWindows().contains(pid)
    }

    private static func allPIDsWithVisibleStandardWindows() -> Set<pid_t> {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var pids = Set<pid_t>()
        for entry in infoList {
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? -1
            guard layer == 0 else { continue }
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t else { continue }
            if let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
               let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
               rect.width >= 32 && rect.height >= 32 {
                pids.insert(pid)
            }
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
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first {
                running.unhide()
                running.activate(options: [.activateAllWindows])
            }
            if let appPath {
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
