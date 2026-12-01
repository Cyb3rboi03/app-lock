import Foundation
import Testing
@testable import AppLockCore

private struct MockFileVaultHardwareIdentity: HardwareIdentityProvider {
    func platformUUID() throws -> String { "TEST-FILE-VAULT-UUID" }
    func platformUUIDHash() throws -> String { "test-file-vault-hash" }
}

@Suite("Files & Folders Encryption Vault")
struct FileVaultTests {
    @Test("Single file encrypt with shortcut, unlock, edit preservation on relock, and permanent restore")
    func singleFileLifecycle() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-file-test-\(UUID().uuidString)", isDirectory: true)
        let docsDir = root.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let secretFile = docsDir.appendingPathComponent("bank_notes.txt")
        try "Account: 1234-5678\nPIN: 9999".write(to: secretFile, atomically: true, encoding: .utf8)

        let vault = VaultManager(
            baseDirectory: root.appendingPathComponent("VaultBase", isDirectory: true),
            secretStore: InMemorySecretStore(),
            hardwareIdentity: MockFileVaultHardwareIdentity()
        )
        _ = try vault.initializeVault(
            ownerName: "Owner",
            recoveryPassphrase: "TestFilePassword",
            templates: [EnrolledFaceTemplate(poseLabel: "Center", coreMLEmbedding: nil, visionFeaturePrint: [1.0], geometricDescriptor: [1.0])],
            engineKind: "Unit Test"
        )
        let key = try vault.unwrapMasterKeyForThisLaptop()

        // 1. Lock file with shortcut stub
        let record = try vault.lockFileOrFolder(at: secretFile, mode: .shortcutStub, masterKey: key)
        #expect(!FileManager.default.fileExists(atPath: secretFile.path))

        let shortcutPath = try #require(record.shortcutPath)
        let shortcutURL = URL(fileURLWithPath: shortcutPath)
        #expect(FileManager.default.fileExists(atPath: shortcutURL.path))
        #expect(VaultManager.parseShortcutItemID(at: shortcutURL) == record.id)

        // Encrypted vault file starts with APPLOCK1 magic
        let vaultFile = vault.vaultDirectory.appendingPathComponent(record.vaultFileName)
        #expect(try Data(contentsOf: vaultFile).prefix(8) == VaultCrypto.fileMagic)

        // 2. Unlock to runtime without opening Finder
        let unlockedURL = try vault.unlockFileOrFolder(
            id: record.id,
            masterKey: key,
            authMethod: .itemUnlockedFace,
            openInWorkspace: false
        )
        #expect(try String(contentsOf: unlockedURL, encoding: .utf8) == "Account: 1234-5678\nPIN: 9999")

        // 3. Edit unlocked file and relock -> changes must be re-encrypted and runtime wiped
        try "Account: 1234-5678\nUpdated Balance: $5000".write(to: unlockedURL, atomically: true, encoding: .utf8)
        try vault.relockFileOrFolder(id: record.id, masterKey: key, reason: "Unit test relock")
        #expect(!FileManager.default.fileExists(atPath: unlockedURL.path))

        // 4. Permanently restore and verify edited content survived + shortcut removed
        try vault.restoreFileOrFolderPermanently(id: record.id, masterKey: key)
        #expect(FileManager.default.fileExists(atPath: secretFile.path))
        #expect(!FileManager.default.fileExists(atPath: shortcutURL.path))
        #expect(!FileManager.default.fileExists(atPath: vaultFile.path))
        #expect(try String(contentsOf: secretFile, encoding: .utf8) == "Account: 1234-5678\nUpdated Balance: $5000")
    }

    @Test("Nested folder encrypt, unlock, add file inside unlocked folder, relock, and restore")
    func folderLifecycleWithNestedEdits() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-folder-test-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("PrivateFolder", isDirectory: true)
        let subFolder = folder.appendingPathComponent("Taxes", isDirectory: true)
        try FileManager.default.createDirectory(at: subFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try "2026 Return".write(to: subFolder.appendingPathComponent("return.txt"), atomically: true, encoding: .utf8)

        let vault = VaultManager(
            baseDirectory: root.appendingPathComponent("VaultBase", isDirectory: true),
            secretStore: InMemorySecretStore(),
            hardwareIdentity: MockFileVaultHardwareIdentity()
        )
        _ = try vault.initializeVault(
            ownerName: "Owner",
            recoveryPassphrase: "FolderPassword123",
            templates: [EnrolledFaceTemplate(poseLabel: "Center", coreMLEmbedding: nil, visionFeaturePrint: [1.0], geometricDescriptor: [1.0])],
            engineKind: "Unit Test"
        )
        let key = try vault.unwrapMasterKeyForThisLaptop()

        let record = try vault.lockFileOrFolder(at: folder, mode: .vaultOnly, masterKey: key)
        #expect(record.isDirectory)
        #expect(record.shortcutPath == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        // Unlock folder, add a new file inside it, and re-lock
        let unlockedFolder = try vault.unlockFileOrFolder(
            id: record.id,
            masterKey: key,
            authMethod: .itemUnlockedPassphrase,
            openInWorkspace: false
        )
        try "Added receipt".write(
            to: unlockedFolder.appendingPathComponent("receipt.txt"),
            atomically: true,
            encoding: .utf8
        )
        try vault.relockFileOrFolder(id: record.id, masterKey: key, reason: "Save & lock folder")
        #expect(!FileManager.default.fileExists(atPath: unlockedFolder.path))

        // Permanently restore folder and verify both original nested file and newly added file exist
        try vault.restoreFileOrFolderPermanently(id: record.id, masterKey: key)
        #expect(try String(contentsOf: folder.appendingPathComponent("Taxes/return.txt"), encoding: .utf8) == "2026 Return")
        #expect(try String(contentsOf: folder.appendingPathComponent("receipt.txt"), encoding: .utf8) == "Added receipt")
    }

    @Test("Refuses locking system roots, home folders, and vault internals")
    func rejectsProtectedRoots() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-guardrails-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let vaultBase = root.appendingPathComponent("VaultBase", isDirectory: true)
        let vault = VaultManager(
            baseDirectory: vaultBase,
            secretStore: InMemorySecretStore(),
            hardwareIdentity: MockFileVaultHardwareIdentity()
        )
        try vault.ensureDirectoriesExist()

        #expect(throws: (any Error).self) {
            try vault.validateLockableFileOrFolder(URL(fileURLWithPath: "/"))
        }
        #expect(throws: (any Error).self) {
            try vault.validateLockableFileOrFolder(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop"))
        }
        #expect(throws: (any Error).self) {
            try vault.validateLockableFileOrFolder(vaultBase)
        }
    }
}
