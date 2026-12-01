import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Provides AES-256-GCM authenticated encryption for both small payloads and multi-gigabyte app archives,
/// plus hardware-bound and passphrase-stretched key-slot wrapping.
public enum VaultCrypto {
    public static let fileMagic = Data("APPLOCK1".utf8)
    public static let formatVersion: UInt16 = 1
    public static let defaultChunkSize: Int = 4 * 1024 * 1024 // 4 MiB chunks
    public static let pbkdf2Iterations: UInt32 = 310_000

    public struct EncryptedFileMetadata: Codable, Sendable {
        public let appID: UUID
        public let displayName: String
        public let bundleIdentifier: String
        public let plaintextByteCount: UInt64
        public let plaintextSHA256: String
        public let totalChunks: UInt32

        public init(
            appID: UUID,
            displayName: String,
            bundleIdentifier: String,
            plaintextByteCount: UInt64,
            plaintextSHA256: String,
            totalChunks: UInt32
        ) {
            self.appID = appID
            self.displayName = displayName
            self.bundleIdentifier = bundleIdentifier
            self.plaintextByteCount = plaintextByteCount
            self.plaintextSHA256 = plaintextSHA256
            self.totalChunks = totalChunks
        }
    }

    // MARK: - Random & Key Derivation

    public static func randomBytes(count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, count, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw AppLockError.encryptionFailed("CSPRNG failure (\(status))")
        }
        return bytes
    }

    public static func generateMasterKey() throws -> SymmetricKey {
        SymmetricKey(data: try randomBytes(count: 32))
    }

    public static func derivePBKDF2Key(
        passphrase: String,
        salt: Data,
        iterations: UInt32 = pbkdf2Iterations
    ) throws -> SymmetricKey {
        guard !passphrase.isEmpty else {
            throw AppLockError.invalidPassphrase
        }
        let passwordData = Data(passphrase.utf8)
        var derived = Data(count: 32)
        let status = derived.withUnsafeMutableBytes { derivedBuf in
            salt.withUnsafeBytes { saltBuf in
                passwordData.withUnsafeBytes { passBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBuf.bindMemory(to: Int8.self).baseAddress,
                        passwordData.count,
                        saltBuf.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedBuf.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw AppLockError.encryptionFailed("PBKDF2 derivation failed (\(status))")
        }
        return SymmetricKey(data: derived)
    }

    public static func deriveDeviceSlotKey(
        hardwareUUID: String,
        laptopSecret: Data,
        salt: Data
    ) -> SymmetricKey {
        var ikmData = Data(hardwareUUID.utf8)
        ikmData.append(laptopSecret)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikmData),
            salt: salt,
            info: Data("AppLock-DeviceSlot-v1".utf8),
            outputByteCount: 32
        )
    }

    // MARK: - Key Slots

    public static func createKeySlots(
        masterKey: SymmetricKey,
        hardwareUUID: String,
        laptopSecret: Data,
        recoveryPassphrase: String
    ) throws -> VaultKeySlots {
        let masterData = masterKey.withUnsafeBytes { Data($0) }

        // Device-bound slot
        let deviceSalt = try randomBytes(count: 32)
        let deviceKEK = deriveDeviceSlotKey(
            hardwareUUID: hardwareUUID,
            laptopSecret: laptopSecret,
            salt: deviceSalt
        )
        let hardwareHash = SHA256.hash(data: Data(hardwareUUID.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let sealedDeviceMaster = try sealData(
            masterData,
            using: deviceKEK,
            authenticating: Data("AppLock-DeviceSlot-\(hardwareHash)".utf8)
        )

        // Recovery passphrase slot
        let recoverySalt = try randomBytes(count: 32)
        let recoveryKEK = try derivePBKDF2Key(
            passphrase: recoveryPassphrase,
            salt: recoverySalt,
            iterations: pbkdf2Iterations
        )
        let sealedRecoveryMaster = try sealData(
            masterData,
            using: recoveryKEK,
            authenticating: Data("AppLock-RecoverySlot-v1".utf8)
        )

        return VaultKeySlots(
            deviceSlot: DeviceWrappedKeySlot(
                salt: deviceSalt,
                sealedMasterKey: sealedDeviceMaster,
                hardwareUUIDHash: hardwareHash
            ),
            recoverySlot: PassphraseWrappedKeySlot(
                salt: recoverySalt,
                iterations: pbkdf2Iterations,
                sealedMasterKey: sealedRecoveryMaster
            )
        )
    }

    public static func unwrapMasterKey(
        deviceSlot: DeviceWrappedKeySlot,
        hardwareUUID: String,
        laptopSecret: Data
    ) throws -> SymmetricKey {
        let hardwareHash = SHA256.hash(data: Data(hardwareUUID.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        guard hardwareHash == deviceSlot.hardwareUUIDHash else {
            throw AppLockError.invalidKeySlot
        }
        let deviceKEK = deriveDeviceSlotKey(
            hardwareUUID: hardwareUUID,
            laptopSecret: laptopSecret,
            salt: deviceSlot.salt
        )
        let masterData = try openData(
            deviceSlot.sealedMasterKey,
            using: deviceKEK,
            authenticating: Data("AppLock-DeviceSlot-\(hardwareHash)".utf8)
        )
        guard masterData.count == 32 else {
            throw AppLockError.invalidKeySlot
        }
        return SymmetricKey(data: masterData)
    }

    public static func unwrapMasterKey(
        recoverySlot: PassphraseWrappedKeySlot,
        passphrase: String
    ) throws -> SymmetricKey {
        let recoveryKEK = try derivePBKDF2Key(
            passphrase: passphrase,
            salt: recoverySlot.salt,
            iterations: recoverySlot.iterations
        )
        do {
            let masterData = try openData(
                recoverySlot.sealedMasterKey,
                using: recoveryKEK,
                authenticating: Data("AppLock-RecoverySlot-v1".utf8)
            )
            guard masterData.count == 32 else {
                throw AppLockError.invalidPassphrase
            }
            return SymmetricKey(data: masterData)
        } catch {
            throw AppLockError.invalidPassphrase
        }
    }

    // MARK: - Small Payload AEAD

    public static func sealData(
        _ plaintext: Data,
        using key: SymmetricKey,
        authenticating aad: Data = Data()
    ) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        guard let combined = box.combined else {
            throw AppLockError.encryptionFailed("Unable to combine AES-GCM sealed box")
        }
        return combined
    }

    public static func openData(
        _ combined: Data,
        using key: SymmetricKey,
        authenticating aad: Data = Data()
    ) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: combined)
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }

    // MARK: - Streaming Chunked AES-256-GCM File Encryption

    /// Encrypts `sourceURL` into `destinationURL` using per-file HKDF subkeys and authenticated 4 MiB AES-256-GCM chunks.
    @discardableResult
    public static func encryptFile(
        at sourceURL: URL,
        to destinationURL: URL,
        masterKey: SymmetricKey,
        appID: UUID,
        displayName: String,
        bundleIdentifier: String,
        chunkSize: Int = defaultChunkSize,
        progress: ((Double) -> Void)? = nil
    ) throws -> EncryptedFileMetadata {
        guard chunkSize > 0 else {
            throw AppLockError.encryptionFailed("Invalid chunk size")
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let totalSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let totalChunks = totalSize == 0 ? UInt32(1) : UInt32((totalSize + UInt64(chunkSize) - 1) / UInt64(chunkSize))

        let fileSalt = try randomBytes(count: 32)
        let noncePrefix = try randomBytes(count: 8)
        let fileKey = deriveFileKey(masterKey: masterKey, salt: fileSalt, appID: appID)

        // Compute plaintext SHA-256 in a streaming pass first so the sealed header stores the exact verified digest.
        let plaintextSHA256 = try sha256Hex(ofFileAt: sourceURL)

        let metadata = EncryptedFileMetadata(
            appID: appID,
            displayName: displayName,
            bundleIdentifier: bundleIdentifier,
            plaintextByteCount: totalSize,
            plaintextSHA256: plaintextSHA256,
            totalChunks: totalChunks
        )
        let headerJSON = try JSONEncoder().encode(metadata)
        let headerNonce = try makeChunkNonce(prefix: noncePrefix, index: UInt32.max)
        let headerBox = try AES.GCM.seal(
            headerJSON,
            using: fileKey,
            nonce: headerNonce,
            authenticating: headerAAD(appID: appID)
        )
        guard let sealedHeader = headerBox.combined else {
            throw AppLockError.encryptionFailed("Failed to encode file header")
        }

        let tempDestination = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: tempDestination)
        }

        FileManager.default.createFile(
            atPath: tempDestination.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )

        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: tempDestination)
        defer { try? writer.close() }

        // Write fixed preamble: Magic(8) + Version(2) + ChunkSize(4) + Salt(32) + NoncePrefix(8) + HeaderLen(4) + SealedHeader
        var preamble = Data()
        preamble.append(fileMagic)
        preamble.appendBigEndian(formatVersion)
        preamble.appendBigEndian(UInt32(chunkSize))
        preamble.append(fileSalt)
        preamble.append(noncePrefix)
        preamble.appendBigEndian(UInt32(sealedHeader.count))
        preamble.append(sealedHeader)
        try writer.write(contentsOf: preamble)

        var processedBytes: UInt64 = 0
        for chunkIndex in 0..<totalChunks {
            let chunkBytesRead: Int = try autoreleasepool {
                let chunkData = try reader.read(upToCount: chunkSize) ?? Data()
                let isFinal = (chunkIndex == totalChunks - 1)
                let chunkNonce = try makeChunkNonce(prefix: noncePrefix, index: chunkIndex)
                let chunkBox = try AES.GCM.seal(
                    chunkData,
                    using: fileKey,
                    nonce: chunkNonce,
                    authenticating: chunkAAD(appID: appID, chunkIndex: chunkIndex, isFinal: isFinal)
                )
                guard let combined = chunkBox.combined else {
                    throw AppLockError.encryptionFailed("Failed to seal chunk \(chunkIndex)")
                }
                var frame = Data()
                frame.appendBigEndian(UInt32(combined.count))
                frame.append(combined)
                try writer.write(contentsOf: frame)
                return chunkData.count
            }

            processedBytes += UInt64(chunkBytesRead)
            if totalSize > 0 {
                progress?(Double(processedBytes) / Double(totalSize))
            } else {
                progress?(1.0)
            }
        }

        try writer.synchronize()
        try writer.close()

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tempDestination, to: destinationURL)
        return metadata
    }

    /// Decrypts `sourceURL` to `destinationURL`, verifying every chunk tag, chunk order, truncation, and full plaintext SHA-256.
    @discardableResult
    public static func decryptFile(
        at sourceURL: URL,
        to destinationURL: URL,
        masterKey: SymmetricKey,
        expectedAppID: UUID,
        progress: ((Double) -> Void)? = nil
    ) throws -> EncryptedFileMetadata {
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }

        guard let magic = try reader.read(upToCount: 8), magic == fileMagic else {
            throw AppLockError.decryptionFailed("Invalid vault file magic header")
        }
        let version: UInt16 = try reader.readBigEndianInteger()
        guard version == formatVersion else {
            throw AppLockError.decryptionFailed("Unsupported vault format version \(version)")
        }
        let chunkSize: UInt32 = try reader.readBigEndianInteger()
        guard chunkSize > 0 else {
            throw AppLockError.decryptionFailed("Corrupt chunk size")
        }
        guard
            let fileSalt = try reader.read(upToCount: 32), fileSalt.count == 32,
            let noncePrefix = try reader.read(upToCount: 8), noncePrefix.count == 8
        else {
            throw AppLockError.decryptionFailed("Truncated vault cryptographic preamble")
        }

        let headerLength: UInt32 = try reader.readBigEndianInteger()
        guard headerLength > 0 && headerLength <= 1_048_576,
              let sealedHeader = try reader.read(upToCount: Int(headerLength)),
              sealedHeader.count == Int(headerLength)
        else {
            throw AppLockError.decryptionFailed("Corrupt encrypted header length")
        }

        let fileKey = deriveFileKey(masterKey: masterKey, salt: fileSalt, appID: expectedAppID)
        let headerBox = try AES.GCM.SealedBox(combined: sealedHeader)
        let headerData: Data
        do {
            headerData = try AES.GCM.open(
                headerBox,
                using: fileKey,
                authenticating: headerAAD(appID: expectedAppID)
            )
        } catch {
            throw AppLockError.decryptionFailed("Master key or header authentication failed")
        }

        let metadata = try JSONDecoder().decode(EncryptedFileMetadata.self, from: headerData)
        guard metadata.appID == expectedAppID else {
            throw AppLockError.integrityCheckFailed("Vault app ID mismatch")
        }

        let tempDestination = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).dec-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: tempDestination)
        }

        FileManager.default.createFile(
            atPath: tempDestination.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        let writer = try FileHandle(forWritingTo: tempDestination)
        defer { try? writer.close() }

        var hasher = SHA256()
        var writtenBytes: UInt64 = 0

        for chunkIndex in 0..<metadata.totalChunks {
            let frameLength: UInt32 = try reader.readBigEndianInteger()
            guard frameLength >= 28 && frameLength <= chunkSize + 64,
                  let sealedChunk = try reader.read(upToCount: Int(frameLength)),
                  sealedChunk.count == Int(frameLength)
            else {
                throw AppLockError.decryptionFailed("Truncated or oversized encrypted chunk \(chunkIndex)")
            }

            let isFinal = (chunkIndex == metadata.totalChunks - 1)
            let box = try AES.GCM.SealedBox(combined: sealedChunk)
            let expectedNonce = try makeChunkNonce(prefix: noncePrefix, index: chunkIndex)
            guard Data(box.nonce) == Data(expectedNonce) else {
                throw AppLockError.integrityCheckFailed("Chunk nonce mismatch at index \(chunkIndex)")
            }

            let plaintext: Data
            do {
                plaintext = try AES.GCM.open(
                    box,
                    using: fileKey,
                    authenticating: chunkAAD(appID: expectedAppID, chunkIndex: chunkIndex, isFinal: isFinal)
                )
            } catch {
                throw AppLockError.integrityCheckFailed("Chunk authentication failed at index \(chunkIndex)")
            }

            try writer.write(contentsOf: plaintext)
            hasher.update(data: plaintext)
            writtenBytes += UInt64(plaintext.count)

            if metadata.plaintextByteCount > 0 {
                progress?(Double(writtenBytes) / Double(metadata.plaintextByteCount))
            } else {
                progress?(1.0)
            }
        }

        // Reject trailing extra bytes after the final authenticated chunk.
        if let trailing = try reader.read(upToCount: 1), !trailing.isEmpty {
            throw AppLockError.integrityCheckFailed("Unexpected trailing data after final chunk")
        }

        let computedDigest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard computedDigest == metadata.plaintextSHA256, writtenBytes == metadata.plaintextByteCount else {
            throw AppLockError.integrityCheckFailed("Decrypted archive digest mismatch")
        }

        try writer.synchronize()
        try writer.close()

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tempDestination, to: destinationURL)
        return metadata
    }

    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Helpers

    private static func deriveFileKey(masterKey: SymmetricKey, salt: Data, appID: UUID) -> SymmetricKey {
        var info = Data("AppLock-FileKey-v1-".utf8)
        info.append(uuidBytes(appID))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: salt,
            info: info,
            outputByteCount: 32
        )
    }

    private static func makeChunkNonce(prefix: Data, index: UInt32) throws -> AES.GCM.Nonce {
        var nonceData = Data(capacity: 12)
        nonceData.append(prefix)
        nonceData.appendBigEndian(index)
        return try AES.GCM.Nonce(data: nonceData)
    }

    private static func headerAAD(appID: UUID) -> Data {
        var data = Data(fileMagic)
        data.append(uuidBytes(appID))
        data.append(contentsOf: "HEADER".utf8)
        return data
    }

    private static func chunkAAD(appID: UUID, chunkIndex: UInt32, isFinal: Bool) -> Data {
        var data = Data(fileMagic)
        data.append(uuidBytes(appID))
        data.appendBigEndian(chunkIndex)
        data.append(isFinal ? UInt8(1) : UInt8(0))
        return data
    }

    private static func uuidBytes(_ uuid: UUID) -> Data {
        withUnsafeBytes(of: uuid.uuid) { Data($0) }
    }
}

private extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { append(contentsOf: $0) }
    }
}

private extension FileHandle {
    func readBigEndianInteger<T: FixedWidthInteger>() throws -> T {
        let byteCount = MemoryLayout<T>.size
        guard let data = try read(upToCount: byteCount), data.count == byteCount else {
            throw AppLockError.decryptionFailed("Unexpected EOF reading integer header")
        }
        return data.withUnsafeBytes { raw in
            var value: T = 0
            _ = Swift.withUnsafeMutableBytes(of: &value) { dest in
                raw.copyBytes(to: dest)
            }
            return T(bigEndian: value)
        }
    }
}
