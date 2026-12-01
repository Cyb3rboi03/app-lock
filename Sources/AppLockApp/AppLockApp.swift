import AppKit
import Combine
import SwiftUI

@main
struct AppLockMainApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        MenuBarExtra("AppLock", systemImage: appState.menuBarIconName) {
            MenuBarView()
                .environmentObject(appState)
                .onAppear {
                    appDelegate.bind(appState: appState)
                }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var appState: AppState?
    private var dashboardWindow: NSWindow?
    private var unlockWindow: NSWindow?
    private var cancellable: AnyCancellable?
    private var openDashboardObserver: NSObjectProtocol?
    private var receivedExternalURLOnLaunch = false

    func bind(appState: AppState) {
        guard self.appState !== appState else { return }
        self.appState = appState
        cancellable = appState.$activeUnlockRequest
            .receive(on: RunLoop.main)
            .sink { [weak self] request in
                self?.syncUnlockPanel(for: request, appState: appState)
            }
        if let current = appState.activeUnlockRequest {
            syncUnlockPanel(for: current, appState: appState)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        openDashboardObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("com.applock.openDashboard"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.openDashboardWindow()
            }
        }

        let args = CommandLine.arguments
        let isBackgroundLaunch = args.contains("--unlock")
            || args.contains("--background")
            || args.dropFirst().contains(where: { $0.hasSuffix(".applock") })
        if isBackgroundLaunch {
            NSApp.setActivationPolicy(.accessory)
            return
        }

        // Wait briefly in case macOS launched us for an `applock://` URL event rather than a direct user open.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self else { return }
            if self.receivedExternalURLOnLaunch || (self.appState?.launchedFromTrigger ?? false) {
                NSApp.setActivationPolicy(.accessory)
            } else {
                self.openDashboardWindow()
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        receivedExternalURLOnLaunch = true
        for url in urls {
            appState?.handleIncomingURL(url)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openDashboardWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState?.relockAllNow()
        appState?.stopBackgroundServices()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === unlockWindow {
            appState?.cancelActiveUnlockPrompt()
            return false
        }
        if sender === dashboardWindow {
            dashboardWindow?.orderOut(nil)
            // Drop Dock icon and remain silently active in the Menu Bar / background
            NSApp.setActivationPolicy(.accessory)
            return false
        }
        return true
    }

    func openDashboardWindow() {
        guard let appState else { return }
        NSApp.setActivationPolicy(.regular)

        if dashboardWindow == nil {
            let root = DashboardView().environmentObject(appState)
            let hosting = NSHostingController(rootView: root)
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 940, height: 640),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = "AppLock"
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.center()
            win.contentViewController = hosting
            dashboardWindow = win
        }

        NSApp.activate(ignoringOtherApps: true)
        dashboardWindow?.makeKeyAndOrderFront(nil)
    }

    private func syncUnlockPanel(for request: UnlockSessionRequest?, appState: AppState) {
        if let request {
            let rootView = UnlockPromptView(request: request)
                .environmentObject(appState)
            let hosting = NSHostingController(rootView: rootView)
            let window: NSWindow
            if let existing = unlockWindow {
                existing.contentViewController = hosting
                window = existing
            } else {
                let created = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 490, height: 550),
                    styleMask: [.titled, .closable],
                    backing: .buffered,
                    defer: false
                )
                created.title = "AppLock — Unlock Required"
                created.level = .statusBar
                created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                created.isReleasedWhenClosed = false
                created.delegate = self
                created.center()
                created.contentViewController = hosting
                unlockWindow = created
                window = created
            }
            window.center()
            // Activate only the compact floating unlock dialog without forcing Dashboard open
            if dashboardWindow?.isVisible != true {
                NSApp.setActivationPolicy(.accessory)
            }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            unlockWindow?.orderOut(nil)
            unlockWindow?.contentViewController = nil
        }
    }
}
