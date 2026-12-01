import Foundation
import Testing
@testable import AppLockCore

@Suite("Application Discovery & SIP Protection")
struct AppDiscoveryTests {
    @Test("Detects SIP-protected system apps and user applications")
    func detectsSystemProtectedAndUserApps() throws {
        let safariURL = URL(fileURLWithPath: "/Applications/Safari.app")
        if FileManager.default.fileExists(atPath: safariURL.path) {
            let safari = try #require(AppDiscovery.inspectApp(at: safariURL))
            #expect(safari.isSystemProtected)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-discovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let customApp = tempDir.appendingPathComponent("MyUtility.app")
        let contents = customApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleName": "MyUtility",
            "CFBundleIdentifier": "com.user.myutility",
            "CFBundleShortVersionString": "3.4"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))

        let discovered = AppDiscovery.discoverApplications(in: [tempDir])
        #expect(discovered.count == 1)
        #expect(discovered.first?.name == "MyUtility")
        #expect(discovered.first?.isSystemProtected == false)
        #expect(discovered.first?.needsAdminPrivileges == false)
    }
}
