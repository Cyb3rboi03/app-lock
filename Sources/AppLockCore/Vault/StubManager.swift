import AppKit
import Foundation

/// Builds lightweight macOS Stub .app bundles with the target app's exact icon and name,
/// and handles atomic privileged/unprivileged file swaps.
public enum StubManager {
    public static func locateStubBinary(explicitURL: URL? = nil) throws -> URL {
        var candidates: [URL] = []
        if let explicitURL {
            candidates.append(explicitURL)
        }
        if let resourceStub = Bundle.main.url(forResource: "AppLockStub", withExtension: nil) {
            candidates.append(resourceStub)
        }
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(execDir.appendingPathComponent("AppLockStub"))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent(".build/debug/AppLockStub"))
        candidates.append(cwd.appendingPathComponent(".build/release/AppLockStub"))

        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw AppLockError.stubBuildFailed("Could not locate compiled AppLockStub executable")
    }

    /// Exports a `.icns` icon file for any macOS app (including apps whose icon is embedded in Assets.car).
    @MainActor
    public static func exportAppIconICNS(from appURL: URL, to destinationICNS: URL, workingDirectory: URL? = nil) -> Bool {
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
        let info = (NSDictionary(contentsOf: infoURL) as? [String: Any]) ?? [:]
        if let existingIconPath = AppDiscovery.resolveIconPath(appURL: appURL, infoPlist: info) {
            do {
                if FileManager.default.fileExists(atPath: destinationICNS.path) {
                    try FileManager.default.removeItem(at: destinationICNS)
                }
                try FileManager.default.copyItem(at: URL(fileURLWithPath: existingIconPath), to: destinationICNS)
                return true
            } catch {
                // Fall back to NSWorkspace rendered icon below
            }
        }

        // Render via NSWorkspace -> CoreGraphics PNGs -> native Apple ICNS container
        let image = NSWorkspace.shared.icon(forFile: appURL.path)
        let _ = workingDirectory
        let specs: [(code: String, px: Int)] = [
            ("icp4", 16),
            ("icp5", 32),
            ("icp6", 64),
            ("ic07", 128),
            ("ic08", 256),
            ("ic09", 512),
            ("ic10", 1024),
            ("ic11", 32),
            ("ic12", 64),
            ("ic13", 256),
            ("ic14", 512)
        ]

        var body = Data()
        for spec in specs {
            guard let pngData = renderPNG(image: image, pixelSize: spec.px) else { continue }
            var chunkLen = UInt32(8 + pngData.count).bigEndian
            body.append(contentsOf: spec.code.utf8.prefix(4))
            withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
            body.append(pngData)
        }
        guard !body.isEmpty else { return false }

        var icns = Data("icns".utf8)
        var totalLen = UInt32(8 + body.count).bigEndian
        withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
        icns.append(body)

        do {
            try icns.write(to: destinationICNS, options: [.atomic])
            return FileManager.default.fileExists(atPath: destinationICNS.path)
        } catch {
            return false
        }
    }

    private static func renderPNG(image: NSImage, pixelSize: Int) -> Data? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: pixelSize * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        var rect = CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        if let cgImg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            ctx.interpolationQuality = .high
            ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        }
        guard let rendered = ctx.makeImage() else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: rendered)
        return bitmap.representation(using: .png, properties: [:])
    }

    /// Creates a signed Stub .app bundle at `stubURL`.
    public static func createStubBundle(
        at stubURL: URL,
        appID: UUID,
        displayName: String,
        originalBundleIdentifier: String,
        mainAppBundlePath: String,
        iconURL: URL?,
        stubBinaryURL: URL? = nil
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: stubURL.path) {
            try fm.removeItem(at: stubURL)
        }

        let contentsDir = stubURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSDir = contentsDir.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesDir = contentsDir.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        let binarySource = try locateStubBinary(explicitURL: stubBinaryURL)
        let binaryDest = macOSDir.appendingPathComponent("AppLockStub")
        try fm.copyItem(at: binarySource, to: binaryDest)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryDest.path)

        var hasIcon = false
        if let iconURL, fm.fileExists(atPath: iconURL.path) {
            let destIcon = resourcesDir.appendingPathComponent("AppIcon.icns")
            try fm.copyItem(at: iconURL, to: destIcon)
            hasIcon = true
        }

        var plist: [String: Any] = [
            "CFBundleDevelopmentRegion": "en",
            "CFBundleDisplayName": displayName,
            "CFBundleExecutable": "AppLockStub",
            "CFBundleIdentifier": "com.applock.stub.\(appID.uuidString.lowercased())",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": displayName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "14.0",
            "LSUIElement": true,
            "NSHighResolutionCapable": true,
            "AppLockStubTargetID": appID.uuidString,
            "AppLockOriginalBundleID": originalBundleIdentifier,
            "AppLockMainBundlePath": mainAppBundlePath
        ]
        if hasIcon {
            plist["CFBundleIconFile"] = "AppIcon"
        }

        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))

        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--deep", "--sign", "-", stubURL.path]
        let errPipe = Pipe()
        sign.standardError = errPipe
        try sign.run()
        sign.waitUntilExit()
        if sign.terminationStatus != 0 {
            let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw AppLockError.stubBuildFailed("codesign failed: \(errStr)")
        }
    }

    /// Atomically replaces `targetPath` with `replacementAppURL` (or removes `targetPath` if `replacementAppURL` is nil).
    /// Escalates via macOS admin prompt only if `needsAdmin` is true.
    public static func replaceApplication(
        at targetPath: String,
        with replacementAppURL: URL?,
        needsAdmin: Bool
    ) throws {
        if !needsAdmin {
            let fm = FileManager.default
            let targetURL = URL(fileURLWithPath: targetPath)
            let backupURL = targetURL.deletingLastPathComponent()
                .appendingPathComponent(".\(targetURL.lastPathComponent).applock-bak-\(UUID().uuidString)")

            if fm.fileExists(atPath: targetURL.path) {
                try fm.moveItem(at: targetURL, to: backupURL)
            }
            do {
                if let replacementAppURL {
                    try fm.moveItem(at: replacementAppURL, to: targetURL)
                }
                if fm.fileExists(atPath: backupURL.path) {
                    try fm.removeItem(at: backupURL)
                }
            } catch {
                if !fm.fileExists(atPath: targetURL.path) && fm.fileExists(atPath: backupURL.path) {
                    try? fm.moveItem(at: backupURL, to: targetURL)
                }
                throw error
            }
            return
        }

        let quotedTarget = shellQuote(targetPath)
        let backupPath = "\(targetPath).applock-bak-\(UUID().uuidString)"
        let quotedBackup = shellQuote(backupPath)

        let shellScript: String
        if let replacementAppURL {
            let quotedReplacement = shellQuote(replacementAppURL.path)
            shellScript = """
            if [ -e \(quotedTarget) ]; then /bin/mv -f \(quotedTarget) \(quotedBackup); fi && \
            /bin/mv -f \(quotedReplacement) \(quotedTarget) && \
            /bin/rm -rf \(quotedBackup)
            """
        } else {
            shellScript = "/bin/rm -rf \(quotedTarget)"
        }

        try runPrivilegedShell(shellScript)
    }

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runPrivilegedShell(_ command: String) throws {
        let escapedForAppleScript = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let scriptSource = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

        var errorDict: NSDictionary?
        guard let script = NSAppleScript(source: scriptSource) else {
            throw AppLockError.privilegeEscalationFailed("Unable to construct authorization script")
        }
        _ = script.executeAndReturnError(&errorDict)
        if let errorDict {
            let code = (errorDict[NSAppleScript.errorNumber] as? Int) ?? -1
            if code == -128 {
                throw AppLockError.privilegeEscalationCancelled
            }
            let message = (errorDict[NSAppleScript.errorMessage] as? String) ?? "Unknown authorization error"
            throw AppLockError.privilegeEscalationFailed(message)
        }
    }
}
