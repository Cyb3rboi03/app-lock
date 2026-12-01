import AppKit
import Foundation

/// Monitors running unlocked applications, screen lock, and system sleep so plaintext runtime copies
/// are automatically wiped and re-locked the moment an app exits or the Mac locks.
public final class AppProcessMonitor: @unchecked Sendable {
    public typealias RelockHandler = @Sendable (UUID, String) -> Void
    public typealias RelockAllHandler = @Sendable (String) -> Void

    private let lock = NSLock()
    private var trackedApps: [pid_t: UUID] = [:]
    private var observers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var onAppTerminated: RelockHandler?
    private var onSystemLock: RelockAllHandler?

    public init() {}

    public func start(
        onAppTerminated: @escaping RelockHandler,
        onSystemLock: @escaping RelockAllHandler
    ) {
        lock.withLock {
            self.onAppTerminated = onAppTerminated
            self.onSystemLock = onSystemLock
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        let termObs = wsCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard
                let self,
                let runningApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }
            let pid = runningApp.processIdentifier
            let appID = self.lock.withLock { self.trackedApps.removeValue(forKey: pid) }
            if let appID {
                let handler = self.lock.withLock { self.onAppTerminated }
                handler?(appID, "Application quit")
            }
        }

        let sleepObs = wsCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let handler = self.lock.withLock { self.onSystemLock }
            handler?("Display slept")
        }

        let powerSleepObs = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let handler = self.lock.withLock { self.onSystemLock }
            handler?("Mac went to sleep")
        }

        let screenLockObs = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let handler = self.lock.withLock { self.onSystemLock }
            handler?("Screen locked")
        }

        lock.withLock {
            observers = [termObs, sleepObs, powerSleepObs]
            distributedObservers = [screenLockObs]
        }
    }

    public func track(pid: pid_t, appID: UUID) {
        lock.withLock {
            trackedApps[pid] = appID
        }
    }

    public func untrack(appID: UUID) {
        lock.withLock {
            trackedApps = trackedApps.filter { $0.value != appID }
        }
    }

    public func runningPID(for appID: UUID) -> pid_t? {
        lock.withLock {
            trackedApps.first(where: { $0.value == appID })?.key
        }
    }

    public func stop() {
        let (wsObs, distObs) = lock.withLock { () -> ([NSObjectProtocol], [NSObjectProtocol]) in
            let w = observers
            let d = distributedObservers
            observers.removeAll()
            distributedObservers.removeAll()
            return (w, d)
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in wsObs { wsCenter.removeObserver(obs) }
        for obs in distObs { DistributedNotificationCenter.default().removeObserver(obs) }
    }

    deinit {
        stop()
    }
}
