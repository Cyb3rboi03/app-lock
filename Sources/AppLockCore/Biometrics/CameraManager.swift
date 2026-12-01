@preconcurrency import AVFoundation
import CoreImage
import Foundation

/// Captures live webcam frames on macOS and streams them safely without backpressure build-up.
public final class CameraManager: NSObject, @unchecked Sendable {
    public let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.applock.camera.session")
    private let videoOutputQueue = DispatchQueue(label: "com.applock.camera.frames", qos: .userInteractive)
    private let videoOutput = AVCaptureVideoDataOutput()

    private let stateLock = NSLock()
    private var isProcessingFrame = false
    private var frameHandler: ((CVPixelBuffer) -> Void)?
    private var latestBuffer: CVPixelBuffer?
    private var isConfigured = false

    public func latestPixelBufferSnapshot() -> CVPixelBuffer? {
        stateLock.withLock { latestBuffer }
    }

    public override init() {
        super.init()
    }

    public static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .video)
    }

    public static func requestCameraPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    public static func availableCameraDevice() -> AVCaptureDevice? {
        if let builtIn = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified) {
            return builtIn
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices.first ?? AVCaptureDevice.default(for: .video)
    }

    /// Returns `true` when at least one built-in or external camera device is connected.
    public static func hasAvailableCamera() -> Bool {
        availableCameraDevice() != nil
    }

    public func start(onFrame: @escaping (CVPixelBuffer) -> Void) throws {
        guard Self.authorizationStatus() == .authorized else {
            throw AppLockError.cameraPermissionDenied
        }
        guard let device = Self.availableCameraDevice() else {
            throw AppLockError.cameraUnavailable
        }

        stateLock.withLock {
            frameHandler = onFrame
        }

        var configError: Error?
        sessionQueue.sync {
            do {
                if !self.isConfigured {
                    self.captureSession.beginConfiguration()
                    self.captureSession.sessionPreset = .hd1280x720

                    for existing in self.captureSession.inputs {
                        self.captureSession.removeInput(existing)
                    }
                    let input = try AVCaptureDeviceInput(device: device)
                    guard self.captureSession.canAddInput(input) else {
                        throw AppLockError.cameraUnavailable
                    }
                    self.captureSession.addInput(input)

                    self.videoOutput.alwaysDiscardsLateVideoFrames = true
                    self.videoOutput.videoSettings = [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                    ]
                    self.videoOutput.setSampleBufferDelegate(self, queue: self.videoOutputQueue)
                    if self.captureSession.canAddOutput(self.videoOutput) {
                        self.captureSession.addOutput(self.videoOutput)
                    }
                    self.captureSession.commitConfiguration()
                    self.isConfigured = true
                }
                if !self.captureSession.isRunning {
                    self.captureSession.startRunning()
                }
            } catch {
                configError = error
            }
        }
        if let configError {
            throw configError
        }
    }

    public func stop() {
        stateLock.withLock {
            frameHandler = nil
            latestBuffer = nil
        }
        sessionQueue.async {
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
        }
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        stateLock.withLock {
            latestBuffer = pixelBuffer
        }
        let handler: ((CVPixelBuffer) -> Void)? = stateLock.withLock {
            guard !isProcessingFrame, let h = frameHandler else { return nil }
            isProcessingFrame = true
            return h
        }
        guard let handler else { return }
        defer {
            stateLock.withLock { isProcessingFrame = false }
        }
        handler(pixelBuffer)
    }
}

/// Evaluates whether biometric face recognition is mandatory or optional based on computer camera hardware.
public struct CameraRequirementPolicy: Sendable, Equatable {
    public let cameraDetected: Bool
    public let enrolledFaceCount: Int
    public let isFaceEnrollmentMandatory: Bool
    public let isFaceEnrollmentRequiredNow: Bool
    public let isFaceVerificationActive: Bool
    public let isPasswordUnlockForced: Bool
    public let shouldUseSilentBackgroundOnly: Bool

    public static func evaluate(
        cameraDetected: Bool,
        enrolledFaceCount: Int,
        allowFaceSetting: Bool = true,
        silentBackgroundOnlySetting: Bool
    ) -> CameraRequirementPolicy {
        let hasProfile = enrolledFaceCount > 0
        // When a camera is present on the computer, Face Recognition is mandatory.
        let effectiveAllowFace = cameraDetected ? true : allowFaceSetting
        let verificationActive = cameraDetected && hasProfile && effectiveAllowFace
        let passwordForced = !cameraDetected || !hasProfile || !effectiveAllowFace
        let silentOnly = verificationActive && silentBackgroundOnlySetting
        return CameraRequirementPolicy(
            cameraDetected: cameraDetected,
            enrolledFaceCount: enrolledFaceCount,
            isFaceEnrollmentMandatory: cameraDetected,
            isFaceEnrollmentRequiredNow: cameraDetected && !hasProfile,
            isFaceVerificationActive: verificationActive,
            isPasswordUnlockForced: passwordForced,
            shouldUseSilentBackgroundOnly: silentOnly
        )
    }
}
