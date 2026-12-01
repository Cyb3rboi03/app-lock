import AppKit
import CryptoKit
import Foundation

public struct AppLockShortcutPayload: Codable, Sendable {
    public let kind: String
    public let itemID: UUID
    public let displayName: String
    public let isDirectory: Bool

    public init(itemID: UUID, displayName: String, isDirectory: Bool) {
        self.kind = "applock-file-shortcut-v1"
        self.itemID = itemID
        self.displayName = displayName
        self.isDirectory = isDirectory
    }
}

extension VaultManager {
    public var itemRuntimeDirectory: URL {
        runtimeDirectory.appendingPathComponent("Items", isDirectory: true)
    }

    public func validateLockableFileOrFolder(_ url: URL) throws {
        let standardized = url.standardizedFileURL
        let path = standardized.path
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            throw AppLockError.appNotFound(path)
        }

        if standardized.pathExtension.lowercased() == "applock" {
            throw AppLockError.ioFailure("This .applock file is already an AppLock encrypted shortcut.")
        }
        if standardized.pathExtension.lowercased() == "app" {
            throw AppLockError.ioFailure("Use the Lock Apps tab to lock or encrypt .app bundles.")
        }

        let home = fm.homeDirectoryForCurrentUser.standardizedFileURL.path
        let protectedRoots: Set<String> = [
            "/", "/System", "/Library", "/Applications", "/Users", "/usr", "/bin", "/sbin", "/private", "/var",
            home,
            "\(home)/Desktop",
            "\(home)/Documents",
            "\(home)/Downloads",
            "\(home)/Library",
            baseDirectory.standardizedFileURL.path,
            Bundle.main.bundleURL.standardizedFileURL.path
        ]
        if protectedRoots.contains(path) || path.hasPrefix("/System/") {
            throw AppLockError.appProtectedBySIP(standardized.lastPathComponent)
        }
        if path.hasPrefix(baseDirectory.standardizedFileURL.path + "/") {
            throw AppLockError.ioFailure("Cannot lock AppLock's internal vault directory.")
        }
    }

    public static func parseShortcutItemID(at url: URL) -> UUID? {
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(AppLockShortcutPayload.self, from: data),
              payload.kind == "applock-file-shortcut-v1"
        else {
            return nil
        }
        return payload.itemID
    }

    @discardableResult
    public func lockFileOrFolder(
        at sourceURL: URL,
        mode: FileLockMode,
        masterKey: SymmetricKey,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> LockedItemRecord {
        let targetURL = sourceURL.standardizedFileURL
        try validateLockableFileOrFolder(targetURL)

        var manifest = try loadManifest()
        if manifest.files.contains(where: { $0.originalPath == targetURL.path }) {
            throw AppLockError.appAlreadyLocked(targetURL.lastPathComponent)
        }

        try ensureDirectoriesExist()

        var isDirObj: ObjCBool = false
        FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDirObj)
        let isDirectory = isDirObj.boolValue

        let itemID = UUID()
        let vaultFileName = "item-\(itemID.uuidString).applock"
        let encryptedURL = vaultDirectory.appendingPathComponent(vaultFileName)
        let originalSize = isDirectory
            ? AppDiscovery.directorySize(at: targetURL)
            : Int64((try? FileManager.default.attributesOfItem(atPath: targetURL.path)[.size] as? NSNumber)?.int64Value ?? 0)

        let tempZip = stagingDirectory.appendingPathComponent("item-\(itemID.uuidString).zip")
        defer { try? FileManager.default.removeItem(at: tempZip) }

        let sourceToEncrypt: URL
        if isDirectory {
            progress?(0.15, "Packaging folder \(targetURL.lastPathComponent)...")
            try archiveDirectoryWithDitto(targetURL, to: tempZip)
            sourceToEncrypt = tempZip
        } else {
            sourceToEncrypt = targetURL
        }

        progress?(0.40, "Encrypting \(targetURL.lastPathComponent) with AES-256-GCM...")
        let meta = try VaultCrypto.encryptFile(
            at: sourceToEncrypt,
            to: encryptedURL,
            masterKey: masterKey,
            appID: itemID,
            displayName: targetURL.lastPathComponent,
            bundleIdentifier: isDirectory ? "public.folder" : "public.data"
        ) { frac in
            progress?(0.40 + frac * 0.45, "Encrypting \(targetURL.lastPathComponent)...")
        }

        try? FileManager.default.removeItem(at: tempZip)
        guard FileManager.default.fileExists(atPath: encryptedURL.path) else {
            throw AppLockError.encryptionFailed("Encrypted file missing after write")
        }

        progress?(0.90, "Securing original location...")
        var shortcutPath: String?
        if mode == .shortcutStub {
            let shortcutURL = uniqueShortcutURL(for: targetURL)
            let payload = AppLockShortcutPayload(
                itemID: itemID,
                displayName: targetURL.lastPathComponent,
                isDirectory: isDirectory
            )
            let data = try JSONEncoder().encode(payload)
            try FileManager.default.removeItem(at: targetURL)
            try data.write(to: shortcutURL, options: [.atomic])
            shortcutPath = shortcutURL.path
        } else {
            try FileManager.default.removeItem(at: targetURL)
        }

        let encryptedSize = Int64((try? FileManager.default.attributesOfItem(atPath: encryptedURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
        let record = LockedItemRecord(
            id: itemID,
            displayName: targetURL.lastPathComponent,
            originalPath: targetURL.path,
            vaultFileName: vaultFileName,
            shortcutPath: shortcutPath,
            isDirectory: isDirectory,
            lockMode: mode,
            originalSizeBytes: originalSize,
            encryptedSizeBytes: encryptedSize,
            plaintextSHA256: meta.plaintextSHA256,
            state: .locked
        )

        manifest.files.append(record)
        try saveManifest(manifest)
        try appendAuditEvent(
            AuditEvent(
                kind: .itemLocked,
                appName: record.displayName,
                detail: "AES-256 encrypted \(isDirectory ? "folder" : "file") \(record.displayName)"
            ),
            masterKey: masterKey
        )
        progress?(1.0, "Encrypted & locked")
        return record
    }

    /// Decrypts a locked file or folder into `Runtime/Items/<uuid>/` and opens it in macOS Workspace if requested.
    @discardableResult
    public func unlockFileOrFolder(
        id itemID: UUID,
        masterKey: SymmetricKey,
        authMethod: AuditEventKind,
        openInWorkspace: Bool = true,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> URL {
        var manifest = try loadManifest()
        guard let index = manifest.files.firstIndex(where: { $0.id == itemID }) else {
            throw AppLockError.appNotFound(itemID.uuidString)
        }
        var record = manifest.files[index]

        let runtimeDir = itemRuntimeDirectory.appendingPathComponent(itemID.uuidString, isDirectory: true)
        let unlockedTarget = runtimeDir.appendingPathComponent(record.displayName, isDirectory: record.isDirectory)

        if FileManager.default.fileExists(atPath: unlockedTarget.path) {
            if openInWorkspace {
                openItemInWorkspace(unlockedTarget)
            }
            record.state = .unlockedRunning
            record.lastUnlockedAt = Date()
            manifest.files[index] = record
            try saveManifest(manifest)
            return unlockedTarget
        }

        let encryptedURL = vaultDirectory.appendingPathComponent(record.vaultFileName)
        guard FileManager.default.fileExists(atPath: encryptedURL.path) else {
            throw AppLockError.appNotFound(encryptedURL.path)
        }

        try? FileManager.default.removeItem(at: runtimeDir)
        try FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeDir.path)

        if record.isDirectory {
            let tempZip = stagingDirectory.appendingPathComponent("unlock-item-\(itemID.uuidString).zip")
            defer { try? FileManager.default.removeItem(at: tempZip) }

            progress?(0.2, "Decrypting folder \(record.displayName)...")
            try VaultCrypto.decryptFile(
                at: encryptedURL,
                to: tempZip,
                masterKey: masterKey,
                expectedAppID: itemID
            ) { frac in
                progress?(0.2 + frac * 0.55, "Decrypting folder \(record.displayName)...")
            }

            progress?(0.8, "Extracting verified folder...")
            try extractDirectoryWithDitto(from: tempZip, toDirectory: runtimeDir)
        } else {
            progress?(0.2, "Decrypting file \(record.displayName)...")
            try VaultCrypto.decryptFile(
                at: encryptedURL,
                to: unlockedTarget,
                masterKey: masterKey,
                expectedAppID: itemID
            ) { frac in
                progress?(0.2 + frac * 0.7, "Decrypting file \(record.displayName)...")
            }
        }

        let resolvedTarget = findUnlockedItem(named: record.displayName, in: runtimeDir) ?? unlockedTarget
        guard FileManager.default.fileExists(atPath: resolvedTarget.path) else {
            throw AppLockError.decryptionFailed("Decrypted item missing from runtime directory")
        }

        if openInWorkspace {
            openItemInWorkspace(resolvedTarget)
        }

        record.state = .unlockedRunning
        record.lastUnlockedAt = Date()
        manifest.files[index] = record
        try saveManifest(manifest)
        try appendAuditEvent(
            AuditEvent(kind: authMethod, appName: record.displayName, detail: "Unlocked \(record.displayName)"),
            masterKey: masterKey
        )
        progress?(1.0, "Unlocked")
        return resolvedTarget
    }

    /// Re-encrypts any edits made in `Runtime/Items/<uuid>/` back into the vault (when `masterKey` is available)
    /// and wipes the plaintext runtime directory.
    public func relockFileOrFolder(
        id itemID: UUID,
        masterKey: SymmetricKey? = nil,
        reason: String = "Re-locked"
    ) throws {
        var manifest = try loadManifest()
        guard let index = manifest.files.firstIndex(where: { $0.id == itemID }) else { return }
        var record = manifest.files[index]

        let runtimeDir = itemRuntimeDirectory.appendingPathComponent(itemID.uuidString, isDirectory: true)
        let activeKey = masterKey ?? (try? unwrapMasterKeyForThisLaptop())

        if FileManager.default.fileExists(atPath: runtimeDir.path),
           let unlockedItem = findUnlockedItem(named: record.displayName, in: runtimeDir),
           let key = activeKey {
            let encryptedURL = vaultDirectory.appendingPathComponent(record.vaultFileName)
            let tempZip = stagingDirectory.appendingPathComponent("relock-item-\(itemID.uuidString).zip")
            defer { try? FileManager.default.removeItem(at: tempZip) }

            let sourceToEncrypt: URL
            if record.isDirectory {
                try archiveDirectoryWithDitto(unlockedItem, to: tempZip)
                sourceToEncrypt = tempZip
            } else {
                sourceToEncrypt = unlockedItem
            }

            let meta = try VaultCrypto.encryptFile(
                at: sourceToEncrypt,
                to: encryptedURL,
                masterKey: key,
                appID: itemID,
                displayName: record.displayName,
                bundleIdentifier: record.isDirectory ? "public.folder" : "public.data"
            )
            record.plaintextSHA256 = meta.plaintextSHA256
            record.encryptedSizeBytes = Int64((try? FileManager.default.attributesOfItem(atPath: encryptedURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
        }

        if FileManager.default.fileExists(atPath: runtimeDir.path) {
            try FileManager.default.removeItem(at: runtimeDir)
        }

        let wasUnlocked = record.state == .unlockedRunning
        record.state = .locked
        manifest.files[index] = record
        try saveManifest(manifest)

        if wasUnlocked, let key = activeKey {
            try? appendAuditEvent(
                AuditEvent(kind: .itemRelocked, appName: record.displayName, detail: "\(record.displayName): \(reason)"),
                masterKey: key
            )
        }
    }

    public func relockAllFilesAndFolders(masterKey: SymmetricKey? = nil, reason: String = "System locked") {
        guard let manifest = try? loadManifest() else { return }
        for item in manifest.files {
            let dir = itemRuntimeDirectory.appendingPathComponent(item.id.uuidString, isDirectory: true)
            if item.state == .unlockedRunning || FileManager.default.fileExists(atPath: dir.path) {
                try? relockFileOrFolder(id: item.id, masterKey: masterKey, reason: reason)
            }
        }
    }

    /// Permanently decrypts a locked file or folder back to its `originalPath`, removes any `.applock` shortcut,
    /// and deletes its vault entry.
    public func restoreFileOrFolderPermanently(
        id itemID: UUID,
        masterKey: SymmetricKey,
        progress: ((Double, String) -> Void)? = nil
    ) throws {
        var manifest = try loadManifest()
        guard let index = manifest.files.firstIndex(where: { $0.id == itemID }) else {
            throw AppLockError.appNotFound(itemID.uuidString)
        }
        let record = manifest.files[index]

        try relockFileOrFolder(id: itemID, masterKey: masterKey, reason: "Preparing permanent restore")

        let encryptedURL = vaultDirectory.appendingPathComponent(record.vaultFileName)
        guard FileManager.default.fileExists(atPath: encryptedURL.path) else {
            throw AppLockError.appNotFound(encryptedURL.path)
        }

        let destURL = URL(fileURLWithPath: record.originalPath)
        let parentDir = destURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let unpackDir = stagingDirectory.appendingPathComponent("restore-item-\(itemID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unpackDir) }

        let restoredTempURL: URL
        if record.isDirectory {
            let tempZip = stagingDirectory.appendingPathComponent("restore-item-\(itemID.uuidString).zip")
            defer { try? FileManager.default.removeItem(at: tempZip) }

            progress?(0.2, "Decrypting folder \(record.displayName)...")
            try VaultCrypto.decryptFile(
                at: encryptedURL,
                to: tempZip,
                masterKey: masterKey,
                expectedAppID: itemID
            ) { frac in
                progress?(0.2 + frac * 0.55, "Decrypting folder \(record.displayName)...")
            }

            progress?(0.8, "Unpacking folder...")
            try extractDirectoryWithDitto(from: tempZip, toDirectory: unpackDir)
            restoredTempURL = findUnlockedItem(named: record.displayName, in: unpackDir)
                ?? unpackDir.appendingPathComponent(record.displayName, isDirectory: true)
        } else {
            restoredTempURL = unpackDir.appendingPathComponent(record.displayName)
            progress?(0.2, "Decrypting file \(record.displayName)...")
            try VaultCrypto.decryptFile(
                at: encryptedURL,
                to: restoredTempURL,
                masterKey: masterKey,
                expectedAppID: itemID
            ) { frac in
                progress?(0.2 + frac * 0.7, "Decrypting file \(record.displayName)...")
            }
        }

        guard FileManager.default.fileExists(atPath: restoredTempURL.path) else {
            throw AppLockError.decryptionFailed("Restored item could not be unpacked")
        }

        if FileManager.default.fileExists(atPath: destURL.path) {
            try FileManager.default.removeItem(at: destURL)
        }
        try FileManager.default.moveItem(at: restoredTempURL, to: destURL)

        if let shortcutPath = record.shortcutPath, FileManager.default.fileExists(atPath: shortcutPath) {
            try? FileManager.default.removeItem(atPath: shortcutPath)
        }
        try? FileManager.default.removeItem(at: encryptedURL)

        manifest.files.remove(at: index)
        try saveManifest(manifest)
        try appendAuditEvent(
            AuditEvent(kind: .itemRestored, appName: record.displayName, detail: "Decrypted & restored \(record.displayName)"),
            masterKey: masterKey
        )
        progress?(1.0, "Restored")
    }

    // MARK: - Helpers

    private func uniqueShortcutURL(for originalURL: URL) -> URL {
        let base = originalURL.deletingLastPathComponent()
            .appendingPathComponent("\(originalURL.lastPathComponent).applock")
        if !FileManager.default.fileExists(atPath: base.path) {
            return base
        }
        return originalURL.deletingLastPathComponent()
            .appendingPathComponent("\(originalURL.lastPathComponent)-\(UUID().uuidString.prefix(4)).applock")
    }

    private func findUnlockedItem(named name: String, in dir: URL) -> URL? {
        let exact = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: exact.path) {
            return exact
        }
        return (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ))?.first
    }

    private func archiveDirectoryWithDitto(_ dirURL: URL, to archiveURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", dirURL.path, archiveURL.path]
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw AppLockError.archiveFailed("ditto folder archive error: \(err)")
        }
    }

    private func extractDirectoryWithDitto(from archiveURL: URL, toDirectory directoryURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archiveURL.path, directoryURL.path]
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw AppLockError.archiveFailed("ditto folder extract error: \(err)")
        }
    }

    private func openItemInWorkspace(_ url: URL) {
        if Thread.isMainThread {
            NSWorkspace.shared.open(url)
        } else {
            DispatchQueue.main.async {
                NSWorkspace.shared.open(url)
            }
        }
    }
}
