import AppKit
import Foundation

/// Scans /Applications and ~/Applications for lockable third-party macOS apps,
/// excluding SIP-protected system apps, AppLock itself, and already-installed stubs.
public enum AppDiscovery {
    public static func defaultSearchDirectories() -> [URL] {
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        return [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Utilities", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            userApps
        ]
    }

    public static func discoverApplications(
        in directories: [URL] = defaultSearchDirectories(),
        additionalAppPaths: [String] = []
    ) -> [DiscoveredApp] {
        var seenPaths = Set<String>()
        var results: [DiscoveredApp] = []

        for dir in directories {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for item in items where item.pathExtension == "app" {
                let normalizedPath = item.standardizedFileURL.path
                guard !seenPaths.contains(normalizedPath) else { continue }
                seenPaths.insert(normalizedPath)

                if let app = inspectApp(at: item) {
                    results.append(app)
                }
            }
        }

        for rawPath in additionalAppPaths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let url = URL(fileURLWithPath: trimmed).standardizedFileURL
            guard url.pathExtension.lowercased() == "app" else { continue }
            let normalizedPath = url.path
            guard !seenPaths.contains(normalizedPath) else { continue }
            seenPaths.insert(normalizedPath)

            if let app = inspectApp(at: url) {
                results.append(app)
            }
        }

        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public static func inspectApp(at appURL: URL) -> DiscoveredApp? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: appURL.path) else { return nil }

        let resolvedURL = appURL.resolvingSymlinksInPath()
        let infoPlistURL = resolvedURL.appendingPathComponent("Contents/Info.plist")
        let dict = (NSDictionary(contentsOf: infoPlistURL) as? [String: Any]) ?? [:]

        let isStub = dict["AppLockStubTargetID"] != nil
        let bundleID = (dict["CFBundleIdentifier"] as? String) ?? "unknown.\(appURL.deletingPathExtension().lastPathComponent)"
        let name = (dict["CFBundleDisplayName"] as? String)
            ?? (dict["CFBundleName"] as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
        let version = (dict["CFBundleShortVersionString"] as? String) ?? "1.0"

        var systemProtected = false
        var isSelfApp = false
        var protectionReason: String?

        if resolvedURL.path.hasPrefix("/System/") || resolvedURL.path.hasPrefix("/Library/Apple/") {
            systemProtected = true
            protectionReason = "macOS system app (Instant Lock supported; disk encryption blocked by SIP)"
        } else if bundleID == Bundle.main.bundleIdentifier || bundleID.hasPrefix("com.applock.app") {
            systemProtected = true
            isSelfApp = true
            protectionReason = "AppLock cannot lock itself"
        }

        let needsAdmin = checkNeedsAdminPrivileges(appURL: appURL)
        let iconPath = resolveIconPath(appURL: resolvedURL, infoPlist: dict)
        let sizeBytes = directorySize(at: resolvedURL)

        return DiscoveredApp(
            name: name,
            bundleIdentifier: bundleID,
            version: version,
            path: appURL.standardizedFileURL.path,
            iconPath: iconPath,
            sizeBytes: sizeBytes,
            isSystemProtected: systemProtected,
            isSelfApp: isSelfApp,
            isAlreadyStub: isStub,
            needsAdminPrivileges: needsAdmin,
            protectionReason: protectionReason
        )
    }

    public static func checkNeedsAdminPrivileges(appURL: URL) -> Bool {
        let fm = FileManager.default
        let parentWritable = fm.isWritableFile(atPath: appURL.deletingLastPathComponent().path)
        let appWritable = fm.isWritableFile(atPath: appURL.path)
        if !parentWritable || !appWritable {
            return true
        }
        if let attrs = try? fm.attributesOfItem(atPath: appURL.path),
           let ownerID = attrs[.ownerAccountID] as? NSNumber,
           ownerID.uint32Value == 0,
           geteuid() != 0 {
            return true
        }
        return false
    }

    public static func resolveIconPath(appURL: URL, infoPlist: [String: Any]) -> String? {
        let resourcesDir = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        if var iconFile = infoPlist["CFBundleIconFile"] as? String, !iconFile.isEmpty {
            if !iconFile.hasSuffix(".icns") {
                iconFile += ".icns"
            }
            let candidate = resourcesDir.appendingPathComponent(iconFile)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate.path
            }
        }
        if let contents = try? FileManager.default.contentsOfDirectory(at: resourcesDir, includingPropertiesForKeys: nil),
           let firstIcns = contents.first(where: { $0.pathExtension == "icns" }) {
            return firstIcns.path
        }
        return nil
    }

    public static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
               values.isRegularFile == true {
                total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
            }
        }
        return total
    }
}
