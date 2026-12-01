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
            if let existing = appState.manifest {
                ownerName = existing.profile?.ownerName ?? ownerName
                unlockPolicy = existing.settings.unlockPolicy
                defaultLockMode = existing.settings.defaultLockMode
                allowPasswordUnlock = existing.settings.allowPasswordUnlock
                requireBlinkLiveness = existing.settings.requireBlinkLiveness
                if isReenrollment {
                    step = .faceCapture
                }
            }
        }
        .onChange(of: step) { _, newValue in
            if newValue == .faceCapture {
                startCamera()
            } else {
                cameraManager.stop()
            }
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
                Text(step == .securitySetup
                     ? "Step 1 of 2: Set App Lock Password/PIN & Biometric options"
                     : "Step 2 of 2: Scan \(posePrompts.count) face angles for biometric unlock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(18)
    }

    private var securitySetupView: some View {
        Form {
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
                Toggle("Show Password / PIN input on lock screen", isOn: $allowPasswordUnlock)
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
                                    Text(cameraError ?? "Starting FaceTime camera...")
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
                            (latestAnalysis.visionFeaturePrint == nil && latestAnalysis.coreMLEmbedding == nil)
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
                Button("Continue to Face Scan") {
                    validateStepOne()
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button(isReenrollment ? "Save Face Profile" : "Finish Setup") {
                    finishEnrollment()
                }
                .buttonStyle(.borderedProminent)
                .disabled(capturedTemplates.count < posePrompts.count)
            }
        }
        .padding(16)
    }

    private func validateStepOne() {
        formError = nil
        guard !ownerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            formError = "Enter an owner name."
            return
        }
        if !isReenrollment {
            guard appLockPassword.count >= 4 else {
                formError = "Password / PIN must be at least 4 characters."
                return
            }
            guard appLockPassword == confirmPassword else {
                formError = "Passwords do not match."
                return
            }
        }
        step = .faceCapture
    }

    private func startCamera() {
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

    private func finishEnrollment() {
        do {
            var settings = appState.manifest?.settings ?? VaultSettings()
            settings.unlockPolicy = .faceOrLaptopFallback
            settings.defaultLockMode = defaultLockMode
            settings.allowPasswordUnlock = allowPasswordUnlock
            settings.requireBlinkLiveness = requireBlinkLiveness

            cameraManager.stop()
            try appState.completeEnrollment(
                ownerName: ownerName.trimmingCharacters(in: .whitespacesAndNewlines),
                recoveryPassphrase: appLockPassword,
                templates: capturedTemplates,
                settings: settings
            )
            dismiss()
        } catch {
            formError = error.localizedDescription
        }
    }
}
