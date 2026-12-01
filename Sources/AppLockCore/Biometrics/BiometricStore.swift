import CryptoKit
import Foundation

public struct EnrolledFaceTemplate: Codable, Sendable {
    public let id: UUID
    public let poseLabel: String
    public let capturedAt: Date
    public let coreMLEmbedding: [Float]?
    public let visionFeaturePrint: [Float]?
    public let textureDescriptor: [Float]?
    public let geometricDescriptor: [Float]

    public init(
        id: UUID = UUID(),
        poseLabel: String,
        capturedAt: Date = Date(),
        coreMLEmbedding: [Float]?,
        visionFeaturePrint: [Float]?,
        textureDescriptor: [Float]? = nil,
        geometricDescriptor: [Float]
    ) {
        self.id = id
        self.poseLabel = poseLabel
        self.capturedAt = capturedAt
        self.coreMLEmbedding = coreMLEmbedding
        self.visionFeaturePrint = visionFeaturePrint
        self.textureDescriptor = textureDescriptor
        self.geometricDescriptor = geometricDescriptor
    }
}

public struct EnrolledOwnerProfile: Codable, Sendable {
    public let ownerName: String
    public let enrolledAt: Date
    public let templates: [EnrolledFaceTemplate]

    public var hasStrictTextureDescriptors: Bool {
        !templates.isEmpty && templates.allSatisfy { $0.textureDescriptor != nil && $0.visionFeaturePrint != nil }
    }

    public init(ownerName: String, enrolledAt: Date = Date(), templates: [EnrolledFaceTemplate]) {
        self.ownerName = ownerName
        self.enrolledAt = enrolledAt
        self.templates = templates
    }
}

/// Persists owner face embeddings sealed under AES-256-GCM using the vault master key.
public final class BiometricStore: Sendable {
    private let fileURL: URL
    private static let aad = Data("AppLock-BiometricProfile-v1".utf8)

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func saveProfile(_ profile: EnrolledOwnerProfile, masterKey: SymmetricKey) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let plaintext = try JSONEncoder().encode(profile)
        let sealed = try VaultCrypto.sealData(plaintext, using: masterKey, authenticating: Self.aad)
        try sealed.write(to: fileURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    public func loadProfile(masterKey: SymmetricKey) throws -> EnrolledOwnerProfile? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        let sealed = try Data(contentsOf: fileURL)
        let plaintext = try VaultCrypto.openData(sealed, using: masterKey, authenticating: Self.aad)
        return try JSONDecoder().decode(EnrolledOwnerProfile.self, from: plaintext)
    }

    public func deleteProfile() throws {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}
