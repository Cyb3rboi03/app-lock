import Foundation
import Testing
@testable import AppLockCore

private struct MockHardwareIdentity: HardwareIdentityProvider {
    let uuid: String
    func platformUUID() throws -> String { uuid }
    func platformUUIDHash() throws -> String {
        uuid.data(using: .utf8)!.map { String(format: "%02x", $0) }.joined()
    }
}

@Suite("Stub Launcher & Vault Lifecycle")
struct StubAndVaultTests {
    private func createDummyApp(at appURL: URL, name: String, bundleID: String) throws {
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleName": name,
            "CFBundleDisplayName": name,
            "CFBundleIdentifier": bundleID,
            "CFBundleExecutable": name,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "2.1.0"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))

        let execURL = macOS.appendingPathComponent(name)
        try "#!/bin/sh\necho hello-from-\(name)\n".write(to: execURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

        try "SECRET_APP_ASSET_BYTES_12345".write(
            to: resources.appendingPathComponent("secret.txt"),
            atomically: true,
            encoding: .utf8
        )
    }

    @Test("End-to-end encrypt, stub install, decrypt, relock, recovery, and permanent restore")
    func fullEncryptStubUnlockRelockAndRestoreLifecycle() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-vault-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)
        let vaultBase = root.appendingPathComponent("VaultBase", isDirectory: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)

        let mockStubBin = root.appendingPathComponent("AppLockStub")
        try "#!/bin/sh\nexit 0\n".write(to: mockStubBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockStubBin.path)

        let dummyAppURL = appsDir.appendingPathComponent("SampleChat.app")
        try createDummyApp(at: dummyAppURL, name: "SampleChat", bundleID: "com.example.samplechat")

        let secretStore = InMemorySecretStore()
        let vault = VaultManager(
            baseDirectory: vaultBase,
            secretStore: secretStore,
            hardwareIdentity: MockHardwareIdentity(uuid: "TEST-LAPTOP-UUID-001"),
            stubBinaryURL: mockStubBin,
            mainAppBundlePathProvider: { "/Applications/AppLock.app" }
        )

        let template = EnrolledFaceTemplate(
            poseLabel: "Center",
            coreMLEmbedding: nil,
            visionFeaturePrint: [0.6, 0.8],
            geometricDescriptor: [0.5, 0.5, 0.707]
        )

        _ = try vault.initializeVault(
            ownerName: "Tester",
            recoveryPassphrase: "TestRecoveryPassword99",
            templates: [template],
            engineKind: "Unit Test"
        )
        let masterKey = try vault.unwrapMasterKeyForThisLaptop()

        let discovered = try #require(AppDiscovery.inspectApp(at: dummyAppURL))
        #expect(!discovered.isSystemProtected)
        #expect(!discovered.isAlreadyStub)

        // 1. Encrypt app in stubLauncher mode
        let record = try vault.lockApp(discovered, mode: .stubLauncher, masterKey: masterKey)

        let stubSecretPath = dummyAppURL.appendingPathComponent("Contents/Resources/secret.txt").path
        #expect(!FileManager.default.fileExists(atPath: stubSecretPath))

        let stubInfo = NSDictionary(contentsOf: dummyAppURL.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        #expect(stubInfo?["AppLockStubTargetID"] as? String == record.id.uuidString)
        #expect(stubInfo?["AppLockOriginalBundleID"] as? String == "com.example.samplechat")
        let stubIconURL = dummyAppURL.appendingPathComponent("Contents/Resources/AppIcon.icns")
        #expect(FileManager.default.fileExists(atPath: stubIconURL.path))
        #expect(try Data(contentsOf: stubIconURL).prefix(4) == Data("icns".utf8))

        let stubInspect = try #require(AppDiscovery.inspectApp(at: dummyAppURL))
        #expect(stubInspect.isAlreadyStub)

        let vaultFile = vault.vaultDirectory.appendingPathComponent(record.vaultFileName)
        #expect(FileManager.default.fileExists(atPath: vaultFile.path))
        #expect(try Data(contentsOf: vaultFile).prefix(8) == VaultCrypto.fileMagic)

        // 2. Decrypt to runtime without launching UI
        let unlocked = try vault.unlockApp(
            id: record.id,
            masterKey: masterKey,
            authMethod: .appUnlockedFace,
            launchInWorkspace: false
        )
        let decryptedSecret = try String(
            contentsOf: unlocked.runtimeAppURL.appendingPathComponent("Contents/Resources/secret.txt"),
            encoding: .utf8
        )
        #expect(decryptedSecret == "SECRET_APP_ASSET_BYTES_12345")

        // 3. Re-lock wipes runtime directory
        try vault.relockApp(id: record.id, terminateIfRunning: false, reason: "Unit test relock")
        #expect(!FileManager.default.fileExists(atPath: unlocked.runtimeAppURL.path))

        // 4. Simulate Keychain loss and recover via recovery passphrase
        try secretStore.deleteSecret(account: "applock.laptop.secret.v1")
        let coldVault = VaultManager(
            baseDirectory: vaultBase,
            secretStore: secretStore,
            hardwareIdentity: MockHardwareIdentity(uuid: "TEST-LAPTOP-UUID-001"),
            stubBinaryURL: mockStubBin
        )
        #expect(throws: (any Error).self) {
            try coldVault.unwrapMasterKeyForThisLaptop()
        }

        let recoveredKey = try vault.unwrapMasterKeyWithRecoveryPassphrase("TestRecoveryPassword99", rebindDeviceSlot: true)

        // 5. Permanently restore back to original location
        try vault.restoreAppPermanently(id: record.id, masterKey: recoveredKey)
        #expect(FileManager.default.fileExists(atPath: stubSecretPath))
        #expect(!FileManager.default.fileExists(atPath: vaultFile.path))

        let restoredInfo = NSDictionary(contentsOf: dummyAppURL.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        #expect(restoredInfo?["AppLockStubTargetID"] == nil)
        #expect(restoredInfo?["CFBundleIdentifier"] as? String == "com.example.samplechat")
        #expect(try vault.loadAuditLog(masterKey: recoveredKey).count == 6)
    }

    @Test("Vault-only mode removes app from folder and restores it")
    func vaultOnlyModeRemovesAndRestoresCleanly() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-vaultonly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)
        let vaultBase = root.appendingPathComponent("VaultBase", isDirectory: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)

        let dummyAppURL = appsDir.appendingPathComponent("HiddenNote.app")
        try createDummyApp(at: dummyAppURL, name: "HiddenNote", bundleID: "com.example.hiddennote")

        let vault = VaultManager(
            baseDirectory: vaultBase,
            secretStore: InMemorySecretStore(),
            hardwareIdentity: MockHardwareIdentity(uuid: "TEST-LAPTOP-UUID-002")
        )
        _ = try vault.initializeVault(
            ownerName: "Owner",
            recoveryPassphrase: "AnotherStrongPassword",
            templates: [EnrolledFaceTemplate(poseLabel: "Center", coreMLEmbedding: nil, visionFeaturePrint: [1.0], geometricDescriptor: [1.0])],
            engineKind: "Unit Test"
        )
        let key = try vault.unwrapMasterKeyForThisLaptop()
        let discovered = try #require(AppDiscovery.inspectApp(at: dummyAppURL))

        let record = try vault.lockApp(discovered, mode: .vaultOnly, masterKey: key)
        #expect(!FileManager.default.fileExists(atPath: dummyAppURL.path))

        try vault.restoreAppPermanently(id: record.id, masterKey: key)
        #expect(FileManager.default.fileExists(atPath: dummyAppURL.path))
    }

    @Test("Camera auto-detection policy makes face mandatory with camera and optional without camera")
    func cameraRequirementPolicyMatrix() throws {
        // 1. Computer HAS camera and face enrolled -> face verification mandatory, silent background allowed
        let withCamEnrolled = CameraRequirementPolicy.evaluate(
            cameraDetected: true,
            enrolledFaceCount: 5,
            allowFaceSetting: false, // even if stale toggle was false, detected camera enforces face unlock
            silentBackgroundOnlySetting: true
        )
        #expect(withCamEnrolled.isFaceEnrollmentMandatory)
        #expect(!withCamEnrolled.isFaceEnrollmentRequiredNow)
        #expect(withCamEnrolled.isFaceVerificationActive)
        #expect(!withCamEnrolled.isPasswordUnlockForced)
        #expect(withCamEnrolled.shouldUseSilentBackgroundOnly)

        // 2. Computer HAS camera but NO face enrolled yet -> enrollment required now, password allowed until scanned
        let withCamUnenrolled = CameraRequirementPolicy.evaluate(
            cameraDetected: true,
            enrolledFaceCount: 0,
            allowFaceSetting: true,
            silentBackgroundOnlySetting: true
        )
        #expect(withCamUnenrolled.isFaceEnrollmentMandatory)
        #expect(withCamUnenrolled.isFaceEnrollmentRequiredNow)
        #expect(!withCamUnenrolled.isFaceVerificationActive)
        #expect(withCamUnenrolled.isPasswordUnlockForced)
        #expect(!withCamUnenrolled.shouldUseSilentBackgroundOnly)

        // 3. Computer has NO camera (new setup without camera) -> optional face, force password fallback & disable silent deny
        let noCamUnenrolled = CameraRequirementPolicy.evaluate(
            cameraDetected: false,
            enrolledFaceCount: 0,
            allowFaceSetting: true,
            silentBackgroundOnlySetting: true
        )
        #expect(!noCamUnenrolled.isFaceEnrollmentMandatory)
        #expect(!noCamUnenrolled.isFaceEnrollmentRequiredNow)
        #expect(!noCamUnenrolled.isFaceVerificationActive)
        #expect(noCamUnenrolled.isPasswordUnlockForced)
        #expect(!noCamUnenrolled.shouldUseSilentBackgroundOnly)

        // 4. Computer previously enrolled, webcam now unplugged -> graceful password unlock without silent lockout
        let noCamEnrolled = CameraRequirementPolicy.evaluate(
            cameraDetected: false,
            enrolledFaceCount: 5,
            allowFaceSetting: true,
            silentBackgroundOnlySetting: true
        )
        #expect(!noCamEnrolled.isFaceEnrollmentMandatory)
        #expect(!noCamEnrolled.isFaceVerificationActive)
        #expect(noCamEnrolled.isPasswordUnlockForced)
        #expect(!noCamEnrolled.shouldUseSilentBackgroundOnly)
    }

    @Test("Vault initializes cleanly without face templates when no camera is available and upgrades later")
    func vaultInitializeWithoutCameraAndUpgradeLater() throws {
        let vaultBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-nocam-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: vaultBase) }

        let vault = VaultManager(
            baseDirectory: vaultBase,
            secretStore: InMemorySecretStore(),
            hardwareIdentity: MockHardwareIdentity(uuid: "NO-CAM-DESKTOP-001")
        )
        let manifest = try vault.initializeVault(
            ownerName: "DesktopOwner",
            recoveryPassphrase: "DesktopPassword123",
            templates: [],
            engineKind: "Password / PIN Only (No Camera)"
        )
        #expect(manifest.profile?.sampleCount == 0)

        let key = try vault.unwrapMasterKeyForThisLaptop()
        let emptyProfile = try vault.loadEnrolledProfile(masterKey: key)
        #expect(emptyProfile.templates.isEmpty)

        // Later user plugs in a USB camera and enrolls face templates
        let template = EnrolledFaceTemplate(
            poseLabel: "Front Neutral",
            coreMLEmbedding: nil,
            visionFeaturePrint: [0.6, 0.8],
            textureDescriptor: [0.5, 0.5],
            geometricDescriptor: [0.5, 0.5, 0.707]
        )
        let upgraded = try vault.updateEnrolledProfile(
            ownerName: "DesktopOwner",
            templates: [template],
            engineKind: "Apple Vision",
            masterKey: key
        )
        #expect(upgraded.profile?.sampleCount == 1)
        let loadedAfter = try vault.loadEnrolledProfile(masterKey: key)
        #expect(loadedAfter.templates.count == 1)
    }
}
