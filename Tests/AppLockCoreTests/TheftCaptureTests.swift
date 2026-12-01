import CoreVideo
import Foundation
import Testing
@testable import AppLockCore

@Suite("Intruder / Theft Photo Capture")
struct TheftCaptureTests {
    @Test("Resolves theft directory cleanly for workspace build and Desktop app bundle")
    func theftDirectoryResolution() {
        let manager = TheftCaptureManager()

        let workspaceBundle = URL(fileURLWithPath: "/tmp/App lock/build/AppLock.app")
        let workspaceTheft = manager.resolveTheftDirectory(bundleURL: workspaceBundle)
        #expect(workspaceTheft.path == "/tmp/App lock/theft")

        let desktopDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let desktopBundle = desktopDir.appendingPathComponent("AppLock.app")
        let desktopTheft = manager.resolveTheftDirectory(
            bundleURL: desktopBundle,
            fallbackBaseDirectory: URL(fileURLWithPath: "/tmp/AppLockSupport")
        )
        // Inside sandbox Desktop isn't writable so it falls back cleanly, while outside sandbox it resolves to Desktop/theft
        #expect(desktopTheft.lastPathComponent == "theft")
    }

    @Test("Saves valid JPEG photo from CVPixelBuffer into theft folder")
    func savesJPEGPhotoFromPixelBuffer() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("applock-theft-test-\(UUID().uuidString)", isDirectory: true)
        let theftDir = tempRoot.appendingPathComponent("theft", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            160,
            120,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pixelBuffer)

        let manager = TheftCaptureManager(overrideDirectory: theftDir)
        let savedURL = try manager.savePhoto(
            from: buffer,
            appName: "WhatsApp is Locked",
            reason: .wrongPassword
        )

        #expect(FileManager.default.fileExists(atPath: savedURL.path))
        #expect(savedURL.deletingLastPathComponent().lastPathComponent == "theft")
        #expect(savedURL.lastPathComponent.contains("WhatsApp"))
        #expect(savedURL.lastPathComponent.contains("wrong-password"))
        #expect(savedURL.pathExtension == "jpg")

        let jpegData = try Data(contentsOf: savedURL)
        #expect(jpegData.prefix(2) == Data([0xFF, 0xD8])) // JPEG SOI marker
    }
}
