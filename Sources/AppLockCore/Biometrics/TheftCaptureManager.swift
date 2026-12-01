@preconcurrency import AVFoundation
import AppKit
import CoreImage
import CoreVideo
import Foundation

public enum TheftReason: String, Sendable {
    case wrongPassword = "wrong-password"
    case faceMismatch = "face-mismatch"
    case mobileFaceMismatch = "mobile-face-mismatch"
    case authFailed = "auth-failed"
}

/// Captures webcam intruder snapshots on failed unlock attempts and stores them in a `theft` folder.
public final class TheftCaptureManager: NSObject, @unchecked Sendable {
    private static let ciContext = CIContext()
    private let overrideDirectory: URL?

    public init(overrideDirectory: URL? = nil) {
        self.overrideDirectory = overrideDirectory
    }

    /// Resolves the `theft` folder location:
    /// - Uses `overrideDirectory` if injected (tests)
    /// - If running from inside the `App lock` workspace (`.../build/AppLock.app`), uses `<workspace>/theft`
    /// - If running from Desktop or another user-writable folder (not `/Applications`), uses `<parent>/theft` (e.g. `~/Desktop/theft`)
    /// - Otherwise falls back to `~/Desktop/theft`, then `~/Library/Application Support/AppLock/theft`
    public func resolveTheftDirectory(
        bundleURL: URL = Bundle.main.bundleURL,
        fallbackBaseDirectory: URL = VaultManager.defaultBaseDirectory()
    ) -> URL {
        if let overrideDirectory {
            return overrideDirectory
        }

        let fm = FileManager.default
        let parentDir = bundleURL.deletingLastPathComponent()

        let preferred: URL
        if bundleURL.pathExtension == "app" {
            if parentDir.lastPathComponent == "build" {
                preferred = parentDir.deletingLastPathComponent().appendingPathComponent("theft", isDirectory: true)
            } else if !parentDir.path.hasPrefix("/Applications") && !parentDir.path.hasPrefix("/System") {
                preferred = parentDir.appendingPathComponent("theft", isDirectory: true)
            } else {
                preferred = fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/theft", isDirectory: true)
            }
        } else {
            preferred = fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/theft", isDirectory: true)
        }

        if ensureWritableDirectory(preferred) {
            return preferred
        }

        let desktopFallback = fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/theft", isDirectory: true)
        if preferred != desktopFallback && ensureWritableDirectory(desktopFallback) {
            return desktopFallback
        }

        let appSupportFallback = fallbackBaseDirectory.appendingPathComponent("theft", isDirectory: true)
        _ = ensureWritableDirectory(appSupportFallback)
        return appSupportFallback
    }

    private func ensureWritableDirectory(_ url: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return fm.isWritableFile(atPath: url.path)
        } catch {
            return false
        }
    }

    /// Saves a JPEG photo from a `CVPixelBuffer` into the `theft` folder and returns its file URL.
    @discardableResult
    public func savePhoto(
        from pixelBuffer: CVPixelBuffer,
        appName: String,
        reason: TheftReason
    ) throws -> URL {
        let dir = resolveTheftDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let jpegData: Data
        if let cgImage = Self.ciContext.createCGImage(ciImage, from: ciImage.extent),
           let encoded = NSBitmapImageRep(cgImage: cgImage).representation(using: .jpeg, properties: [.compressionFactor: 0.88]) {
            jpegData = encoded
        } else if let encoded = Self.encodeBGRAJPEG(pixelBuffer: pixelBuffer) {
            jpegData = encoded
        } else {
            throw AppLockError.ioFailure("Failed to encode intruder photo as JPEG")
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = formatter.string(from: Date())
        let cleanApp = sanitizeFilename(appName)
        let shortID = UUID().uuidString.prefix(6)
        let filename = "theft_\(stamp)_\(cleanApp)_\(reason.rawValue)_\(shortID).jpg"
        let fileURL = dir.appendingPathComponent(filename)

        try jpegData.write(to: fileURL, options: [.atomic])
        return fileURL
    }

    /// Saves raw JPEG bytes (e.g., failed mobile selfie unlock attempt) directly into the `theft` folder.
    @discardableResult
    public func savePhoto(
        fromJPEGData jpegData: Data,
        appName: String,
        reason: TheftReason
    ) throws -> URL {
        let dir = resolveTheftDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = formatter.string(from: Date())
        let cleanApp = sanitizeFilename(appName)
        let shortID = UUID().uuidString.prefix(6)
        let filename = "theft_\(stamp)_\(cleanApp)_\(reason.rawValue)_\(shortID).jpg"
        let fileURL = dir.appendingPathComponent(filename)

        try jpegData.write(to: fileURL, options: [.atomic])
        return fileURL
    }

    /// Captures using an active frame buffer if present, or grabs a quick one-shot webcam frame if camera is idle.
    public func captureIntruderPhoto(
        latestPixelBuffer: CVPixelBuffer?,
        appName: String,
        reason: TheftReason
    ) async -> URL? {
        if let latestPixelBuffer {
            return try? savePhoto(from: latestPixelBuffer, appName: appName, reason: reason)
        }

        guard CameraManager.authorizationStatus() == .authorized,
              let device = CameraManager.availableCameraDevice()
        else {
            return nil
        }

        return await OneShotCameraGrabber.captureSingleFrame(device: device).flatMap { buffer in
            try? savePhoto(from: buffer, appName: appName, reason: reason)
        }
    }

    private static func encodeBGRAJPEG(pixelBuffer: CVPixelBuffer) -> Data? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ), let cgImg = ctx.makeImage() else {
            return nil
        }
        return NSBitmapImageRep(cgImage: cgImg).representation(using: .jpeg, properties: [.compressionFactor: 0.88])
    }

    private func sanitizeFilename(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "Unlock ", with: "")
            .replacingOccurrences(of: " is Locked", with: "")
            .replacingOccurrences(of: "[^A-Za-z0-9_-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? "App" : String(cleaned.prefix(32))
    }
}

private final class OneShotCameraGrabber: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.applock.theft.oneshot")
    private var continuation: CheckedContinuation<CVPixelBuffer?, Never>?
    private var completed = false
    private var framesSeen = 0
    private let lock = NSLock()

    static func captureSingleFrame(device: AVCaptureDevice) async -> CVPixelBuffer? {
        let grabber = OneShotCameraGrabber()
        return await grabber.run(device: device)
    }

    private func run(device: AVCaptureDevice) async -> CVPixelBuffer? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation

            do {
                session.beginConfiguration()
                session.sessionPreset = .hd1280x720
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else {
                    finish(with: nil)
                    return
                }
                session.addInput(input)

                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
                output.setSampleBufferDelegate(self, queue: queue)
                guard session.canAddOutput(output) else {
                    finish(with: nil)
                    return
                }
                session.addOutput(output)
                session.commitConfiguration()
                session.startRunning()

                queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.finish(with: nil)
                }
            } catch {
                finish(with: nil)
            }
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        framesSeen += 1
        // Skip first 2 dark/auto-exposure warm-up frames if possible
        if framesSeen < 3 { return }
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        finish(with: buffer)
    }

    private func finish(with buffer: CVPixelBuffer?) {
        let cont: CheckedContinuation<CVPixelBuffer?, Never>? = lock.withLock {
            guard !completed else { return nil }
            completed = true
            let c = continuation
            continuation = nil
            return c
        }
        guard let cont else { return }
        session.stopRunning()
        cont.resume(returning: buffer)
    }
}
