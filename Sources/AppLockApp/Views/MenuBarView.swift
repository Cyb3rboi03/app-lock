import AppLockCore
import SwiftUI

public struct MenuBarView: View {
    @EnvironmentObject private var appState: AppState

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !appState.isInitialized {
                Text("AppLock Not Set Up")
                    .font(.headline)
                Button("Open Setup") {
                    NotificationCenter.default.post(name: NSNotification.Name("com.applock.openDashboard"), object: nil)
                    appState.isEnrollmentPresented = true
                }
            } else {
                let apps = appState.manifest?.apps ?? []
                let files = appState.manifest?.files ?? []
                let runningAppsCount = apps.filter { $0.state == .unlockedRunning }.count
                let unlockedFilesCount = files.filter { $0.state == .unlockedRunning }.count
                let totalUnlocked = runningAppsCount + unlockedFilesCount

                Text("AppLock • \(apps.count) Apps, \(files.count) Files")
                    .font(.headline)

                if totalUnlocked > 0 {
                    Text("\(totalUnlocked) item(s) currently unlocked")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("Lock All Now") {
                        appState.relockAllNow()
                    }
                }

                if !apps.isEmpty {
                    Divider()
                    ForEach(apps.prefix(8)) { record in
                        Button {
                            if record.state == .unlockedRunning {
                                appState.relockRunningApp(appID: record.id)
                            } else {
                                appState.requestUnlockAndLaunch(appID: record.id)
                            }
                        } label: {
                            HStack {
                                Image(systemName: record.state == .unlockedRunning ? "lock.open.fill" : "lock.fill")
                                Text(record.displayName)
                            }
                        }
                    }
                }

                if !files.isEmpty {
                    Divider()
                    ForEach(files.prefix(8)) { item in
                        Button {
                            if item.state == .unlockedRunning {
                                appState.relockItem(id: item.id)
                            } else {
                                appState.requestUnlockAndOpenItem(id: item.id)
                            }
                        } label: {
                            HStack {
                                Image(systemName: item.state == .unlockedRunning ? "lock.open.fill" : (item.isDirectory ? "folder.fill" : "doc.fill"))
                                Text(item.displayName)
                            }
                        }
                    }
                }

                Divider()
                Button("Open AppLock Dashboard") {
                    NotificationCenter.default.post(name: NSNotification.Name("com.applock.openDashboard"), object: nil)
                }
                Button("Open theft Folder") {
                    appState.openTheftFolderInFinder()
                }
            }

            Divider()
            Button("Quit AppLock") {
                appState.relockAllNow()
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(6)
    }
}
