import CoreGraphics
import Foundation

/// Pure geometric representation of facial landmarks in eye-normalized canonical space,
/// plus real-time blink and head-motion liveness state machine.
public struct FaceLandmarkPoints: Sendable {
    public let leftEye: [CGPoint]
    public let rightEye: [CGPoint]
    public let leftEyebrow: [CGPoint]
    public let rightEyebrow: [CGPoint]
    public let nose: [CGPoint]
    public let noseCrest: [CGPoint]
    public let outerLips: [CGPoint]
    public let innerLips: [CGPoint]
    public let faceContour: [CGPoint]
    public let yawRadians: Double
    public let rollRadians: Double
    public let pitchRadians: Double

    public init(
        leftEye: [CGPoint],
        rightEye: [CGPoint],
        leftEyebrow: [CGPoint],
        rightEyebrow: [CGPoint],
        nose: [CGPoint],
        noseCrest: [CGPoint],
        outerLips: [CGPoint],
        innerLips: [CGPoint],
        faceContour: [CGPoint],
        yawRadians: Double = 0,
        rollRadians: Double = 0,
        pitchRadians: Double = 0
    ) {
        self.leftEye = leftEye
        self.rightEye = rightEye
        self.leftEyebrow = leftEyebrow
        self.rightEyebrow = rightEyebrow
        self.nose = nose
        self.noseCrest = noseCrest
        self.outerLips = outerLips
        self.innerLips = innerLips
        self.faceContour = faceContour
        self.yawRadians = yawRadians
        self.rollRadians = rollRadians
        self.pitchRadians = pitchRadians
    }
}

public enum FaceGeometry {
    public struct EyeMetrics: Sendable {
        public let leftCenter: CGPoint
        public let rightCenter: CGPoint
        public let midpoint: CGPoint
        public let interOcularDistance: CGFloat
        public let rollAngleRadians: CGFloat
        public let leftEAR: Double
        public let rightEAR: Double
        public var averageEAR: Double { (leftEAR + rightEAR) * 0.5 }
    }

    public static func centroid(of points: [CGPoint]) -> CGPoint? {
        guard !points.isEmpty else { return nil }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }

    public static func computeEyeMetrics(from landmarks: FaceLandmarkPoints) -> EyeMetrics? {
        guard
            let leftCenter = centroid(of: landmarks.leftEye),
            let rightCenter = centroid(of: landmarks.rightEye)
        else {
            return nil
        }

        let dx = rightCenter.x - leftCenter.x
        let dy = rightCenter.y - leftCenter.y
        let distance = hypot(dx, dy)
        guard distance > 1.0 else { return nil }

        let midpoint = CGPoint(
            x: (leftCenter.x + rightCenter.x) * 0.5,
            y: (leftCenter.y + rightCenter.y) * 0.5
        )
        let angle = atan2(dy, dx)
        let ex = CGVector(dx: dx / distance, dy: dy / distance)
        let ey = CGVector(dx: -ex.dy, dy: ex.dx)

        let leftEAR = eyeAspectRatio(points: landmarks.leftEye, ex: ex, ey: ey)
        let rightEAR = eyeAspectRatio(points: landmarks.rightEye, ex: ex, ey: ey)

        return EyeMetrics(
            leftCenter: leftCenter,
            rightCenter: rightCenter,
            midpoint: midpoint,
            interOcularDistance: distance,
            rollAngleRadians: angle,
            leftEAR: leftEAR,
            rightEAR: rightEAR
        )
    }

    /// Computes scale- and rotation-invariant Eye Aspect Ratio (eye height / eye width) along the eye axis.
    public static func eyeAspectRatio(points: [CGPoint], ex: CGVector, ey: CGVector) -> Double {
        guard points.count >= 4 else { return 0.30 }
        var minX = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude

        for p in points {
            let projX = p.x * ex.dx + p.y * ex.dy
            let projY = p.x * ey.dx + p.y * ey.dy
            minX = min(minX, projX)
            maxX = max(maxX, projX)
            minY = min(minY, projY)
            maxY = max(maxY, projY)
        }
        let width = max(maxX - minX, 1e-4)
        let height = max(maxY - minY, 0)
        return Double(height / width)
    }

    /// Projects any image-space point into canonical coordinates where left eye=(-0.5, 0), right eye=(+0.5, 0).
    public static func canonicalPoint(_ point: CGPoint, metrics: EyeMetrics) -> CGPoint {
        let vx = point.x - metrics.midpoint.x
        let vy = point.y - metrics.midpoint.y
        let d = metrics.interOcularDistance
        let ex = CGVector(
            dx: (metrics.rightCenter.x - metrics.leftCenter.x) / d,
            dy: (metrics.rightCenter.y - metrics.leftCenter.y) / d
        )
        let ey = CGVector(dx: -ex.dy, dy: ex.dx)
        return CGPoint(
            x: (vx * ex.dx + vy * ex.dy) / d,
            y: (vx * ey.dx + vy * ey.dy) / d
        )
    }

    /// Builds an L2-normalized invariant facial geometry vector focused exclusively on Eyes, Nose, Ears, and Mouth.
    /// Eyebrows, forehead, hair, and lower chin are intentionally excluded.
    public static func extractGeometricDescriptor(from landmarks: FaceLandmarkPoints) -> [Float]? {
        guard let metrics = computeEyeMetrics(from: landmarks) else { return nil }

        func canonicalize(_ pts: [CGPoint]) -> [CGPoint] {
            pts.map { canonicalPoint($0, metrics: metrics) }
        }

        let leftEyeC = canonicalize(landmarks.leftEye)
        let rightEyeC = canonicalize(landmarks.rightEye)
        let noseC = canonicalize(landmarks.nose)
        let noseCrestC = canonicalize(landmarks.noseCrest)
        let outerLipsC = canonicalize(landmarks.outerLips)
        let innerLipsC = canonicalize(landmarks.innerLips)
        let contourC = canonicalize(landmarks.faceContour)

        func span(_ pts: [CGPoint]) -> (width: CGFloat, height: CGFloat, center: CGPoint) {
            guard !pts.isEmpty else { return (0, 0, .zero) }
            let xs = pts.map(\.x)
            let ys = pts.map(\.y)
            let minX = xs.min() ?? 0
            let maxX = xs.max() ?? 0
            let minY = ys.min() ?? 0
            let maxY = ys.max() ?? 0
            return (maxX - minX, maxY - minY, CGPoint(x: (minX + maxX) * 0.5, y: (minY + maxY) * 0.5))
        }

        let lEyeSpan = span(leftEyeC)
        let rEyeSpan = span(rightEyeC)
        let noseSpan = span(noseC)
        let crestSpan = span(noseCrestC)
        let mouthSpan = span(outerLipsC)
        let innerMouthSpan = span(innerLipsC)

        let noseTip = noseC.min(by: { $0.y < $1.y }) ?? noseSpan.center

        // Lateral preauricular left/right ear landmarks (upper ear-level endpoints on face contour only; excludes chin/jaw tip)
        let upperContour = contourC.filter { $0.y >= min(-0.65, noseTip.y * 1.15) }
        let leftEarAnchor = upperContour.filter { $0.x < -0.55 }.min(by: { $0.x < $1.x })
            ?? contourC.first
            ?? CGPoint(x: -1.0, y: -0.15)
        let rightEarAnchor = upperContour.filter { $0.x > 0.55 }.max(by: { $0.x < $1.x })
            ?? contourC.last
            ?? CGPoint(x: 1.0, y: -0.15)

        let earTotalSpan = max(0.2, rightEarAnchor.x - leftEarAnchor.x)
        let leftEyeToEarX = abs(-0.5 - leftEarAnchor.x)
        let rightEyeToEarX = abs(rightEarAnchor.x - 0.5)
        let leftEarToNoseDist = hypot(noseTip.x - leftEarAnchor.x, noseTip.y - leftEarAnchor.y)
        let rightEarToNoseDist = hypot(noseTip.x - rightEarAnchor.x, noseTip.y - rightEarAnchor.y)
        let leftEyeToMouthDist = hypot(-0.5 - mouthSpan.center.x, 0.0 - mouthSpan.center.y)
        let rightEyeToMouthDist = hypot(0.5 - mouthSpan.center.x, 0.0 - mouthSpan.center.y)

        let rawFeatures: [Float] = [
            // Eyes (6)
            Float(lEyeSpan.width),
            Float(lEyeSpan.height),
            Float(rEyeSpan.width),
            Float(rEyeSpan.height),
            Float(metrics.leftEAR),
            Float(metrics.rightEAR),
            // Nose (6)
            Float(noseSpan.width),
            Float(noseSpan.height),
            Float(noseTip.x),
            Float(noseTip.y),
            Float(crestSpan.height),
            Float(crestSpan.height / max(noseSpan.width, 0.1)),
            // Ears (7)
            Float(leftEyeToEarX),
            Float(rightEyeToEarX),
            Float(earTotalSpan),
            Float(leftEarAnchor.y),
            Float(rightEarAnchor.y),
            Float(leftEarToNoseDist),
            Float(rightEarToNoseDist),
            // Mouth + Inter-Feature Ratios (7)
            Float(mouthSpan.width),
            Float(mouthSpan.height),
            Float(mouthSpan.center.y),
            Float(innerMouthSpan.width),
            Float(abs(noseTip.y - mouthSpan.center.y)),
            Float((leftEyeToMouthDist + rightEyeToMouthDist) * 0.5),
            Float(noseSpan.width / max(mouthSpan.width, 0.1))
        ]

        return l2Normalize(rawFeatures)
    }

    public static func l2Normalize(_ vector: [Float]) -> [Float] {
        var normSq: Float = 0
        for v in vector { normSq += v * v }
        let norm = sqrt(normSq)
        guard norm > 1e-8 else { return vector }
        return vector.map { $0 / norm }
    }

    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Double = 0
        var normA: Double = 0
        var normB: Double = 0
        for i in 0..<a.count {
            let va = Double(a[i])
            let vb = Double(b[i])
            dot += va * vb
            normA += va * va
            normB += vb * vb
        }
        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 1e-12 else { return 0 }
        return max(-1.0, min(1.0, dot / denom))
    }

    public static func euclideanDistance(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 999.0 }
        var sumSq: Double = 0
        for i in 0..<a.count {
            let diff = Double(a[i]) - Double(b[i])
            sumSq += diff * diff
        }
        return sqrt(sumSq)
    }

    /// Converts geometric vector distance into a sharp identity score: identical faces score ~0.95-1.0,
    /// small pose changes score ~0.75-0.90, and distinct facial proportions drop cleanly toward 0.1-0.3.
    public static func calibratedDistanceSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        let d = euclideanDistance(a, b)
        return exp(-(d * d) / 0.045)
    }

    /// Extracts an illumination-invariant spatial CS-LBP + block-normalized shading descriptor from an aligned inner-face crop.
    public static func extractTextureIdentityDescriptor(from grayPixels: [Float], width: Int, height: Int) -> [Float]? {
        guard grayPixels.count == width * height, width >= 48, height >= 48 else { return nil }

        // 1. Center-Symmetric Local Binary Pattern (8x8 spatial grid x 16 bins = 1024-D)
        let gridCols = 8
        let gridRows = 8
        let cellW = max(1, (width - 4) / gridCols)
        let cellH = max(1, (height - 4) / gridRows)
        var lbpHist = [Float](repeating: 0, count: gridCols * gridRows * 16)

        for gy in 0..<gridRows {
            for gx in 0..<gridCols {
                let yStart = 2 + gy * cellH
                let xStart = 2 + gx * cellW
                let yEnd = min(height - 2, yStart + cellH)
                let xEnd = min(width - 2, xStart + cellW)
                let baseBin = (gy * gridCols + gx) * 16

                for y in yStart..<yEnd {
                    for x in xStart..<xEnd {
                        let r = 2
                        // 4 opposite neighbor pairs at radius 2 around center (E-W, NE-SW, N-S, NW-SE)
                        let p0 = grayPixels[y * width + (x + r)] - grayPixels[y * width + (x - r)]
                        let p1 = grayPixels[(y - r) * width + (x + r)] - grayPixels[(y + r) * width + (x - r)]
                        let p2 = grayPixels[(y - r) * width + x] - grayPixels[(y + r) * width + x]
                        let p3 = grayPixels[(y - r) * width + (x - r)] - grayPixels[(y + r) * width + (x + r)]

                        // Threshold around small noise floor so masked/flat 0.5 areas emit zero signal
                        let eps: Float = 0.012
                        let weight = abs(p0) + abs(p1) + abs(p2) + abs(p3)
                        guard weight >= 0.025 else { continue }
                        var code = 0
                        if p0 > eps { code |= 1 }
                        if p1 > eps { code |= 2 }
                        if p2 > eps { code |= 4 }
                        if p3 > eps { code |= 8 }
                        lbpHist[baseBin + code] += min(1.0, weight * 4.0)
                    }
                }

                // Per-cell L2 normalize only if non-empty (leaves fully masked cells at exact 0)
                let slice = Array(lbpHist[baseBin..<(baseBin + 16)])
                let normCell = l2Normalize(slice)
                for b in 0..<16 {
                    lbpHist[baseBin + b] = normCell[b]
                }
            }
        }
        let normalizedLBP = l2Normalize(lbpHist)

        // 2. Illumination-normalized 16x16 inner-face shading patch (zero-mean, unit-variance -> invariant to global brightness)
        let dsSize = 16
        var patch = [Float](repeating: 0, count: dsSize * dsSize)
        for dy in 0..<dsSize {
            for dx in 0..<dsSize {
                let y0 = (dy * height) / dsSize
                let y1 = max(y0 + 1, ((dy + 1) * height) / dsSize)
                let x0 = (dx * width) / dsSize
                let x1 = max(x0 + 1, ((dx + 1) * width) / dsSize)
                var acc: Float = 0
                var count = 0
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        acc += grayPixels[y * width + x]
                        count += 1
                    }
                }
                patch[dy * dsSize + dx] = acc / Float(max(1, count))
            }
        }
        let mean = patch.reduce(0, +) / Float(patch.count)
        let centered = patch.map { $0 - mean }
        let normalizedPatch = l2Normalize(centered)

        // Combine weighted 0.70 CS-LBP + 0.30 normalized shading
        var combined = [Float]()
        combined.reserveCapacity(normalizedLBP.count + normalizedPatch.count)
        for v in normalizedLBP { combined.append(v * 0.837) }
        for v in normalizedPatch { combined.append(v * 0.548) }
        return l2Normalize(combined)
    }
}

/// Tracks temporal eye blink and 3D head-motion liveness across consecutive webcam frames
/// to reject static photographs held in front of the camera.
public final class LivenessTracker: @unchecked Sendable {
    public struct Status: Sendable {
        public let isLive: Bool
        public let blinkCount: Int
        public let yawSpanRadians: Double
        public let frameCount: Int
        public let promptHint: String
    }

    private struct Sample {
        let ear: Double
        let yaw: Double
        let center: CGPoint
        let timestamp: Date
    }

    private let lock = NSLock()
    private var samples: [Sample] = []
    private var sawEyeClosure = false
    private var blinkCount = 0
    private let maxSamples = 45

    public init() {}

    public func reset() {
        lock.withLock {
            samples.removeAll()
            sawEyeClosure = false
            blinkCount = 0
        }
    }

    public func record(
        ear: Double,
        yawRadians: Double,
        faceCenterNormalized: CGPoint,
        requireBlink: Bool,
        now: Date = Date()
    ) -> Status {
        lock.withLock {
            // Prune samples older than 6 seconds
            samples.removeAll { now.timeIntervalSince($0.timestamp) > 6.0 }
            samples.append(Sample(ear: ear, yaw: yawRadians, center: faceCenterNormalized, timestamp: now))
            if samples.count > maxSamples {
                samples.removeFirst(samples.count - maxSamples)
            }

            // Compute open-eye baseline from upper quantile of observed EAR
            let sortedEAR = samples.map(\.ear).sorted()
            let baselineIndex = min(sortedEAR.count - 1, max(0, Int(Double(sortedEAR.count) * 0.75)))
            let baselineEAR = max(sortedEAR[baselineIndex], 0.22)

            if ear < baselineEAR * 0.72 || ear < 0.175 {
                sawEyeClosure = true
            } else if sawEyeClosure && ear >= baselineEAR * 0.84 {
                blinkCount += 1
                sawEyeClosure = false
            }

            let yaws = samples.map(\.yaw)
            let yawSpan = (yaws.max() ?? 0) - (yaws.min() ?? 0)

            let xs = samples.map { Double($0.center.x) }
            let ys = samples.map { Double($0.center.y) }
            let motionSpan = hypot((xs.max() ?? 0) - (xs.min() ?? 0), (ys.max() ?? 0) - (ys.min() ?? 0))

            let isLive: Bool
            let hint: String
            if requireBlink {
                // Accept a genuine blink OR decisive 3D head turn (>= ~11 degrees)
                if blinkCount >= 1 || yawSpan >= 0.20 {
                    isLive = true
                    hint = "Liveness confirmed"
                } else if sawEyeClosure {
                    isLive = false
                    hint = "Open eyes to complete blink check"
                } else {
                    isLive = false
                    hint = "Blink once or turn head slightly"
                }
            } else {
                // Relaxed mode still requires multi-frame natural micro-motion
                if samples.count >= 4 && (blinkCount >= 1 || yawSpan >= 0.04 || motionSpan >= 0.012) {
                    isLive = true
                    hint = "Liveness confirmed"
                } else {
                    isLive = false
                    hint = "Hold steady in view of camera..."
                }
            }

            return Status(
                isLive: isLive,
                blinkCount: blinkCount,
                yawSpanRadians: yawSpan,
                frameCount: samples.count,
                promptHint: hint
            )
        }
    }
}
