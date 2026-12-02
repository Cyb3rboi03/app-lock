import CoreGraphics
import CoreImage
import CoreVideo
import Foundation

/// Aligns, rotates, crops, masks, and luminance-normalizes a face image into canonical coordinates
/// based on eye landmarks so recognition focuses exclusively on **Eyes, Nose, Ears, and Mouth**.
public enum FaceAlignment {
    private static let ciContext = CIContext()
    private static let softwareContext = CIContext(options: [.useSoftwareRenderer: true])

    private static func resolveSourceCGImage(from sourceImage: CIImage) -> CGImage? {
        if let cg = sourceImage.cgImage {
            return cg
        }
        if let pb = sourceImage.pixelBuffer, let cg = makeCGImage(from: pb) {
            return cg
        }
        return ciContext.createCGImage(sourceImage, from: sourceImage.extent)
            ?? softwareContext.createCGImage(sourceImage, from: sourceImage.extent)
    }

    private static func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard format == kCVPixelFormatType_32BGRA || format == kCVPixelFormatType_32ARGB else {
            return nil
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bitmapInfo: CGBitmapInfo = format == kCVPixelFormatType_32BGRA
            ? CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            : CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }
        return ctx.makeImage()
    }

    /// Renders `sourceImage` warped by `transform` into an `outputSize x outputSize` CGImage using pure CoreGraphics
    /// (with CoreImage optional lighting polish), ensuring reliable execution even without Metal shaders.
    private static func warpAndMaskImage(
        from sourceImage: CIImage,
        outputSize: Int,
        desiredEyeDistance: CGFloat,
        transform: CGAffineTransform,
        landmarks: FaceLandmarkPoints?,
        centerYRatio: CGFloat,
        normalizeLighting: Bool,
        maskNonTargetRegions: Bool
    ) -> CGImage? {
        guard let baseCG = resolveSourceCGImage(from: sourceImage) else { return nil }
        let target = CGFloat(outputSize)
        let rect = CGRect(x: 0, y: 0, width: target, height: target)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outputSize,
            height: outputSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.setFillColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)
        ctx.fill(rect)

        if maskNonTargetRegions {
            let regions = featureEllipses(
                targetSize: target,
                eyeDistance: desiredEyeDistance,
                eyeMidpoint: CGPoint(x: target * 0.5, y: target * centerYRatio),
                transform: transform,
                landmarks: landmarks
            )
            let maskPath = CGMutablePath()
            for ellipse in regions {
                let clamped = ellipse.intersection(rect)
                if !clamped.isNull && clamped.width > 1 && clamped.height > 1 {
                    maskPath.addEllipse(in: clamped)
                }
            }
            ctx.addPath(maskPath)
            ctx.clip()
        }

        ctx.concatenate(transform)
        let srcRect = CGRect(x: 0, y: 0, width: CGFloat(baseCG.width), height: CGFloat(baseCG.height))
        ctx.draw(baseCG, in: srcRect)

        guard let warpedCG = ctx.makeImage() else { return nil }
        if normalizeLighting,
           let filter = CIFilter(name: "CIColorControls") {
            let ci = CIImage(cgImage: warpedCG)
            filter.setValue(ci, forKey: kCIInputImageKey)
            filter.setValue(1.08, forKey: kCIInputContrastKey)
            filter.setValue(0.02, forKey: kCIInputBrightnessKey)
            if let adjusted = filter.outputImage,
               let polished = ciContext.createCGImage(adjusted.cropped(to: rect), from: rect) {
                if !maskNonTargetRegions { return polished }
                return maskImageToTargetFeatures(
                    polished,
                    outputSize: outputSize,
                    desiredEyeDistance: desiredEyeDistance,
                    transform: transform,
                    landmarks: landmarks
                )
            }
        }
        return warpedCG
    }

    /// Produces a tightly cropped, horizontally eye-aligned face CGImage of size `outputSize x outputSize`.
    /// When `maskNonTargetRegions` is enabled, everything outside **Eyes, Nose, Ears, and Mouth** is masked
    /// to neutral mid-gray so hair, clothes, forehead, and background are ignored.
    public static func alignedFaceImage(
        from sourceImage: CIImage,
        eyeMetrics: FaceGeometry.EyeMetrics,
        landmarks: FaceLandmarkPoints? = nil,
        outputSize: Int = 224,
        normalizeLighting: Bool = true,
        maskNonTargetRegions: Bool = true
    ) -> CGImage? {
        let target = CGFloat(outputSize)
        // Use 0.30 * target eye separation when ear flanks are included so left & right ears fit cleanly inside [0, target].
        let desiredEyeDistance = maskNonTargetRegions ? (target * 0.30) : (target * 0.36)
        let centerYRatio: CGFloat = maskNonTargetRegions ? 0.59 : 0.62
        let transform = alignmentTransform(
            eyeMetrics: eyeMetrics,
            targetSize: target,
            desiredEyeDistance: desiredEyeDistance,
            eyeMidpointYRatio: centerYRatio
        )

        return warpAndMaskImage(
            from: sourceImage,
            outputSize: outputSize,
            desiredEyeDistance: desiredEyeDistance,
            transform: transform,
            landmarks: landmarks,
            centerYRatio: centerYRatio,
            normalizeLighting: normalizeLighting,
            maskNonTargetRegions: maskNonTargetRegions
        )
    }

    /// Extracts an illumination-normalized tight facial-feature grayscale pixel array (`outputSize x outputSize`)
    /// keeping ONLY Eyes, Nose, Ears, and Mouth pixels active and setting all other areas (hair, forehead, background) to neutral 0.5.
    public static func alignedInnerFaceGrayscalePixels(
        from sourceImage: CIImage,
        eyeMetrics: FaceGeometry.EyeMetrics,
        landmarks: FaceLandmarkPoints? = nil,
        outputSize: Int = 96
    ) -> [Float]? {
        let target = CGFloat(outputSize)
        let desiredEyeDistance = target * 0.30
        let transform = alignmentTransform(
            eyeMetrics: eyeMetrics,
            targetSize: target,
            desiredEyeDistance: desiredEyeDistance,
            eyeMidpointYRatio: 0.59
        )

        let outputRect = CGRect(x: 0, y: 0, width: target, height: target)
        guard let maskedCG = warpAndMaskImage(
            from: sourceImage,
            outputSize: outputSize,
            desiredEyeDistance: desiredEyeDistance,
            transform: transform,
            landmarks: landmarks,
            centerYRatio: 0.59,
            normalizeLighting: false,
            maskNonTargetRegions: true
        ) else {
            return nil
        }

        var pixels = [UInt8](repeating: 0, count: outputSize * outputSize)
        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: outputSize,
            height: outputSize,
            bitsPerComponent: 8,
            bytesPerRow: outputSize,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(maskedCG, in: outputRect)
        return pixels.map { Float($0) / 255.0 }
    }

    private static func alignmentTransform(
        eyeMetrics: FaceGeometry.EyeMetrics,
        targetSize: CGFloat,
        desiredEyeDistance: CGFloat,
        eyeMidpointYRatio: CGFloat
    ) -> CGAffineTransform {
        let scale = desiredEyeDistance / max(eyeMetrics.interOcularDistance, 1.0)
        let toOrigin = CGAffineTransform(translationX: -eyeMetrics.midpoint.x, y: -eyeMetrics.midpoint.y)
        let rotate = CGAffineTransform(rotationAngle: -eyeMetrics.rollAngleRadians)
        let scaleTransform = CGAffineTransform(scaleX: scale, y: scale)
        let toTarget = CGAffineTransform(translationX: targetSize * 0.5, y: targetSize * eyeMidpointYRatio)
        return toOrigin
            .concatenating(rotate)
            .concatenating(scaleTransform)
            .concatenating(toTarget)
    }

    /// Clips an aligned image exclusively to Left Eye, Right Eye, Nose, Mouth, Left Ear, and Right Ear regions,
    /// filling hair, forehead, neck, clothing, and background with neutral mid-gray (0.5).
    private static func maskImageToTargetFeatures(
        _ cgImage: CGImage,
        outputSize: Int,
        desiredEyeDistance: CGFloat,
        transform: CGAffineTransform,
        landmarks: FaceLandmarkPoints?
    ) -> CGImage? {
        let target = CGFloat(outputSize)
        let rect = CGRect(x: 0, y: 0, width: target, height: target)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outputSize,
            height: outputSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return cgImage
        }

        // Fill exterior regions with zero-contrast neutral gray so excluded areas carry zero signal
        ctx.setFillColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)
        ctx.fill(rect)

        let regions = featureEllipses(
            targetSize: target,
            eyeDistance: desiredEyeDistance,
            eyeMidpoint: CGPoint(x: target * 0.5, y: target * 0.59),
            transform: transform,
            landmarks: landmarks
        )
        let maskPath = CGMutablePath()
        for ellipse in regions {
            let clamped = ellipse.intersection(rect)
            if !clamped.isNull && clamped.width > 1 && clamped.height > 1 {
                maskPath.addEllipse(in: clamped)
            }
        }
        ctx.addPath(maskPath)
        ctx.clip()
        ctx.draw(cgImage, in: rect)
        return ctx.makeImage() ?? cgImage
    }

    private static func featureEllipses(
        targetSize: CGFloat,
        eyeDistance d: CGFloat,
        eyeMidpoint mid: CGPoint,
        transform: CGAffineTransform,
        landmarks: FaceLandmarkPoints?
    ) -> [CGRect] {
        func mappedBounds(of points: [CGPoint], padX: CGFloat, padY: CGFloat, fallback: CGRect) -> CGRect {
            guard !points.isEmpty else { return fallback }
            let mapped = points.map { $0.applying(transform) }
            let xs = mapped.map(\.x)
            let ys = mapped.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
                return fallback
            }
            return CGRect(
                x: minX - padX,
                y: minY - padY,
                width: max((maxX - minX) + padX * 2, padX * 2),
                height: max((maxY - minY) + padY * 2, padY * 2)
            )
        }

        let defaultLeftEye = CGRect(x: mid.x - 0.78 * d, y: mid.y - 0.19 * d, width: 0.56 * d, height: 0.38 * d)
        let defaultRightEye = CGRect(x: mid.x + 0.22 * d, y: mid.y - 0.19 * d, width: 0.56 * d, height: 0.38 * d)
        let defaultNose = CGRect(x: mid.x - 0.34 * d, y: mid.y - 0.72 * d, width: 0.68 * d, height: 0.80 * d)
        let defaultMouth = CGRect(x: mid.x - 0.48 * d, y: mid.y - 1.24 * d, width: 0.96 * d, height: 0.48 * d)
        var leftEar = CGRect(x: mid.x - 1.46 * d, y: mid.y - 0.68 * d, width: 0.48 * d, height: 0.92 * d)
        var rightEar = CGRect(x: mid.x + 0.98 * d, y: mid.y - 0.68 * d, width: 0.48 * d, height: 0.92 * d)

        guard let lm = landmarks else {
            return [defaultLeftEye, defaultRightEye, defaultNose, defaultMouth, leftEar, rightEar]
        }

        let leftEyeRect = mappedBounds(of: lm.leftEye, padX: 0.16 * d, padY: 0.14 * d, fallback: defaultLeftEye)
        let rightEyeRect = mappedBounds(of: lm.rightEye, padX: 0.16 * d, padY: 0.14 * d, fallback: defaultRightEye)
        let noseRect = mappedBounds(of: lm.nose + lm.noseCrest, padX: 0.18 * d, padY: 0.12 * d, fallback: defaultNose)
        let mouthRect = mappedBounds(of: lm.outerLips, padX: 0.15 * d, padY: 0.12 * d, fallback: defaultMouth)

        // Anchor lateral Left & Right Ear regions just outside upper lateral face contour
        let mappedContour = lm.faceContour.map { $0.applying(transform) }
        if let minContourX = mappedContour.filter({ $0.y >= mid.y - 0.75 * d }).map(\.x).min() {
            leftEar = CGRect(
                x: max(0, minContourX - 0.38 * d),
                y: mid.y - 0.68 * d,
                width: 0.48 * d,
                height: 0.92 * d
            )
        }
        if let maxContourX = mappedContour.filter({ $0.y >= mid.y - 0.75 * d }).map(\.x).max() {
            rightEar = CGRect(
                x: min(targetSize - 0.48 * d, maxContourX - 0.10 * d),
                y: mid.y - 0.68 * d,
                width: 0.48 * d,
                height: 0.92 * d
            )
        }

        return [leftEyeRect, rightEyeRect, noseRect, mouthRect, leftEar, rightEar]
    }
}
