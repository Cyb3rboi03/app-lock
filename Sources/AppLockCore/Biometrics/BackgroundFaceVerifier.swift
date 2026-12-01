@preconcurrency import AVFoundation
import CoreVideo
import CryptoKit
import Foundation

/// Pure frame-by-frame decision state machine for silent background face verification.
public struct BackgroundVerificationEvaluator: Sendable {
    public enum Decision: Equatable, Sendable {
        case scanning
        case verified
        case strangerDetected
        case timedOut
    }

    public private(set) var consecutiveMatches: Int = 0
    public private(set) var mismatchCount: Int = 0
    public let requiredMatchFrames: Int
    public let strangerThresholdFrames: Int
    public let timeoutSeconds: TimeInterval
    private let startDate: Date

    public init(
        requiredMatchFrames: Int = 3,
        strangerThresholdFrames: Int = 6,
        timeoutSeconds: TimeInterval = 3.5,
        startDate: Date = Date()
    ) {
        self.requiredMatchFrames = requiredMatchFrames
        self.strangerThresholdFrames = strangerThresholdFrames
        self.timeoutSeconds = timeoutSeconds
        self.startDate = startDate
    }

    public mutating func evaluate(
        faceDetected: Bool,
        hasValidLandmarks: Bool,
        matched: Bool,
        now: Date = Date()
    ) -> Decision {
        if faceDetected && hasValidLandmarks {
            if matched {
                consecutiveMatches += 1
                mismatchCount = 0
                if consecutiveMatches >= requiredMatchFrames {
                    return .verified
                }
            } else {
                consecutiveMatches = 0
                mismatchCount += 1
                if mismatchCount >= strangerThresholdFrames {
                    return .strangerDetected
                }
            }
        }

        if now.timeIntervalSince(startDate) >= timeoutSeconds {
            return .timedOut
        }
        return .scanning
    }
}

/// Silently runs webcam face verification in the background without opening any AppLock window.
/// If the owner's face matches, unlocks immediately; otherwise returns failure + optional intruder buffer so the Lock Screen fallback can appear.
public final class BackgroundFaceVerifier: @unchecked Sendable {
    public enum Outcome: @unchecked Sendable {
        case verified(SymmetricKey)
        case stranger(CVPixelBuffer?)
        case timedOut(CVPixelBuffer?)
        case unavailable
    }

    private let cameraManager = CameraManager()

    public init() {}

    public func verifySilently(
        vaultManager: VaultManager,
        faceEngine: FaceRecognitionEngine,
        threshold: Double,
        timeoutSeconds: TimeInterval = 3.5
    ) async -> Outcome {
        guard CameraManager.authorizationStatus() == .authorized,
              CameraManager.availableCameraDevice() != nil
        else {
            return .unavailable
        }

        let masterKey: SymmetricKey
        let profile: EnrolledOwnerProfile
        do {
            masterKey = try vaultManager.unwrapMasterKeyForThisLaptop()
            profile = try vaultManager.loadEnrolledProfile(masterKey: masterKey)
        } catch {
            return .unavailable
        }

        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            var latestBuffer: CVPixelBuffer?
            var evaluator = BackgroundVerificationEvaluator(timeoutSeconds: timeoutSeconds)

            func complete(_ outcome: Outcome) {
                let shouldResume = lock.withLock { () -> Bool in
                    guard !finished else { return false }
                    finished = true
                    return true
                }
                guard shouldResume else { return }
                cameraManager.stop()
                continuation.resume(returning: outcome)
            }

            do {
                try cameraManager.start { buffer in
                    lock.withLock { latestBuffer = buffer }
                    let analyses = faceEngine.analyzeAll(pixelBuffer: buffer)
                    let best = faceEngine.matchBestFace(
                        analyses: analyses,
                        against: profile,
                        threshold: threshold
                    )
                    let analysis = best.analysis
                    let match = best.match
                    let hasClearFace = analysis.geometricDescriptor != nil
                        && (analysis.visionFeaturePrint != nil || analysis.coreMLEmbedding != nil || analysis.qualityScore >= 0.12)

                    let decision = lock.withLock {
                        evaluator.evaluate(
                            faceDetected: analysis.faceDetected,
                            hasValidLandmarks: hasClearFace,
                            matched: match.matched
                        )
                    }

                    switch decision {
                    case .scanning:
                        break
                    case .verified:
                        complete(.verified(masterKey))
                    case .strangerDetected:
                        complete(.stranger(buffer))
                    case .timedOut:
                        let captured = lock.withLock { latestBuffer }
                        complete(.timedOut(captured))
                    }
                }

                // Hard wall-clock timeout in case camera stops delivering frames
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds + 0.35) {
                    let captured = lock.withLock { latestBuffer }
                    complete(.timedOut(captured))
                }
            } catch {
                complete(.unavailable)
            }
        }
    }

    public func cancel() {
        cameraManager.stop()
    }
}
