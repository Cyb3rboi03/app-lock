import CoreGraphics
import Foundation
import Testing
@testable import AppLockCore

@Suite("Face Geometry & Liveness")
struct FaceGeometryTests {
    private func makeSyntheticFace(
        scale: CGFloat = 100,
        offset: CGPoint = .zero,
        angle: CGFloat = 0,
        jawWidthFactor: CGFloat = 1.0
    ) -> FaceLandmarkPoints {
        func transform(_ p: CGPoint) -> CGPoint {
            let sx = p.x * scale
            let sy = p.y * scale
            let rx = sx * cos(angle) - sy * sin(angle)
            let ry = sx * sin(angle) + sy * cos(angle)
            return CGPoint(x: rx + offset.x, y: ry + offset.y)
        }

        let leftEye = [
            CGPoint(x: -0.65, y: 0.0), CGPoint(x: -0.50, y: 0.06),
            CGPoint(x: -0.35, y: 0.0), CGPoint(x: -0.50, y: -0.06)
        ].map(transform)

        let rightEye = [
            CGPoint(x: 0.35, y: 0.0), CGPoint(x: 0.50, y: 0.06),
            CGPoint(x: 0.65, y: 0.0), CGPoint(x: 0.50, y: -0.06)
        ].map(transform)

        let leftBrow = [CGPoint(x: -0.7, y: 0.25), CGPoint(x: -0.3, y: 0.27)].map(transform)
        let rightBrow = [CGPoint(x: 0.3, y: 0.27), CGPoint(x: 0.7, y: 0.25)].map(transform)
        let nose = [CGPoint(x: -0.18, y: -0.50), CGPoint(x: 0.0, y: -0.54), CGPoint(x: 0.18, y: -0.50)].map(transform)
        let noseCrest = [CGPoint(x: 0.0, y: 0.05), CGPoint(x: 0.0, y: -0.50)].map(transform)
        let outerLips = [CGPoint(x: -0.36, y: -0.95), CGPoint(x: 0.0, y: -0.88), CGPoint(x: 0.36, y: -0.95), CGPoint(x: 0.0, y: -1.04)].map(transform)
        let contour = [
            CGPoint(x: -0.95 * jawWidthFactor, y: -0.1),
            CGPoint(x: -0.75 * jawWidthFactor, y: -1.1),
            CGPoint(x: 0.0, y: -1.65),
            CGPoint(x: 0.75 * jawWidthFactor, y: -1.1),
            CGPoint(x: 0.95 * jawWidthFactor, y: -0.1)
        ].map(transform)

        return FaceLandmarkPoints(
            leftEye: leftEye,
            rightEye: rightEye,
            leftEyebrow: leftBrow,
            rightEyebrow: rightBrow,
            nose: nose,
            noseCrest: noseCrest,
            outerLips: outerLips,
            innerLips: [],
            faceContour: contour
        )
    }

    @Test("Geometric descriptor is invariant to scale, translation, and roll rotation")
    func descriptorInvariance() throws {
        let base = try #require(FaceGeometry.extractGeometricDescriptor(from: makeSyntheticFace()))
        let transformed = try #require(
            FaceGeometry.extractGeometricDescriptor(
                from: makeSyntheticFace(scale: 245, offset: CGPoint(x: 640, y: 310), angle: 0.42)
            )
        )
        let similarity = FaceGeometry.cosineSimilarity(base, transformed)
        #expect(similarity > 0.9999)
    }

    @Test("Different face proportions reduce geometric cosine similarity")
    func differentFaceProportions() throws {
        let owner = try #require(FaceGeometry.extractGeometricDescriptor(from: makeSyntheticFace(jawWidthFactor: 0.85)))
        let other = try #require(FaceGeometry.extractGeometricDescriptor(from: makeSyntheticFace(jawWidthFactor: 1.55)))
        let similarity = FaceGeometry.cosineSimilarity(owner, other)
        #expect(similarity < 0.985)
    }

    @Test("Liveness tracker rejects static photos and accepts blink or 3D head turn")
    func livenessRejectsStaticPhotoAndAcceptsBlink() {
        let tracker = LivenessTracker()
        let t0 = Date()

        var lastStatus: LivenessTracker.Status?
        for i in 0..<10 {
            lastStatus = tracker.record(
                ear: 0.32,
                yawRadians: 0.01,
                faceCenterNormalized: CGPoint(x: 0.5, y: 0.5),
                requireBlink: true,
                now: t0.addingTimeInterval(Double(i) * 0.1)
            )
        }
        #expect(lastStatus?.isLive == false)
        #expect(lastStatus?.blinkCount == 0)

        _ = tracker.record(ear: 0.14, yawRadians: 0.01, faceCenterNormalized: CGPoint(x: 0.5, y: 0.5), requireBlink: true, now: t0.addingTimeInterval(1.1))
        let postBlink = tracker.record(ear: 0.32, yawRadians: 0.01, faceCenterNormalized: CGPoint(x: 0.5, y: 0.5), requireBlink: true, now: t0.addingTimeInterval(1.3))
        #expect(postBlink.isLive)
        #expect(postBlink.blinkCount == 1)

        tracker.reset()
        _ = tracker.record(ear: 0.30, yawRadians: -0.11, faceCenterNormalized: CGPoint(x: 0.48, y: 0.5), requireBlink: true, now: t0)
        let turned = tracker.record(ear: 0.30, yawRadians: 0.12, faceCenterNormalized: CGPoint(x: 0.52, y: 0.5), requireBlink: true, now: t0.addingTimeInterval(0.3))
        #expect(turned.isLive)
    }
}
