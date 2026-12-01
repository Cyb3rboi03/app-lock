import AppKit
import AppLockCore
import CryptoKit
import SwiftUI

public struct UnlockPromptView: View {
    @EnvironmentObject private var appState: AppState
    public let request: UnlockSessionRequest

    @State private var cameraManager = CameraManager()
    @State private var livenessTracker = LivenessTracker()
    @State private var cameraReady = false
    @State private var cameraError: String?

    @State private var latestAnalysis: FaceAnalysisResult = .noFace
    @State private var currentScore: Double = 0
    @State private var consecutiveMatchFrames: Int = 0
    @State private var mismatchFrames: Int = 0
    @State private var livenessStatusText: String = "Scanning your face..."
    @State private var livenessPassed: Bool = false
    @State private var didCompleteUnlock = false
    @State private var rejectedLogged = false
    @State private var lastTheftPhotoAt: Date?

    @State private var appLockPassword = ""
    @State private var showHiddenRecovery = false
    @State private var authError: String?

    private var settings: VaultSettings {
        appState.manifest?.settings ?? VaultSettings()
    }

    public init(request: UnlockSessionRequest) {
        self.request = request
    }

    public var body: some View {
        VStack(spacing: 14) {
            // Mobile-style Locked App Header
            HStack(spacing: 14) {
                appIconView
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.title)
                        .font(.title3.weight(.semibold))
                    Text(request.subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Label("Protected by AppLock • Mac \(appState.hardwareUUIDShort)", systemImage: "lock.shield.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // 1. Live Facial Recognition Viewfinder
            if settings.allowFaceUnlock {
                ZStack {
                    if cameraReady {
                        CameraPreviewView(session: cameraManager.captureSession)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        FaceBoundingOverlay(
                            normalizedBox: latestAnalysis.boundingBoxNormalized,
                            isMatchConfirmed: consecutiveMatchFrames >= 3 && livenessPassed,
                            livenessConfirmed: livenessPassed
                        )
                    } else {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.black.opacity(0.88))
                            .overlay {
                                VStack(spacing: 8) {
                                    Image(systemName: "faceid")
                                        .font(.largeTitle)
                                        .foregroundStyle(.secondary)
                                    Text(cameraError ?? "Starting camera for Face Recognition...")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal, 24)
                                }
                            }
                    }
                }
                .frame(height: 225)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(livenessPassed ? Color.cyan.opacity(0.85) : Color.white.opacity(0.15), lineWidth: 1.5)
                )

                VStack(spacing: 6) {
                    HStack {
                        Label(livenessStatusText, systemImage: livenessPassed ? "checkmark.circle.fill" : "faceid")
                            .foregroundStyle(livenessPassed ? .green : .primary)
                            .font(.callout.weight(.medium))
                        Spacer()
                        Text("Match \(Int(currentScore * 100))%")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(currentScore >= settings.matchThreshold ? .green : .secondary)
                    }
                    ProgressView(value: min(1.0, max(0.0, currentScore)))
                        .tint(currentScore >= settings.matchThreshold && livenessPassed ? .green : .blue)
                }
            }

            Divider()

            // 2. Password / PIN Entry (always directly available just like mobile AppLock)
            if settings.allowPasswordUnlock || showHiddenRecovery {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .foregroundStyle(.secondary)
                    SecureField("Enter App Lock Password or PIN", text: $appLockPassword)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { verifyPassword() }
                    Button("Unlock") {
                        verifyPassword()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(appLockPassword.isEmpty)
                }
            }

            if let authError {
                Text(authError)
                    .foregroundStyle(.red)
                    .font(.caption)
            }

            // 3. Cancel Footer
            HStack(spacing: 10) {
                if !settings.allowPasswordUnlock {
                    Button(showHiddenRecovery ? "Hide Password" : "Use Recovery Password") {
                        showHiddenRecovery.toggle()
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                Button("Cancel") {
                    cameraManager.stop()
                    appState.cancelActiveUnlockPrompt()
                }
            }
        }
        .padding(22)
        .frame(width: 490)
        .onAppear {
            if settings.allowFaceUnlock {
                startLiveFaceVerification()
            }
        }
        .onDisappear {
            cameraManager.stop()
        }
    }

    @ViewBuilder
    private var appIconView: some View {
        if let iconPath = request.iconPath, let img = NSImage(contentsOfFile: iconPath) {
            Image(nsImage: img)
                .resizable()
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 38))
                .foregroundStyle(.blue)
                .frame(width: 52, height: 52)
        }
    }

    private func startLiveFaceVerification() {
        livenessTracker.reset()
        consecutiveMatchFrames = 0
        didCompleteUnlock = false

        Task {
            let granted = await CameraManager.requestCameraPermission()
            guard granted else {
                await MainActor.run {
                    cameraError = "Camera access denied. Use your App Lock Password below."
                }
                return
            }

            let masterKey: SymmetricKey
            let enrolledProfile: EnrolledOwnerProfile
            do {
                masterKey = try appState.vaultManager.unwrapMasterKeyForThisLaptop()
                enrolledProfile = try appState.vaultManager.loadEnrolledProfile(masterKey: masterKey)
            } catch {
                await MainActor.run {
                    authError = error.localizedDescription
                }
                return
            }

            do {
                try cameraManager.start { buffer in
                    let analyses = appState.faceEngine.analyzeAll(pixelBuffer: buffer)
                    let best = appState.faceEngine.matchBestFace(
                        analyses: analyses,
                        against: enrolledProfile,
                        threshold: settings.matchThreshold
                    )
                    let analysis = best.analysis
                    let match = best.match

                    let liveness: LivenessTracker.Status?
                    if let eye = analysis.eyeMetrics, let box = analysis.boundingBoxNormalized {
                        liveness = livenessTracker.record(
                            ear: eye.averageEAR,
                            yawRadians: analysis.yawRadians,
                            faceCenterNormalized: CGPoint(x: box.midX, y: box.midY),
                            requireBlink: settings.requireBlinkLiveness
                        )
                    } else {
                        liveness = nil
                    }

                    DispatchQueue.main.async {
                        guard !self.didCompleteUnlock else { return }
                        self.latestAnalysis = analysis
                        self.currentScore = match.similarityScore

                        if let liveness {
                            self.livenessPassed = liveness.isLive
                            if !analysis.faceDetected {
                                self.livenessStatusText = analysis.statusHint
                            } else if !liveness.isLive {
                                self.livenessStatusText = liveness.promptHint
                            } else if match.matched {
                                self.livenessStatusText = "Owner verified (\(match.bestPoseLabel ?? "Face"))"
                            } else {
                                self.livenessStatusText = "Face does not match owner"
                            }

                            if match.matched {
                                self.consecutiveMatchFrames += 1
                                self.mismatchFrames = 0
                            } else {
                                self.consecutiveMatchFrames = 0
                                if analysis.geometricDescriptor != nil {
                                    self.mismatchFrames += 1
                                }
                                let cooldownElapsed = self.lastTheftPhotoAt.map { Date().timeIntervalSince($0) >= 8.0 } ?? true
                                if self.mismatchFrames >= 18 && cooldownElapsed {
                                    self.lastTheftPhotoAt = Date()
                                    self.mismatchFrames = 0
                                    self.appState.recordIntruderPhoto(
                                        pixelBuffer: buffer,
                                        appName: self.request.title,
                                        reason: .faceMismatch
                                    )
                                }
                                if !self.rejectedLogged && liveness.frameCount > 15 && match.similarityScore > 0.1 {
                                    self.rejectedLogged = true
                                    self.appState.recordRejectedFaceAttempt(
                                        appName: self.request.title,
                                        score: match.similarityScore
                                    )
                                }
                            }

                            if self.consecutiveMatchFrames >= 3 && liveness.isLive {
                                self.didCompleteUnlock = true
                                self.cameraManager.stop()
                                self.appState.completeUnlockVerification(
                                    request: self.request,
                                    masterKey: masterKey,
                                    method: .appUnlockedFace
                                )
                            }
                        } else {
                            self.livenessStatusText = analysis.statusHint
                            self.consecutiveMatchFrames = 0
                        }
                    }
                }
                await MainActor.run {
                    cameraReady = true
                    cameraError = nil
                }
            } catch {
                await MainActor.run {
                    cameraError = error.localizedDescription
                }
            }
        }
    }

    private func verifyPassword() {
        authError = nil
        do {
            let masterKey = try appState.vaultManager.unwrapMasterKeyWithRecoveryPassphrase(
                appLockPassword,
                rebindDeviceSlot: true
            )
            didCompleteUnlock = true
            cameraManager.stop()
            appState.completeUnlockVerification(
                request: request,
                masterKey: masterKey,
                method: .appUnlockedPassphrase
            )
        } catch {
            authError = "Incorrect App Lock password or PIN."
            appState.recordIntruderPhoto(
                pixelBuffer: cameraManager.latestPixelBufferSnapshot(),
                appName: request.title,
                reason: .wrongPassword
            )
        }
    }
}
