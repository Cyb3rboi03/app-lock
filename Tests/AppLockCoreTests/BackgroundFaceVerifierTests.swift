import Foundation
import Testing
@testable import AppLockCore

@Suite("Silent Background Face Verifier")
struct BackgroundFaceVerifierTests {
    @Test("Verifies owner silently after consecutive matching frames")
    func verifiesOwnerInBackground() {
        let t0 = Date()
        var evaluator = BackgroundVerificationEvaluator(requiredMatchFrames: 2, strangerThresholdFrames: 10, timeoutSeconds: 2.5, startDate: t0)

        #expect(evaluator.evaluate(faceDetected: true, hasValidLandmarks: true, matched: true, now: t0.addingTimeInterval(0.1)) == .scanning)
        #expect(evaluator.evaluate(faceDetected: true, hasValidLandmarks: true, matched: true, now: t0.addingTimeInterval(0.2)) == .verified)
    }

    @Test("Detects stranger face after consecutive mismatches")
    func detectsStrangerInBackground() {
        let t0 = Date()
        var evaluator = BackgroundVerificationEvaluator(requiredMatchFrames: 2, strangerThresholdFrames: 5, timeoutSeconds: 2.5, startDate: t0)

        for i in 1...4 {
            #expect(evaluator.evaluate(faceDetected: true, hasValidLandmarks: true, matched: false, now: t0.addingTimeInterval(Double(i) * 0.1)) == .scanning)
        }
        #expect(evaluator.evaluate(faceDetected: true, hasValidLandmarks: true, matched: false, now: t0.addingTimeInterval(0.5)) == .strangerDetected)
    }

    @Test("Times out cleanly when no face is visible")
    func timesOutWithoutFace() {
        let t0 = Date()
        var evaluator = BackgroundVerificationEvaluator(requiredMatchFrames: 2, strangerThresholdFrames: 10, timeoutSeconds: 2.0, startDate: t0)

        #expect(evaluator.evaluate(faceDetected: false, hasValidLandmarks: false, matched: false, now: t0.addingTimeInterval(0.5)) == .scanning)
        #expect(evaluator.evaluate(faceDetected: false, hasValidLandmarks: false, matched: false, now: t0.addingTimeInterval(2.1)) == .timedOut)
    }

    @Test("VaultSettings defaults silentBackgroundOnly to true even for legacy configs")
    func silentBackgroundOnlyDefaultsTrue() throws {
        let defaults = VaultSettings()
        #expect(defaults.silentBackgroundOnly == true)

        let legacyJSON = Data("""
        {
          "unlockPolicy": "faceOrLaptopFallback",
          "defaultLockMode": "instantGuard",
          "allowFaceUnlock": true,
          "allowPasswordUnlock": true,
          "backgroundFaceUnlock": true,
          "requireBlinkLiveness": true,
          "captureTheftPhotos": true,
          "matchThreshold": 0.78,
          "autoRelockOnAppQuit": true,
          "autoRelockOnScreenLock": true,
          "enableMobileMonitor": true,
          "mobileMonitorPort": 8745,
          "mobileAccessToken": "tok"
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(VaultSettings.self, from: legacyJSON)
        #expect(decoded.silentBackgroundOnly == true)
    }
}
