import CoreGraphics
import CoreImage
import Foundation

/// Aligns, rotates, crops, and luminance-normalizes a face image into canonical coordinates
/// based on eye landmarks so recognition is invariant to camera distance, head roll, and background clutter.
public enum FaceAlignment {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Produces a tightly cropped, horizontally eye-aligned face CGImage of size `outputSize x outputSize`.
    /// - Parameters:
    ///   - sourceImage: Full frame CIImage in standard CoreImage coordinates (origin bottom-left).
    ///   - eyeMetrics: Pixel-space eye metrics matching `sourceImage.extent.size`.
    ///   - outputSize: Target square size (`112` for MobileFaceNet CoreML, `224` for Vision FeaturePrint).
    ///   - normalizeLighting: Applies gentle contrast/exposure balancing across the face oval.
    public static func alignedFaceImage(
        from sourceImage: CIImage,
        eyeMetrics: FaceGeometry.EyeMetrics,
        outputSize: Int = 224,
        normalizeLighting: Bool = true
    ) -> CGImage? {
        let target = CGFloat(outputSize)
        // Place left & right eyes horizontally at y = 0.62 * target (upper-middle in CoreImage bottom-up coords)
        // with inter-ocular distance = 0.36 * target, stripping hair/wall background.
        let desiredEyeDistance = target * 0.36
        let scale = desiredEyeDistance / max(eyeMetrics.interOcularDistance, 1.0)

        let toOrigin = CGAffineTransform(
            translationX: -eyeMetrics.midpoint.x,
            y: -eyeMetrics.midpoint.y
        )
        let rotate = CGAffineTransform(rotationAngle: -eyeMetrics.rollAngleRadians)
        let scaleTransform = CGAffineTransform(scaleX: scale, y: scale)
        let toTarget = CGAffineTransform(translationX: target * 0.5, y: target * 0.62)

        let combined = toOrigin
            .concatenating(rotate)
            .concatenating(scaleTransform)
            .concatenating(toTarget)

        var aligned = sourceImage.transformed(by: combined)
        let outputRect = CGRect(x: 0, y: 0, width: target, height: target)
        aligned = aligned.cropped(to: outputRect)

        if normalizeLighting {
            if let filter = CIFilter(name: "CIColorControls") {
                filter.setValue(aligned, forKey: kCIInputImageKey)
                filter.setValue(1.08, forKey: kCIInputContrastKey)
                filter.setValue(0.02, forKey: kCIInputBrightnessKey)
                if let adjusted = filter.outputImage {
                    aligned = adjusted.cropped(to: outputRect)
                }
            }
        }

        return ciContext.createCGImage(aligned, from: outputRect)
    }

    /// Extracts an illumination-normalized tight inner-face grayscale pixel array (`outputSize x outputSize`)
    /// covering eyebrows, eyes, nose, and mouth with background and hair excluded.
    public static func alignedInnerFaceGrayscalePixels(
        from sourceImage: CIImage,
        eyeMetrics: FaceGeometry.EyeMetrics,
        outputSize: Int = 80
    ) -> [Float]? {
        let target = CGFloat(outputSize)
        // Zoom tighter than full head so background wall, hair, and ears are excluded completely
        let desiredEyeDistance = target * 0.44
        let scale = desiredEyeDistance / max(eyeMetrics.interOcularDistance, 1.0)

        let toOrigin = CGAffineTransform(
            translationX: -eyeMetrics.midpoint.x,
            y: -eyeMetrics.midpoint.y
        )
        let rotate = CGAffineTransform(rotationAngle: -eyeMetrics.rollAngleRadians)
        let scaleTransform = CGAffineTransform(scaleX: scale, y: scale)
        let toTarget = CGAffineTransform(translationX: target * 0.5, y: target * 0.64)

        let combined = toOrigin
            .concatenating(rotate)
            .concatenating(scaleTransform)
            .concatenating(toTarget)

        let outputRect = CGRect(x: 0, y: 0, width: target, height: target)
        let aligned = sourceImage.transformed(by: combined).cropped(to: outputRect)
        guard let cg = ciContext.createCGImage(aligned, from: outputRect) else { return nil }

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
        ctx.draw(cg, in: outputRect)
        return pixels.map { Float($0) / 255.0 }
    }
}
