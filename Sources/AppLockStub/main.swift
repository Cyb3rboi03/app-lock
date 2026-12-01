import AppKit
import Foundation

/// Minimal launcher stub placed at the original app location while the real .app is encrypted in the AppLock vault.
/// Wakes AppLock silently in the background without opening the AppLock dashboard window.
@main
struct AppLockStubLauncher {
    static func main() {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let targetID = info["AppLockStubTargetID"] as? String, !targetID.isEmpty else {
            showAlert(message: "This AppLock stub is missing its target application ID.")
            return
        }

        let mainAppPath = info["AppLockMainBundlePath"] as? String
        let customURL = URL(string: "applock://unlock?id=\(targetID)")

        // 1. If AppLock is already running in the background/menu bar, message it silently (do NOT activate Dashboard).
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.applock.app")
        if !running.isEmpty {
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("com.applock.unlockRequest"),
                object: nil,
                userInfo: ["appID": targetID],
                deliverImmediately: true
            )
            return
        }

        // 2. Otherwise launch AppLock silently in the background with `--unlock <appID>` (without activating main window).
        guard let appURL = resolveMainAppURL(storedPath: mainAppPath) else {
            if let customURL, NSWorkspace.shared.open(customURL) {
                return
            }
            showAlert(message: "AppLock.app could not be found. Open AppLock manually to decrypt and launch this application.")
            return
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.arguments = ["--unlock", targetID]

        let semaphore = DispatchSemaphore(value: 0)
        var launchFailed = false
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
            if error != nil {
                launchFailed = true
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 5.0)

        if launchFailed, let customURL {
            _ = NSWorkspace.shared.open(customURL)
        }
    }

    private static func resolveMainAppURL(storedPath: String?) -> URL? {
        var candidates: [URL] = []
        if let storedPath, !storedPath.isEmpty {
            candidates.append(URL(fileURLWithPath: storedPath))
        }
        candidates.append(
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Desktop/AppLock.app")
        )
        candidates.append(URL(fileURLWithPath: "/Applications/AppLock.app"))
        candidates.append(
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/AppLock.app")
        )
        if let lsURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.applock.app") {
            candidates.append(lsURL)
        }

        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func showAlert(message: String) {
        let alert = NSAlert()
        alert.messageText = "AppLock Launcher"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
