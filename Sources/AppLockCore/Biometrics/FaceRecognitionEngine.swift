@preconcurrency import CoreImage
@preconcurrency import CoreML
import Foundation
import ImageIO
@preconcurrency import Vision

public struct FaceAnalysisResult: Sendable {
    public let faceDetected: Bool
    public let boundingBoxNormalized: CGRect? // Vision bottom-left normalized [0,1]
    public let qualityScore: Float
    public let eyeMetrics: FaceGeometry.EyeMetrics?
    public let geometricDescriptor: [Float]?
    public let visionFeaturePrint: [Float]?
    public let textureDescriptor: [Float]?
    public let coreMLEmbedding: [Float]?
    public let yawRadians: Double
    public let rollRadians: Double
    public let statusHint: String

    public init(
        faceDetected: Bool,
        boundingBoxNormalized: CGRect?,
        qualityScore: Float,
        eyeMetrics: FaceGeometry.EyeMetrics?,
        geometricDescriptor: [Float]?,
        visionFeaturePrint: [Float]?,
        textureDescriptor: [Float]? = nil,
        coreMLEmbedding: [Float]?,
        yawRadians: Double,
        rollRadians: Double,
        statusHint: String
    ) {
        self.faceDetected = faceDetected
        self.boundingBoxNormalized = boundingBoxNormalized
        self.qualityScore = qualityScore
        self.eyeMetrics = eyeMetrics
        self.geometricDescriptor = geometricDescriptor
        self.visionFeaturePrint = visionFeaturePrint
        self.textureDescriptor = textureDescriptor
        self.coreMLEmbedding = coreMLEmbedding
        self.yawRadians = yawRadians
        self.rollRadians = rollRadians
        self.statusHint = statusHint
    }

    public static let noFace = FaceAnalysisResult(
        faceDetected: false,
        boundingBoxNormalized: nil,
        qualityScore: 0,
        eyeMetrics: nil,
        geometricDescriptor: nil,
        visionFeaturePrint: nil,
        textureDescriptor: nil,
        coreMLEmbedding: nil,
        yawRadians: 0,
        rollRadians: 0,
        statusHint: "Position your face in front of the camera"
    )
}

public struct FaceVerificationMatch: Sendable {
    public let matched: Bool
    public let similarityScore: Double
    public let engineUsed: String
    public let bestPoseLabel: String?
}

/// Optional CoreML neural face embedding runner (supports MobileFaceNet, FaceNet, ArcFace .mlmodel/.mlpackage/.mlmodelc).
public final class CoreMLFaceEmbedder: @unchecked Sendable {
    public let modelName: String
    private let model: MLModel
    private let inputName: String
    private let inputKind: InputKind
    private let outputName: String

    private enum InputKind {
        case image(width: Int, height: Int)
        case multiArray(shape: [Int], channelsFirst: Bool, width: Int, height: Int)
    }

    public init(modelURL: URL, compiledCacheDirectory: URL) throws {
        let compiledURL: URL
        if modelURL.pathExtension == "mlmodelc" {
            compiledURL = modelURL
        } else {
            try FileManager.default.createDirectory(at: compiledCacheDirectory, withIntermediateDirectories: true)
            let targetCache = compiledCacheDirectory.appendingPathComponent(
                modelURL.deletingPathExtension().lastPathComponent + ".mlmodelc"
            )
            if FileManager.default.fileExists(atPath: targetCache.path) {
                compiledURL = targetCache
            } else {
                let tempCompiled = try MLModel.compileModel(at: modelURL)
                if FileManager.default.fileExists(atPath: targetCache.path) {
                    try? FileManager.default.removeItem(at: targetCache)
                }
                try FileManager.default.moveItem(at: tempCompiled, to: targetCache)
                compiledURL = targetCache
            }
        }

        let config = MLModelConfiguration()
        config.computeUnits = .all
        self.model = try MLModel(contentsOf: compiledURL, configuration: config)
        self.modelName = modelURL.deletingPathExtension().lastPathComponent

        guard let (inName, inDesc) = model.modelDescription.inputDescriptionsByName.first else {
            throw AppLockError.coreMLModelInvalid("Model has no inputs")
        }
        self.inputName = inName

        if let constraint = inDesc.imageConstraint {
            self.inputKind = .image(width: constraint.pixelsWide, height: constraint.pixelsHigh)
        } else if let arrayConstraint = inDesc.multiArrayConstraint {
            let dims = arrayConstraint.shape.map { $0.intValue }
            if dims.count == 4 && dims[1] == 3 {
                self.inputKind = .multiArray(shape: dims, channelsFirst: true, width: dims[3], height: dims[2])
            } else if dims.count == 4 && dims[3] == 3 {
                self.inputKind = .multiArray(shape: dims, channelsFirst: false, width: dims[2], height: dims[1])
            } else {
                throw AppLockError.coreMLModelInvalid("Unsupported input tensor shape: \(dims)")
            }
        } else {
            throw AppLockError.coreMLModelInvalid("Unsupported input type for \(inName)")
        }

        guard let outEntry = model.modelDescription.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })
                ?? model.modelDescription.outputDescriptionsByName.first
        else {
            throw AppLockError.coreMLModelInvalid("Model has no MultiArray embedding output")
        }
        self.outputName = outEntry.key
    }

    public var expectedInputSize: Int {
        switch inputKind {
        case .image(let width, _): return width
        case .multiArray(_, _, let width, _): return width
        }
    }

    public func embed(alignedFaceCGImage image: CGImage) throws -> [Float] {
        let featureValue: MLFeatureValue
        switch inputKind {
        case .image(let width, let height):
            let resized = try Self.resizeCGImage(image, width: width, height: height)
            featureValue = try MLFeatureValue(cgImage: resized, pixelsWide: width, pixelsHigh: height, pixelFormatType: kCVPixelFormatType_32BGRA)
        case .multiArray(let shape, let channelsFirst, let width, let height):
            let resized = try Self.resizeCGImage(image, width: width, height: height)
            let array = try Self.makeNormalizedRGBArray(from: resized, shape: shape, channelsFirst: channelsFirst, width: width, height: height)
            featureValue = MLFeatureValue(multiArray: array)
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: featureValue])
        let output = try model.prediction(from: provider)
        guard let multiArray = output.featureValue(for: outputName)?.multiArrayValue else {
            throw AppLockError.coreMLModelInvalid("Missing multiArray output '\(outputName)'")
        }

        var raw = [Float](repeating: 0, count: multiArray.count)
        for i in 0..<multiArray.count {
            raw[i] = multiArray[i].floatValue
        }
        return FaceGeometry.l2Normalize(raw)
    }

    private static func resizeCGImage(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        if image.width == width && image.height == height {
            return image
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw AppLockError.coreMLModelInvalid("Unable to allocate resize context")
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = ctx.makeImage() else {
            throw AppLockError.coreMLModelInvalid("Failed resizing aligned face image")
        }
        return result
    }

    private static func makeNormalizedRGBArray(
        from image: CGImage,
        shape: [Int],
        channelsFirst: Bool,
        width: Int,
        height: Int
    ) throws -> MLMultiArray {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw AppLockError.coreMLModelInvalid("Unable to extract RGBA pixels")
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let mlShape = shape.map { NSNumber(value: $0) }
        let array = try MLMultiArray(shape: mlShape, dataType: .float32)
        let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
        let planeSize = width * height

        for y in 0..<height {
            for x in 0..<width {
                let pxIdx = (y * width + x) * 4
                let r = (Float(rgba[pxIdx]) / 127.5) - 1.0
                let g = (Float(rgba[pxIdx + 1]) / 127.5) - 1.0
                let b = (Float(rgba[pxIdx + 2]) / 127.5) - 1.0

                if channelsFirst {
                    let spatialIdx = y * width + x
                    ptr[spatialIdx] = r
                    ptr[planeSize + spatialIdx] = g
                    ptr[2 * planeSize + spatialIdx] = b
                } else {
                    let base = (y * width + x) * 3
                    ptr[base] = r
                    ptr[base + 1] = g
                    ptr[base + 2] = b
                }
            }
        }
        return array
    }
}

/// Performs face detection, quality validation, eye-aligned normalization, and dual-engine feature extraction
/// (CoreML MobileFaceNet/FaceNet when present, plus Apple Vision FeaturePrint + 26-D geometric descriptor).
public final class FaceRecognitionEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var coreMLEmbedder: CoreMLFaceEmbedder?
    private let modelsCacheDirectory: URL

    public init(modelsDirectory: URL, explicitModelURL: URL? = nil) {
        self.modelsCacheDirectory = modelsDirectory.appendingPathComponent("Compiled", isDirectory: true)
        reloadCoreMLModel(modelsDirectory: modelsDirectory, explicitModelURL: explicitModelURL)
    }

    public var activeEngineDescription: String {
        lock.withLock {
            if let embedder = coreMLEmbedder {
                return "CoreML (\(embedder.modelName)) + Eyes/Nose/Ears/Mouth Liveness"
            }
            return "Apple Vision (Eyes, Nose, Ears & Mouth)"
        }
    }

    public var isCoreMLActive: Bool {
        lock.withLock { coreMLEmbedder != nil }
    }

    public func reloadCoreMLModel(modelsDirectory: URL, explicitModelURL: URL?) {
        let candidateURL = findModelURL(modelsDirectory: modelsDirectory, explicitModelURL: explicitModelURL)
        guard let url = candidateURL else {
            lock.withLock { coreMLEmbedder = nil }
            return
        }
        do {
            let embedder = try CoreMLFaceEmbedder(modelURL: url, compiledCacheDirectory: modelsCacheDirectory)
            lock.withLock { coreMLEmbedder = embedder }
        } catch {
            lock.withLock { coreMLEmbedder = nil }
        }
    }

    private func findModelURL(modelsDirectory: URL, explicitModelURL: URL?) -> URL? {
        if let explicit = explicitModelURL, FileManager.default.fileExists(atPath: explicit.path) {
            return explicit
        }
        let bundledNames = ["MobileFaceNet", "FaceNet", "ArcFace", "FaceEmbedding"]
        for name in bundledNames {
            for ext in ["mlmodelc", "mlpackage", "mlmodel"] {
                if let url = Bundle.main.url(forResource: name, withExtension: ext) {
                    return url
                }
            }
        }
        if let items = try? FileManager.default.contentsOfDirectory(at: modelsDirectory, includingPropertiesForKeys: nil) {
            if let found = items.first(where: { ["mlmodelc", "mlpackage", "mlmodel"].contains($0.pathExtension) }) {
                return found
            }
        }
        return nil
    }

    public func analyze(pixelBuffer: CVPixelBuffer) -> FaceAnalysisResult {
        let all = analyzeAll(pixelBuffer: pixelBuffer)
        return all.first(where: { $0.geometricDescriptor != nil }) ?? all.first ?? .noFace
    }

    public func analyze(cgImage: CGImage) -> FaceAnalysisResult {
        let all = analyzeAll(cgImage: cgImage)
        return all.first(where: { $0.geometricDescriptor != nil }) ?? all.first ?? .noFace
    }

    /// Detects and analyzes every face visible in a camera frame (for multi-person scenes).
    public func analyzeAll(pixelBuffer: CVPixelBuffer) -> [FaceAnalysisResult] {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let imageSize = ciImage.extent.size
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        return runVisionAllFacesPipeline(handler: handler, ciImage: ciImage, imageSize: imageSize)
    }

    /// Detects and analyzes every face visible in a still CGImage.
    public func analyzeAll(cgImage: CGImage) -> [FaceAnalysisResult] {
        let ciImage = CIImage(cgImage: cgImage)
        let imageSize = ciImage.extent.size
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        return runVisionAllFacesPipeline(handler: handler, ciImage: ciImage, imageSize: imageSize)
    }

    /// Analyzes JPEG image data from mobile cameras, normalizing EXIF orientation or testing standard rotations.
    public func analyzeMobileJPEG(_ data: Data) -> (analysis: FaceAnalysisResult, orientedImage: CGImage?) {
        let (all, orientedImage) = analyzeAllMobileFacesJPEG(data)
        let bestSingle = all.first(where: { $0.geometricDescriptor != nil }) ?? all.first ?? .noFace
        return (bestSingle, orientedImage)
    }

    /// Analyzes all faces visible in mobile JPEG selfie data after resolving EXIF or sensor rotation.
    public func analyzeAllMobileFacesJPEG(_ data: Data) -> (analyses: [FaceAnalysisResult], orientedImage: CGImage?) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let rawCI = CIImage(data: data, options: [.applyOrientationProperty: true])
        else {
            return ([], nil)
        }
        let context = CIContext()
        var fallbackResults: [FaceAnalysisResult] = []
        var fallbackImage: CGImage?

        if let uprightCG = context.createCGImage(rawCI, from: rawCI.extent) {
            let results = analyzeAll(cgImage: uprightCG)
            if results.contains(where: { $0.geometricDescriptor != nil }) {
                return (results, uprightCG)
            }
            if !results.isEmpty {
                fallbackResults = results
                fallbackImage = uprightCG
            }
        }
        // Fallback: try raw image under common camera orientations if EXIF was stripped
        guard let baseCG = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return (fallbackResults, fallbackImage)
        }
        let baseCI = CIImage(cgImage: baseCG)
        for orientation in [CGImagePropertyOrientation.up, .right, .left, .down] {
            let oriented = baseCI.oriented(orientation)
            if let cg = context.createCGImage(oriented, from: oriented.extent) {
                let results = analyzeAll(cgImage: cg)
                if results.contains(where: { $0.geometricDescriptor != nil }) {
                    return (results, cg)
                }
                if fallbackResults.isEmpty && !results.isEmpty {
                    fallbackResults = results
                    fallbackImage = cg
                }
            }
        }
        return (fallbackResults, fallbackImage ?? baseCG)
    }

    private func runVisionAllFacesPipeline(
        handler: VNImageRequestHandler,
        ciImage: CIImage,
        imageSize: CGSize
    ) -> [FaceAnalysisResult] {
        let landmarksRequest = VNDetectFaceLandmarksRequest()
        landmarksRequest.constellation = .constellation76Points

        let qualityRequest = VNDetectFaceCaptureQualityRequest()

        do {
            try handler.perform([landmarksRequest, qualityRequest])
        } catch {
            return []
        }

        let faces = (landmarksRequest.results ?? []).sorted {
            ($0.boundingBox.width * $0.boundingBox.height) > ($1.boundingBox.width * $1.boundingBox.height)
        }
        guard !faces.isEmpty else {
            return []
        }

        return faces.map { face in
            analyzeFaceObservation(
                face,
                qualityResults: qualityRequest.results,
                ciImage: ciImage,
                imageSize: imageSize
            )
        }
    }

    private func matchingQuality(for boundingBox: CGRect, in qualityResults: [VNFaceObservation]?) -> Float? {
        guard let qualityResults, !qualityResults.isEmpty else { return nil }
        if let exact = qualityResults.first(where: { $0.boundingBox == boundingBox }) {
            return exact.faceCaptureQuality
        }
        let center = CGPoint(x: boundingBox.midX, y: boundingBox.midY)
        let nearest = qualityResults.min { a, b in
            let da = hypot(a.boundingBox.midX - center.x, a.boundingBox.midY - center.y)
            let db = hypot(b.boundingBox.midX - center.x, b.boundingBox.midY - center.y)
            return da < db
        }
        return nearest?.faceCaptureQuality
    }

    private func analyzeFaceObservation(
        _ face: VNFaceObservation,
        qualityResults: [VNFaceObservation]?,
        ciImage: CIImage,
        imageSize: CGSize
    ) -> FaceAnalysisResult {
        let quality = matchingQuality(for: face.boundingBox, in: qualityResults)
            ?? face.faceCaptureQuality
            ?? 0.5

        if face.boundingBox.width < 0.07 {
            return FaceAnalysisResult(
                faceDetected: true,
                boundingBoxNormalized: face.boundingBox,
                qualityScore: quality,
                eyeMetrics: nil,
                geometricDescriptor: nil,
                visionFeaturePrint: nil,
                coreMLEmbedding: nil,
                yawRadians: face.yaw?.doubleValue ?? 0,
                rollRadians: face.roll?.doubleValue ?? 0,
                statusHint: "Move closer to the camera"
            )
        }

        guard let landmarks = face.landmarks else {
            return FaceAnalysisResult(
                faceDetected: true,
                boundingBoxNormalized: face.boundingBox,
                qualityScore: quality,
                eyeMetrics: nil,
                geometricDescriptor: nil,
                visionFeaturePrint: nil,
                coreMLEmbedding: nil,
                yawRadians: face.yaw?.doubleValue ?? 0,
                rollRadians: face.roll?.doubleValue ?? 0,
                statusHint: "Face landmarks unclear — look toward camera"
            )
        }

        func pts(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            region?.pointsInImage(imageSize: imageSize) ?? []
        }

        let landmarkPoints = FaceLandmarkPoints(
            leftEye: pts(landmarks.leftEye),
            rightEye: pts(landmarks.rightEye),
            leftEyebrow: pts(landmarks.leftEyebrow),
            rightEyebrow: pts(landmarks.rightEyebrow),
            nose: pts(landmarks.nose),
            noseCrest: pts(landmarks.noseCrest),
            outerLips: pts(landmarks.outerLips),
            innerLips: pts(landmarks.innerLips),
            faceContour: pts(landmarks.faceContour),
            yawRadians: face.yaw?.doubleValue ?? 0,
            rollRadians: face.roll?.doubleValue ?? 0,
            pitchRadians: face.pitch?.doubleValue ?? 0
        )

        guard
            let eyeMetrics = FaceGeometry.computeEyeMetrics(from: landmarkPoints),
            let geoDescriptor = FaceGeometry.extractGeometricDescriptor(from: landmarkPoints)
        else {
            return FaceAnalysisResult(
                faceDetected: true,
                boundingBoxNormalized: face.boundingBox,
                qualityScore: quality,
                eyeMetrics: nil,
                geometricDescriptor: nil,
                visionFeaturePrint: nil,
                coreMLEmbedding: nil,
                yawRadians: landmarkPoints.yawRadians,
                rollRadians: landmarkPoints.rollRadians,
                statusHint: "Keep both eyes clearly visible"
            )
        }

        if quality < 0.12 {
            return FaceAnalysisResult(
                faceDetected: true,
                boundingBoxNormalized: face.boundingBox,
                qualityScore: quality,
                eyeMetrics: eyeMetrics,
                geometricDescriptor: geoDescriptor,
                visionFeaturePrint: nil,
                textureDescriptor: nil,
                coreMLEmbedding: nil,
                yawRadians: landmarkPoints.yawRadians,
                rollRadians: landmarkPoints.rollRadians,
                statusHint: "Improve lighting or hold steady"
            )
        }

        var featurePrintVec: [Float]?
        if let aligned224 = FaceAlignment.alignedFaceImage(
            from: ciImage,
            eyeMetrics: eyeMetrics,
            landmarks: landmarkPoints,
            outputSize: 224,
            normalizeLighting: true,
            maskNonTargetRegions: true
        ) {
            featurePrintVec = extractVisionFeaturePrint(from: aligned224)
        }

        var textureVec: [Float]?
        if let innerPixels = FaceAlignment.alignedInnerFaceGrayscalePixels(
            from: ciImage,
            eyeMetrics: eyeMetrics,
            landmarks: landmarkPoints,
            outputSize: 96
        ) {
            textureVec = FaceGeometry.extractTextureIdentityDescriptor(from: innerPixels, width: 96, height: 96)
        }

        var coreMLVec: [Float]?
        let activeEmbedder = lock.withLock { coreMLEmbedder }
        if let embedder = activeEmbedder,
           let alignedML = FaceAlignment.alignedFaceImage(
               from: ciImage,
               eyeMetrics: eyeMetrics,
               landmarks: nil,
               outputSize: embedder.expectedInputSize,
               normalizeLighting: false,
               maskNonTargetRegions: false
           ) {
            coreMLVec = try? embedder.embed(alignedFaceCGImage: alignedML)
        }

        let hasAppearanceEmbedding = featurePrintVec != nil || coreMLVec != nil
        return FaceAnalysisResult(
            faceDetected: true,
            boundingBoxNormalized: face.boundingBox,
            qualityScore: quality,
            eyeMetrics: eyeMetrics,
            geometricDescriptor: geoDescriptor,
            visionFeaturePrint: featurePrintVec,
            textureDescriptor: textureVec,
            coreMLEmbedding: coreMLVec,
            yawRadians: landmarkPoints.yawRadians,
            rollRadians: landmarkPoints.rollRadians,
            statusHint: hasAppearanceEmbedding ? "Face aligned" : "Improve lighting or face camera squarely"
        )
    }

    private func extractVisionFeaturePrint(from cgImage: CGImage) -> [Float]? {
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
            guard let observation = request.results?.first else { return nil }
            let count = observation.elementCount
            guard count > 0 else { return nil }

            let data = observation.data
            var floats = [Float](repeating: 0, count: count)
            switch observation.elementType {
            case .float:
                guard data.count >= count * MemoryLayout<Float>.size else { return nil }
                _ = floats.withUnsafeMutableBytes { dest in
                    data.copyBytes(to: dest, count: count * MemoryLayout<Float>.size)
                }
            case .double:
                guard data.count >= count * MemoryLayout<Double>.size else { return nil }
                var doubles = [Double](repeating: 0, count: count)
                _ = doubles.withUnsafeMutableBytes { dest in
                    data.copyBytes(to: dest, count: count * MemoryLayout<Double>.size)
                }
                floats = doubles.map { Float($0) }
            case .unknown:
                return nil
            @unknown default:
                return nil
            }
            return FaceGeometry.l2Normalize(floats)
        } catch {
            return nil
        }
    }

    /// Evaluates similarity of a live `FaceAnalysisResult` against enrolled owner templates.
    public func match(
        analysis: FaceAnalysisResult,
        against profile: EnrolledOwnerProfile,
        threshold: Double
    ) -> FaceVerificationMatch {
        guard
            analysis.faceDetected,
            let queryGeo = analysis.geometricDescriptor,
            !profile.templates.isEmpty
        else {
            return FaceVerificationMatch(matched: false, similarityScore: 0, engineUsed: activeEngineDescription, bestPoseLabel: nil)
        }

        var scoredTemplates: [(score: Double, pose: String, gatesPassed: Bool)] = []
        var usedCoreML = false
        var usedStrictTexture = false

        for template in profile.templates {
            let geoDistScore = FaceGeometry.calibratedDistanceSimilarity(queryGeo, template.geometricDescriptor)

            if let qML = analysis.coreMLEmbedding,
               let tML = template.coreMLEmbedding,
               qML.count == tML.count {
                usedCoreML = true
                let mlSim = FaceGeometry.cosineSimilarity(qML, tML)
                // CoreML face embeddings typically score ~0.58-0.90 for same identity; scale smoothly
                let fused = 0.85 * mlSim + 0.15 * geoDistScore
                let gatesPassed = mlSim >= 0.54 && geoDistScore >= 0.35
                scoredTemplates.append((fused, template.poseLabel, gatesPassed))
            } else if let qFP = analysis.visionFeaturePrint,
                      let tFP = template.visionFeaturePrint,
                      qFP.count == tFP.count {
                let fpSim = FaceGeometry.cosineSimilarity(qFP, tFP)
                // General scene FeaturePrint puts unrelated aligned faces around ~0.70-0.82; stretch [0.65, 0.89] -> [0, 1].
                let calibratedFP = max(0.0, min(1.0, (fpSim - 0.65) / 0.24))

                if let qTex = analysis.textureDescriptor,
                   let tTex = template.textureDescriptor,
                   qTex.count == tTex.count {
                    usedStrictTexture = true
                    let texSim = FaceGeometry.cosineSimilarity(qTex, tTex)
                    let calibratedTex = max(0.0, min(1.0, (texSim - 0.42) / 0.42))
                    let fused = 0.35 * calibratedFP + 0.45 * calibratedTex + 0.20 * geoDistScore
                    let gatesPassed = geoDistScore >= 0.45 && fpSim >= 0.80 && calibratedTex >= 0.35
                    scoredTemplates.append((fused, template.poseLabel, gatesPassed))
                } else {
                    let fused = 0.70 * calibratedFP + 0.30 * geoDistScore
                    let gatesPassed = fpSim >= 0.835 && geoDistScore >= 0.48
                    scoredTemplates.append((fused, template.poseLabel, gatesPassed))
                }
            }
            // Never fall back to geometry-only matching when appearance embeddings are missing.
        }

        guard !scoredTemplates.isEmpty else {
            return FaceVerificationMatch(matched: false, similarityScore: 0, engineUsed: activeEngineDescription, bestPoseLabel: nil)
        }

        scoredTemplates.sort { lhs, rhs in
            if lhs.gatesPassed != rhs.gatesPassed {
                return lhs.gatesPassed
            }
            return lhs.score > rhs.score
        }

        let topPassed = scoredTemplates[0].gatesPassed
        let topScore = scoredTemplates[0].score
        // Average of top-2 templates reduces single-frame noise when multiple poses are enrolled
        let effectiveScore: Double
        if scoredTemplates.count >= 2 {
            effectiveScore = (scoredTemplates[0].score * 0.65) + (scoredTemplates[1].score * 0.35)
        } else {
            effectiveScore = topScore
        }

        let finalScore = topPassed ? effectiveScore : min(effectiveScore, 0.59)
        let effectiveThreshold = usedCoreML ? min(threshold, 0.72) : threshold
        let engineLabel: String
        if usedCoreML {
            engineLabel = "CoreML Neural Face Embedding"
        } else if usedStrictTexture {
            engineLabel = "Apple Vision (Eyes, Nose, Ears & Mouth Fusion)"
        } else {
            engineLabel = "Apple Vision Strict Identity Fusion"
        }

        return FaceVerificationMatch(
            matched: topPassed && finalScore >= effectiveThreshold,
            similarityScore: finalScore,
            engineUsed: engineLabel,
            bestPoseLabel: scoredTemplates.first?.pose
        )
    }

    /// Evaluates every face detected in a frame and accepts if ANY face matches the registered owner profile.
    /// Other unregistered faces (friends, family members) in the same frame do not block the registered owner.
    public func matchBestFace(
        analyses: [FaceAnalysisResult],
        against profile: EnrolledOwnerProfile,
        threshold: Double
    ) -> (analysis: FaceAnalysisResult, match: FaceVerificationMatch) {
        let validCandidates = analyses.filter { $0.faceDetected && $0.geometricDescriptor != nil }
        guard !validCandidates.isEmpty else {
            let fallbackAnalysis = analyses.first ?? .noFace
            let emptyMatch = FaceVerificationMatch(matched: false, similarityScore: 0, engineUsed: activeEngineDescription, bestPoseLabel: nil)
            return (fallbackAnalysis, emptyMatch)
        }

        var bestCandidate = validCandidates[0]
        var bestMatch = match(analysis: bestCandidate, against: profile, threshold: threshold)

        for candidate in validCandidates.dropFirst() {
            let candidateMatch = match(analysis: candidate, against: profile, threshold: threshold)
            if candidateMatch.similarityScore > bestMatch.similarityScore {
                bestCandidate = candidate
                bestMatch = candidateMatch
            }
        }

        return (bestCandidate, bestMatch)
    }

    /// Matches all faces in a mobile selfie JPEG (testing horizontal mirror orientation if needed for front-camera symmetry).
    public func matchBestFaceInMobileJPEG(
        _ data: Data,
        against profile: EnrolledOwnerProfile,
        threshold: Double
    ) -> (analysis: FaceAnalysisResult, match: FaceVerificationMatch, detectedFacesCount: Int) {
        let (uprightAnalyses, uprightCG) = analyzeAllMobileFacesJPEG(data)
        var best = matchBestFace(analyses: uprightAnalyses, against: profile, threshold: threshold)
        var faceCount = uprightAnalyses.filter { $0.faceDetected }.count

        if !best.match.matched, let uprightCG {
            let mirroredCI = CIImage(cgImage: uprightCG).oriented(.upMirrored)
            if let mirroredCG = CIContext().createCGImage(mirroredCI, from: mirroredCI.extent) {
                let mirroredAnalyses = analyzeAll(cgImage: mirroredCG)
                let mirroredBest = matchBestFace(analyses: mirroredAnalyses, against: profile, threshold: threshold)
                faceCount = max(faceCount, mirroredAnalyses.filter { $0.faceDetected }.count)
                if mirroredBest.match.matched || mirroredBest.match.similarityScore > best.match.similarityScore {
                    best = mirroredBest
                }
            }
        }

        return (best.analysis, best.match, faceCount)
    }
}
