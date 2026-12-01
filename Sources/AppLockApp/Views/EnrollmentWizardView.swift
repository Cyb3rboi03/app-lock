import AppLockCore
import AVFoundation
import SwiftUI

public struct EnrollmentWizardView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    private enum WizardStep: Int {
        case securitySetup = 0
        case faceCapture = 1
    }

    private let posePrompts = [
        ("Front Neutral", "Look straight at the camera"),
        ("Slight Left", "Turn your face slightly to the left"),
        ("Slight Right", "Turn your face slightly to the right"),
        ("Natural Smile", "Look forward with a slight smile"),
        ("Final Check", "Hold steady in good lighting")
    ]

    @State private var step: WizardStep = .securitySetup
    @State private var ownerName: String = NSFullUserName().isEmpty ? NSUserName() : NSFullUserName()
    @State private var appLockPassword: String = ""
    @State private var confirmPassword: String = ""
    @State private var unlockPolicy: UnlockPolicy = .faceOrLaptopFallback
    @State private var defaultLockMode: LockMode = .instantGuard
    @State private var allowPasswordUnlock: Bool = true
    @State private var requireBlinkLiveness: Bool = true

    @State private var cameraManager = CameraManager()
    @State private var cameraDetected: Bool = CameraManager.hasAvailableCamera()
    @State private var capturedTemplates: [EnrolledFaceTemplate] = []
    @State private var latestAnalysis: FaceAnalysisResult = .noFace
    @State private var cameraReady = false
    @State private var cameraError: String?
    @State private var formError: String?

    private let isReenrollment: Bool

    public init(isReenrollment: Bool = false) {
        self.isReenrollment = isReenrollment
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch step {
                case .securitySetup:
                    securitySetupView
                case .faceCapture:
                    faceCaptureView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 660, height: 590)
        .onAppear {
            cameraDetected = CameraManager.hasAvailableCamera()
            if !cameraDetected {
                allowPasswordUnlock = true
            }
            if let existing = appState.manifest {
                ownerName = existing.profile?.ownerName ?? ownerName
                unlockPolicy = existing.settings.unlockPolicy
                defaultLockMode = existing.settings.defaultLockMode
                allowPasswordUnlock = cameraDetected ? existing.settings.allowPasswordUnlock : true
                requireBlinkLiveness = existing.settings.requireBlinkLiveness
                if isReenrollment {
                    step = .faceCapture
                }
            }
        }
        .onChange(of: step) { _, newValue in
            cameraDetected = CameraManager.hasAvailableCamera()
            if newValue == .faceCapture && cameraDetected {
                startCamera()
            } else {
                cameraManager.stop()
                cameraReady = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            refreshCameraState()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            refreshCameraState()
        }
        .onDisappear {
            cameraManager.stop()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "faceid")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text(isReenrollment ? "Re-Enroll Owner Face" : "Set Up AppLock")
                    .font(.title3.weight(.semibold))
                Text(headerSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(18)
    }

    private var securitySetupView: some View {
        Form {
            Section("Camera Auto-Detection") {
                if cameraDetected {
                    Label("Camera Detected — Face Recognition Mandatory", systemImage: "checkmark.shield.fill")
                        .foregroundStyle(.green)
                    Text("A camera was detected on this computer, so scanning \(posePrompts.count) owner face angles in the next step is required.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Label("No Camera Detected — Face Recognition Optional", systemImage: "video.slash.fill")
                        .foregroundStyle(.orange)
                    Text("No camera facility was found on this computer. Face enrollment is optional — you can finish setup using Password / PIN mode. If you connect a webcam later, AppLock will automatically detect it and ask to enroll your face.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Owner") {
                TextField("Owner Name", text: $ownerName)
            }

            if !isReenrollment {
                Section("App Lock Password / PIN") {
                    SecureField("Password or PIN (min 4 characters)", text: $appLockPassword)
                    SecureField("Confirm Password or PIN", text: $confirmPassword)
                    Text("Used directly on the Lock Screen whenever you choose Password unlock (also acts as your vault recovery key).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Unlock Biometrics & Lock Mode") {
                Toggle("Show Password / PIN input on lock screen", isOn: cameraDetected ? $allowPasswordUnlock : .constant(true))
                    .disabled(!cameraDetected)
                if !cameraDetected {
                    Text("Always enabled when no camera is connected.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Toggle("Require blink / head-turn liveness (blocks photo spoofs)", isOn: $requireBlinkLiveness)
                Picker("Default Lock Behavior", selection: $defaultLockMode) {
                    ForEach(LockMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Text(defaultLockMode.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let formError {
                Text(formError)
                    .foregroundStyle(.red)
                    .font(.callout)
            }
        }
        .formStyle(.grouped)
        .padding(.horizontal, 12)
    }

    private var faceCaptureView: some View {
        VStack(spacing: 14) {
            HStack(spacing: 18) {
                ZStack {
                    if cameraReady {
                        CameraPreviewView(session: cameraManager.captureSession)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        FaceBoundingOverlay(
                            normalizedBox: latestAnalysis.boundingBoxNormalized,
                            isMatchConfirmed: capturedTemplates.count >= posePrompts.count,
                            livenessConfirmed: latestAnalysis.geometricDescriptor != nil
                        )
                    } else {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.black.opacity(0.85))
                            .overlay {
                                VStack(spacing: 8) {
                                    Image(systemName: "video.slash")
                                        .font(.title)
                                        .foregroundStyle(.secondary)
                                    Text(cameraDetected
                                         ? (cameraError ?? "Starting camera...")
                                         : (isReenrollment
                                            ? "No camera detected. Connect a camera to enroll your owner face."
                                            : "No camera detected — Face Recognition is optional. Click 'Finish Without Face' below or connect a webcam."))
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal)
                                }
                            }
                    }
                }
                .frame(width: 340, height: 255)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.15), lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 10) {
                    Text("Engine: \(appState.faceEngine.activeEngineDescription)")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if capturedTemplates.count < posePrompts.count {
                        let currentPose = posePrompts[capturedTemplates.count]
                        Text("Sample \(capturedTemplates.count + 1) of \(posePrompts.count): \(currentPose.0)")
                            .font(.headline)
                        Text(currentPose.1)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Label("All 5 face angles captured!", systemImage: "checkmark.seal.fill")
                            .font(.headline)
                            .foregroundStyle(.green)
                    }

                    Divider()

                    HStack(spacing: 6) {
                        Circle()
                            .fill(latestAnalysis.geometricDescriptor != nil ? .green : .orange)
                            .frame(width: 8, height: 8)
                        Text(latestAnalysis.statusHint)
                            .font(.caption)
                    }

                    Text("Quality: \(Int(latestAnalysis.qualityScore * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    ProgressView(value: Double(capturedTemplates.count), total: Double(posePrompts.count))

                    HStack {
                        Button("Capture Angle") {
                            captureCurrentFaceSample()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(
                            !cameraDetected
                            || !cameraReady
                            || (latestAnalysis.visionFeaturePrint == nil && latestAnalysis.coreMLEmbedding == nil)
                            || latestAnalysis.geometricDescriptor == nil
                            || capturedTemplates.count >= posePrompts.count
                        )

                        if !capturedTemplates.isEmpty {
                            Button("Reset") {
                                capturedTemplates.removeAll()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)

            HStack(spacing: 8) {
                ForEach(0..<posePrompts.count, id: \.self) { idx in
                    let done = idx < capturedTemplates.count
                    VStack(spacing: 4) {
                        Image(systemName: done ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(done ? .green : .secondary)
                        Text(posePrompts[idx].0)
                            .font(.caption2)
                            .foregroundStyle(done ? .primary : .secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(done ? Color.green.opacity(0.12) : Color.secondary.opacity(0.08))
                    )
                }
            }
            .padding(.horizontal, 20)

            if let formError {
                Text(formError)
                    .foregroundStyle(.red)
                    .font(.caption)
            }
            Spacer()
        }
    }

    private var headerSubtitle: String {
        if step == .securitySetup {
            return cameraDetected
                ? "Step 1 of 2: Set App Lock Password/PIN & Biometric options (Camera detected — face scan mandatory)"
                : "Step 1 of 2: Set App Lock Password/PIN (No camera detected — face scan optional)"
        }
        return cameraDetected
            ? "Step 2 of 2: Scan \(posePrompts.count) face angles for mandatory biometric unlock"
            : "Step 2 of 2 (Optional): Connect a camera to scan face angles, or finish in Password mode"
    }

    private var footer: some View {
        HStack {
            if step == .faceCapture && !isReenrollment {
                Button("Back") {
                    step = .securitySetup
                }
            }
            Button("Cancel") {
                cameraManager.stop()
                dismiss()
            }
            Spacer()
            if step == .securitySetup {
                if cameraDetected || isReenrollment {
                    Button("Continue to Face Scan") {
                        if validateStepOne() {
                            step = .faceCapture
                        }
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Connect Camera / Scan Face (Optional)") {
                        if validateStepOne() {
                            step = .faceCapture
                        }
                    }
                    .buttonStyle(.bordered)
                    Button("Finish Setup (Password Only)") {
                        if validateStepOne() {
                            finishEnrollment(allowEmptyWhenNoCamera: true)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if !cameraDetected && !isReenrollment {
                Button("Finish Without Face") {
                    finishEnrollment(allowEmptyWhenNoCamera: true)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button(isReenrollment ? "Save Face Profile" : "Finish Setup") {
                    finishEnrollment(allowEmptyWhenNoCamera: false)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!cameraDetected || capturedTemplates.count < posePrompts.count)
            }
        }
        .padding(16)
    }

    private func refreshCameraState() {
        let detected = CameraManager.hasAvailableCamera()
        cameraDetected = detected
        if !detected {
            allowPasswordUnlock = true
            cameraManager.stop()
            cameraReady = false
        } else if step == .faceCapture && !cameraReady {
            startCamera()
        }
    }

    @discardableResult
    private func validateStepOne() -> Bool {
        formError = nil
        guard !ownerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            formError = "Enter an owner name."
            return false
        }
        if !isReenrollment {
            guard appLockPassword.count >= 4 else {
                formError = "Password / PIN must be at least 4 characters."
                return false
            }
            guard appLockPassword == confirmPassword else {
                formError = "Passwords do not match."
                return false
            }
        }
        return true
    }

    private func startCamera() {
        guard CameraManager.hasAvailableCamera() else {
            cameraDetected = false
            cameraReady = false
            cameraError = "No camera detected on this computer."
            return
        }
        cameraDetected = true
        Task {
            let granted = await CameraManager.requestCameraPermission()
            guard granted else {
                await MainActor.run {
                    cameraError = "Camera permission denied. Enable Camera access in System Settings."
                }
                return
            }
            do {
                try cameraManager.start { buffer in
                    let result = appState.faceEngine.analyze(pixelBuffer: buffer)
                    DispatchQueue.main.async {
                        self.latestAnalysis = result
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

    private func captureCurrentFaceSample() {
        formError = nil
        guard
            capturedTemplates.count < posePrompts.count,
            let geo = latestAnalysis.geometricDescriptor,
            latestAnalysis.visionFeaturePrint != nil || latestAnalysis.coreMLEmbedding != nil
        else { return }

        let label = posePrompts[capturedTemplates.count].0
        let template = EnrolledFaceTemplate(
            poseLabel: label,
            coreMLEmbedding: latestAnalysis.coreMLEmbedding,
            visionFeaturePrint: latestAnalysis.visionFeaturePrint,
            textureDescriptor: latestAnalysis.textureDescriptor,
            geometricDescriptor: geo
        )
        capturedTemplates.append(template)
    }

    private func finishEnrollment(allowEmptyWhenNoCamera: Bool = false) {
        let liveCameraPresent = CameraManager.hasAvailableCamera()
        cameraDetected = liveCameraPresent
        let templatesToSave: [EnrolledFaceTemplate]
        if liveCameraPresent || isReenrollment {
            guard liveCameraPresent && capturedTemplates.count >= posePrompts.count else {
                formError = liveCameraPresent
                    ? "Camera detected: capture all \(posePrompts.count) face angles before finishing."
                    : "Connect a camera to enroll your owner face."
                return
            }
            templatesToSave = capturedTemplates
        } else {
            guard allowEmptyWhenNoCamera || capturedTemplates.count >= posePrompts.count else { return }
            templatesToSave = capturedTemplates
        }

        do {
            var settings = appState.manifest?.settings ?? VaultSettings()
            settings.unlockPolicy = .faceOrLaptopFallback
            settings.defaultLockMode = defaultLockMode
            settings.allowFaceUnlock = true
            settings.allowPasswordUnlock = liveCameraPresent ? allowPasswordUnlock : true
            settings.requireBlinkLiveness = requireBlinkLiveness

            cameraManager.stop()
            try appState.completeEnrollment(
                ownerName: ownerName.trimmingCharacters(in: .whitespacesAndNewlines),
                recoveryPassphrase: appLockPassword,
                templates: templatesToSave,
                settings: settings
            )
            dismiss()
        } catch {
            formError = error.localizedDescription
        }
    }
}
