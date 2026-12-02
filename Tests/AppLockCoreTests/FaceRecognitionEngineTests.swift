import Foundation
import Testing
@testable import AppLockCore

@Suite("Face Recognition Engine & Biometric Store")
struct FaceRecognitionEngineTests {
    @Test("FaceRecognitionEngine scores identical templates high and rejects distinct templates")
    func matchingAndRejectionScoring() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-face-engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = FaceRecognitionEngine(modelsDirectory: tempDir)
        let ownerFP = FaceGeometry.l2Normalize((0..<128).map { Float(sin(Double($0) * 0.17)) })
        let ownerGeo = FaceGeometry.l2Normalize((0..<26).map { Float(cos(Double($0) * 0.25)) })

        let profile = EnrolledOwnerProfile(
            ownerName: "Owner",
            templates: [
                EnrolledFaceTemplate(poseLabel: "Center", coreMLEmbedding: nil, visionFeaturePrint: ownerFP, geometricDescriptor: ownerGeo),
                EnrolledFaceTemplate(poseLabel: "Slight Left", coreMLEmbedding: nil, visionFeaturePrint: ownerFP, geometricDescriptor: ownerGeo)
            ]
        )

        let ownerAnalysis = FaceAnalysisResult(
            faceDetected: true,
            boundingBoxNormalized: CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4),
            qualityScore: 0.85,
            eyeMetrics: nil,
            geometricDescriptor: ownerGeo,
            visionFeaturePrint: ownerFP,
            coreMLEmbedding: nil,
            yawRadians: 0,
            rollRadians: 0,
            statusHint: "Face aligned"
        )
        let ownerMatch = engine.match(analysis: ownerAnalysis, against: profile, threshold: 0.78)
        #expect(ownerMatch.matched)
        #expect(ownerMatch.similarityScore > 0.99)

        let intruderFP = FaceGeometry.l2Normalize((0..<128).map { Float(cos(Double($0) * 0.73)) })
        let intruderGeo = FaceGeometry.l2Normalize((0..<26).map { Float(sin(Double($0) * 0.91)) })
        let intruderAnalysis = FaceAnalysisResult(
            faceDetected: true,
            boundingBoxNormalized: CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4),
            qualityScore: 0.85,
            eyeMetrics: nil,
            geometricDescriptor: intruderGeo,
            visionFeaturePrint: intruderFP,
            coreMLEmbedding: nil,
            yawRadians: 0,
            rollRadians: 0,
            statusHint: "Face aligned"
        )
        let intruderMatch = engine.match(analysis: intruderAnalysis, against: profile, threshold: 0.78)
        #expect(!intruderMatch.matched)
        #expect(intruderMatch.similarityScore < 0.5)

        // Multi-face group check: friend/family unregistered faces alongside registered owner MUST accept owner
        let friendAnalysis = FaceAnalysisResult(
            faceDetected: true,
            boundingBoxNormalized: CGRect(x: 0.05, y: 0.1, width: 0.65, height: 0.65), // larger foreground friend
            qualityScore: 0.90,
            eyeMetrics: nil,
            geometricDescriptor: intruderGeo,
            visionFeaturePrint: intruderFP,
            coreMLEmbedding: nil,
            yawRadians: 0,
            rollRadians: 0,
            statusHint: "Face aligned"
        )
        let groupWithOwner = engine.matchBestFace(
            analyses: [friendAnalysis, intruderAnalysis, ownerAnalysis],
            against: profile,
            threshold: 0.78
        )
        #expect(groupWithOwner.match.matched)
        #expect(groupWithOwner.match.similarityScore > 0.99)
        #expect(groupWithOwner.analysis.boundingBoxNormalized == ownerAnalysis.boundingBoxNormalized)

        // Multi-face check with ONLY unregistered friends/family MUST reject
        let groupWithoutOwner = engine.matchBestFace(
            analyses: [friendAnalysis, intruderAnalysis],
            against: profile,
            threshold: 0.78
        )
        #expect(!groupWithoutOwner.match.matched)
        #expect(groupWithoutOwner.match.similarityScore < 0.5)

        // Regression test: stranger with typical aligned-face Vision FeaturePrint baseline (~0.78)
        // and human-average geometry (~0.97 uncentered cosine, L2=0.25) MUST be rejected cleanly!
        var biasedStrangerGeo = ownerGeo
        biasedStrangerGeo[0] += 0.25
        biasedStrangerGeo = FaceGeometry.l2Normalize(biasedStrangerGeo)
        let baselineRatio: Float = 0.78
        let orthoComponent = sqrt(max(0, 1.0 - baselineRatio * baselineRatio))
        let baselineStrangerFP = FaceGeometry.l2Normalize(
            zip(ownerFP, intruderFP).map { baselineRatio * $0 + orthoComponent * $1 }
        )
        let subtleStranger = FaceAnalysisResult(
            faceDetected: true,
            boundingBoxNormalized: CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4),
            qualityScore: 0.85,
            eyeMetrics: nil,
            geometricDescriptor: biasedStrangerGeo,
            visionFeaturePrint: baselineStrangerFP,
            coreMLEmbedding: nil,
            yawRadians: 0,
            rollRadians: 0,
            statusHint: "Face aligned"
        )
        let subtleStrangerMatch = engine.match(analysis: subtleStranger, against: profile, threshold: 0.78)
        #expect(!subtleStrangerMatch.matched)
        #expect(subtleStrangerMatch.similarityScore < 0.60)

        // Regression test: frame missing appearance embedding MUST NEVER unlock on geometry alone
        let noAppearance = FaceAnalysisResult(
            faceDetected: true,
            boundingBoxNormalized: CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4),
            qualityScore: 0.10,
            eyeMetrics: nil,
            geometricDescriptor: ownerGeo,
            visionFeaturePrint: nil,
            textureDescriptor: nil,
            coreMLEmbedding: nil,
            yawRadians: 0,
            rollRadians: 0,
            statusHint: "Improve lighting"
        )
        let noAppearanceMatch = engine.match(analysis: noAppearance, against: profile, threshold: 0.78)
        #expect(!noAppearanceMatch.matched)
        #expect(noAppearanceMatch.similarityScore == 0)
    }

    @Test("Inner-face texture descriptor fusion accepts owner and rejects stranger even with close Vision FeaturePrint")
    func innerFaceTextureAcceptanceAndRejection() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-face-tex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = FaceRecognitionEngine(modelsDirectory: tempDir)
        let ownerFP = FaceGeometry.l2Normalize((0..<128).map { Float(sin(Double($0) * 0.21)) })
        let ownerGeo = FaceGeometry.l2Normalize((0..<26).map { Float(cos(Double($0) * 0.31)) })
        let ownerTex = FaceGeometry.l2Normalize((0..<256).map { Float(sin(Double($0) * 0.43)) })

        let profile = EnrolledOwnerProfile(
            ownerName: "Owner",
            templates: [
                EnrolledFaceTemplate(
                    poseLabel: "Center",
                    coreMLEmbedding: nil,
                    visionFeaturePrint: ownerFP,
                    textureDescriptor: ownerTex,
                    geometricDescriptor: ownerGeo
                )
            ]
        )
        #expect(profile.hasStrictTextureDescriptors)

        // Owner slight variation (fpSim ~0.89, texSim ~0.84, L2 geo = 0.08) passes cleanly at threshold 0.85
        let orthoFP = FaceGeometry.l2Normalize((0..<128).map { Float(cos(Double($0) * 0.67)) })
        let ownerLiveFP = FaceGeometry.l2Normalize(zip(ownerFP, orthoFP).map { 0.89 * $0 + 0.456 * $1 })
        let orthoTex = FaceGeometry.l2Normalize((0..<256).map { Float(cos(Double($0) * 0.83)) })
        let ownerLiveTex = FaceGeometry.l2Normalize(zip(ownerTex, orthoTex).map { 0.84 * $0 + 0.542 * $1 })
        var ownerLiveGeo = ownerGeo
        ownerLiveGeo[0] += 0.08
        ownerLiveGeo = FaceGeometry.l2Normalize(ownerLiveGeo)

        let ownerLive = FaceAnalysisResult(
            faceDetected: true,
            boundingBoxNormalized: CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4),
            qualityScore: 0.88,
            eyeMetrics: nil,
            geometricDescriptor: ownerLiveGeo,
            visionFeaturePrint: ownerLiveFP,
            textureDescriptor: ownerLiveTex,
            coreMLEmbedding: nil,
            yawRadians: 0,
            rollRadians: 0,
            statusHint: "Face aligned"
        )
        let ownerResult = engine.match(analysis: ownerLive, against: profile, threshold: 0.85)
        #expect(ownerResult.matched)
        #expect(ownerResult.engineUsed == "Apple Vision (Eyes, Nose, Ears & Mouth Fusion)")

        // Stranger who gets lucky on macro geometry and Vision FeaturePrint (~0.81) but has different inner-face texture (~0.50)
        let strangerFP = FaceGeometry.l2Normalize(zip(ownerFP, orthoFP).map { 0.81 * $0 + 0.586 * $1 })
        let strangerTex = FaceGeometry.l2Normalize(zip(ownerTex, orthoTex).map { 0.50 * $0 + 0.866 * $1 })
        let strangerLive = FaceAnalysisResult(
            faceDetected: true,
            boundingBoxNormalized: CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4),
            qualityScore: 0.85,
            eyeMetrics: nil,
            geometricDescriptor: ownerLiveGeo,
            visionFeaturePrint: strangerFP,
            textureDescriptor: strangerTex,
            coreMLEmbedding: nil,
            yawRadians: 0,
            rollRadians: 0,
            statusHint: "Face aligned"
        )
        let strangerResult = engine.match(analysis: strangerLive, against: profile, threshold: 0.74)
        #expect(!strangerResult.matched)
        #expect(strangerResult.similarityScore < 0.60)
    }

    @Test("Encrypted BiometricStore seals and verifies owner profile")
    func encryptedBiometricStoreRoundtrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-biostore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BiometricStore(fileURL: tempDir.appendingPathComponent("biometrics.enc"))
        let key = try VaultCrypto.generateMasterKey()
        let wrongKey = try VaultCrypto.generateMasterKey()

        let profile = EnrolledOwnerProfile(
            ownerName: "MacOwner",
            templates: [
                EnrolledFaceTemplate(poseLabel: "Center", coreMLEmbedding: [0.1, 0.9], visionFeaturePrint: [0.5, 0.5], geometricDescriptor: [0.3, 0.7])
            ]
        )
        try store.saveProfile(profile, masterKey: key)

        let loaded = try #require(try store.loadProfile(masterKey: key))
        #expect(loaded.ownerName == "MacOwner")
        #expect(loaded.templates.count == 1)

        #expect(throws: (any Error).self) {
            try store.loadProfile(masterKey: wrongKey)
        }
    }
}
