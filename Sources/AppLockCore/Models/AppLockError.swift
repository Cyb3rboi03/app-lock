import Foundation

/// Errors thrown across encryption, biometric verification, vault operations, and stub installation.
public enum AppLockError: LocalizedError, Sendable {
    case vaultNotInitialized
    case vaultAlreadyInitialized
    case invalidPassphrase
    case invalidKeySlot
    case keychainFailure(OSStatus, String)
    case hardwareIdentityUnavailable
    case authenticationFailed(String)
    case localAuthUnavailable(String)
    case cameraPermissionDenied
    case cameraUnavailable
    case faceNotEnrolled
    case faceVerificationFailed(String)
    case coreMLModelInvalid(String)
    case archiveFailed(String)
    case encryptionFailed(String)
    case decryptionFailed(String)
    case integrityCheckFailed(String)
    case appProtectedBySIP(String)
    case appIsSelfProtected
    case appAlreadyLocked(String)
    case appNotFound(String)
    case appCurrentlyRunning(String)
    case privilegeEscalationCancelled
    case privilegeEscalationFailed(String)
    case stubBuildFailed(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .vaultNotInitialized:
            return "AppLock vault has not been set up yet. Complete Face & Recovery enrollment first."
        case .vaultAlreadyInitialized:
            return "AppLock vault is already initialized."
        case .invalidPassphrase:
            return "The recovery passphrase is incorrect."
        case .invalidKeySlot:
            return "Unable to unwrap vault master key for this device."
        case .keychainFailure(let status, let detail):
            return "macOS Keychain error (\(status)): \(detail)"
        case .hardwareIdentityUnavailable:
            return "Could not read this Mac's hardware UUID."
        case .authenticationFailed(let reason):
            return "Authentication failed: \(reason)"
        case .localAuthUnavailable(let reason):
            return "Owner authentication unavailable: \(reason)"
        case .cameraPermissionDenied:
            return "Camera access was denied. Enable Camera access for AppLock in System Settings > Privacy & Security."
        case .cameraUnavailable:
            return "No webcam was found on this Mac."
        case .faceNotEnrolled:
            return "No owner face profile has been enrolled yet."
        case .faceVerificationFailed(let reason):
            return "Face verification failed: \(reason)"
        case .coreMLModelInvalid(let reason):
            return "CoreML face recognition model could not be loaded: \(reason)"
        case .archiveFailed(let reason):
            return "Failed to package application bundle: \(reason)"
        case .encryptionFailed(let reason):
            return "Encryption failed: \(reason)"
        case .decryptionFailed(let reason):
            return "Decryption failed: \(reason)"
        case .integrityCheckFailed(let reason):
            return "Vault integrity check failed: \(reason)"
        case .appProtectedBySIP(let name):
            return "\(name) is protected by macOS System Integrity Protection (SIP) and cannot be modified or encrypted."
        case .appIsSelfProtected:
            return "AppLock cannot encrypt itself."
        case .appAlreadyLocked(let name):
            return "\(name) is already encrypted in the AppLock vault."
        case .appNotFound(let path):
            return "Application not found at \(path)."
        case .appCurrentlyRunning(let name):
            return "\(name) is currently running. Quit it before locking."
        case .privilegeEscalationCancelled:
            return "Administrator authorization was cancelled."
        case .privilegeEscalationFailed(let reason):
            return "Administrator operation failed: \(reason)"
        case .stubBuildFailed(let reason):
            return "Failed to create launcher stub: \(reason)"
        case .ioFailure(let reason):
            return "File system error: \(reason)"
        }
    }
}
