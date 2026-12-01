import CryptoKit
import Foundation
import IOKit

/// Resolves the physical hardware identity of this Mac so vault keys remain bound to this laptop.
public protocol HardwareIdentityProvider: Sendable {
    func platformUUID() throws -> String
    func platformUUIDHash() throws -> String
}

public struct MacHardwareIdentity: HardwareIdentityProvider {
    public init() {}

    public func platformUUID() throws -> String {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("IOPlatformExpertDevice")
        )
        guard service != 0 else {
            throw AppLockError.hardwareIdentityUnavailable
        }
        defer { IOObjectRelease(service) }

        guard
            let uuidProperty = IORegistryEntryCreateCFProperty(
                service,
                kIOPlatformUUIDKey as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? String,
            !uuidProperty.isEmpty
        else {
            throw AppLockError.hardwareIdentityUnavailable
        }
        return uuidProperty
    }

    public func platformUUIDHash() throws -> String {
        let uuid = try platformUUID()
        let digest = SHA256.hash(data: Data(uuid.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
