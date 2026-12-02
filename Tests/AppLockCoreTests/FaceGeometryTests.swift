import CoreGraphics
import CoreImage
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

    @Test("Geometry descriptor ignores eyebrows and chin changes while focusing on eyes, nose, ears, and mouth")
    func geometryFocusesOnlyOnEyesNoseEarsMouth() throws {
        let baseline = makeSyntheticFace()
        let baseVec = try #require(FaceGeometry.extractGeometricDescriptor(from: baseline))

        // Drastically shift eyebrows and lower chin point -> descriptor must stay identical
        let alteredHairBrowsChin = FaceLandmarkPoints(
            leftEye: baseline.leftEye,
            rightEye: baseline.rightEye,
            leftEyebrow: [CGPoint(x: -95, y: 120), CGPoint(x: -10, y: 140)],
            rightEyebrow: [CGPoint(x: 10, y: 140), CGPoint(x: 95, y: 120)],
            nose: baseline.nose,
            noseCrest: baseline.noseCrest,
            outerLips: baseline.outerLips,
            innerLips: baseline.innerLips,
            faceContour: [
                baseline.faceContour[0],
                CGPoint(x: -75, y: -180),
                CGPoint(x: 0, y: -260),
                CGPoint(x: 75, y: -180),
                baseline.faceContour[4]
            ]
        )
        let unalteredVec = try #require(FaceGeometry.extractGeometricDescriptor(from: alteredHairBrowsChin))
        #expect(FaceGeometry.cosineSimilarity(baseVec, unalteredVec) > 0.9999)

        // Mask non-target pixels in FaceAlignment and verify forehead/corners stay neutral gray (0.5)
        let size = 128
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Paint loud checkerboard pattern across entire image (simulating hair/shirt/wall clutter)
        ctx.setFillColor(red: 0.95, green: 0.1, blue: 0.1, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let testCG = try #require(ctx.makeImage())
        let metrics = try #require(FaceGeometry.computeEyeMetrics(from: FaceLandmarkPoints(
            leftEye: [CGPoint(x: 44, y: 74), CGPoint(x: 50, y: 74)],
            rightEye: [CGPoint(x: 78, y: 74), CGPoint(x: 84, y: 74)],
            leftEyebrow: [],
            rightEyebrow: [],
            nose: [CGPoint(x: 64, y: 54)],
            noseCrest: [],
            outerLips: [CGPoint(x: 64, y: 36)],
            innerLips: [],
            faceContour: []
        )))
        let maskedPixels = try #require(FaceAlignment.alignedInnerFaceGrayscalePixels(
            from: CIImage(cgImage: testCG),
            eyeMetrics: metrics,
            landmarks: nil,
            outputSize: 96
        ))
        // Top-center forehead/hair pixel (y=5 in top-down buffer) must be masked to neutral 0.5 gray
        let topForeheadVal = maskedPixels[5 * 96 + 48]
        #expect(abs(topForeheadVal - 0.5) < 0.03)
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
