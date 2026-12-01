import CryptoKit
import Foundation
import Testing
@testable import AppLockCore

@Suite("Vault Cryptography & Key Slots")
struct VaultCryptoTests {
    @Test("Hardware-bound device slot and PBKDF2 recovery slot roundtrip")
    func deviceAndRecoveryKeySlotWrapping() throws {
        let masterKey = try VaultCrypto.generateMasterKey()
        let laptopSecret = try VaultCrypto.randomBytes(count: 32)
        let hwUUID = "1C2113EE-FCF9-5353-A083-647638BBDA3A"
        let passphrase = "Correct-Horse-Battery-Staple!"

        let slots = try VaultCrypto.createKeySlots(
            masterKey: masterKey,
            hardwareUUID: hwUUID,
            laptopSecret: laptopSecret,
            recoveryPassphrase: passphrase
        )

        let unwrappedDevice = try VaultCrypto.unwrapMasterKey(
            deviceSlot: slots.deviceSlot,
            hardwareUUID: hwUUID,
            laptopSecret: laptopSecret
        )
        #expect(
            unwrappedDevice.withUnsafeBytes { Data($0) } ==
            masterKey.withUnsafeBytes { Data($0) }
        )

        #expect(throws: (any Error).self) {
            try VaultCrypto.unwrapMasterKey(
                deviceSlot: slots.deviceSlot,
                hardwareUUID: "DIFFERENT-MAC-UUID-0000",
                laptopSecret: laptopSecret
            )
        }

        let wrongSecret = try VaultCrypto.randomBytes(count: 32)
        #expect(throws: (any Error).self) {
            try VaultCrypto.unwrapMasterKey(
                deviceSlot: slots.deviceSlot,
                hardwareUUID: hwUUID,
                laptopSecret: wrongSecret
            )
        }

        let unwrappedRecovery = try VaultCrypto.unwrapMasterKey(
            recoverySlot: slots.recoverySlot,
            passphrase: passphrase
        )
        #expect(
            unwrappedRecovery.withUnsafeBytes { Data($0) } ==
            masterKey.withUnsafeBytes { Data($0) }
        )

        #expect(throws: (any Error).self) {
            try VaultCrypto.unwrapMasterKey(
                recoverySlot: slots.recoverySlot,
                passphrase: "wrong-password"
            )
        }
    }

    @Test("Streaming chunked AES-256-GCM encryption and tamper rejection")
    func chunkedFileEncryptionRoundtripAndTamperDetection() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-crypto-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcURL = tempDir.appendingPathComponent("payload.bin")
        let encURL = tempDir.appendingPathComponent("payload.applock")
        let decURL = tempDir.appendingPathComponent("payload.dec")

        let original = try VaultCrypto.randomBytes(count: 5_632)
        try original.write(to: srcURL)

        let masterKey = try VaultCrypto.generateMasterKey()
        let appID = UUID()

        try VaultCrypto.encryptFile(
            at: srcURL,
            to: encURL,
            masterKey: masterKey,
            appID: appID,
            displayName: "TestApp",
            bundleIdentifier: "com.test.app",
            chunkSize: 1024
        )

        let ciphertext = try Data(contentsOf: encURL)
        #expect(ciphertext.prefix(8) == VaultCrypto.fileMagic)
        #expect(ciphertext != original)

        try VaultCrypto.decryptFile(at: encURL, to: decURL, masterKey: masterKey, expectedAppID: appID)
        #expect(try Data(contentsOf: decURL) == original)

        let wrongKey = try VaultCrypto.generateMasterKey()
        #expect(throws: (any Error).self) {
            try VaultCrypto.decryptFile(at: encURL, to: decURL, masterKey: wrongKey, expectedAppID: appID)
        }

        #expect(throws: (any Error).self) {
            try VaultCrypto.decryptFile(at: encURL, to: decURL, masterKey: masterKey, expectedAppID: UUID())
        }

        var tampered = ciphertext
        tampered[tampered.count / 2] ^= 0xFF
        let tamperedURL = tempDir.appendingPathComponent("tampered.applock")
        try tampered.write(to: tamperedURL)
        #expect(throws: (any Error).self) {
            try VaultCrypto.decryptFile(at: tamperedURL, to: decURL, masterKey: masterKey, expectedAppID: appID)
        }

        var trailing = ciphertext
        trailing.append(0x00)
        let trailingURL = tempDir.appendingPathComponent("trailing.applock")
        try trailing.write(to: trailingURL)
        #expect(throws: (any Error).self) {
            try VaultCrypto.decryptFile(at: trailingURL, to: decURL, masterKey: masterKey, expectedAppID: appID)
        }
    }

    @Test("Zero-byte file AES-256-GCM encryption roundtrip")
    func emptyFileEncryptionRoundtrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-empty-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcURL = tempDir.appendingPathComponent("empty.bin")
        let encURL = tempDir.appendingPathComponent("empty.applock")
        let decURL = tempDir.appendingPathComponent("empty.dec")
        try Data().write(to: srcURL)

        let key = try VaultCrypto.generateMasterKey()
        let appID = UUID()
        try VaultCrypto.encryptFile(
            at: srcURL,
            to: encURL,
            masterKey: key,
            appID: appID,
            displayName: "Empty",
            bundleIdentifier: "com.test.empty"
        )
        try VaultCrypto.decryptFile(at: encURL, to: decURL, masterKey: key, expectedAppID: appID)
        #expect(try Data(contentsOf: decURL) == Data())
    }
}
